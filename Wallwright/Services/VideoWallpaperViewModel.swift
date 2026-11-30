//
//  VideoWallpaperViewModel.swift
//  Wallwright
//
//  Created by Haren on 2023/8/14.
//

import AVKit
import CoreMedia
import SwiftUI
import Combine
import os
import VideoToolbox

class VideoWallpaperViewModel: ObservableObject {
    var currentWallpaper: WEWallpaper {
        didSet {
            scheduleWallpaperChange()
        }
    }

    private var pendingWallpaperChangeTimer: Timer?
    private var lastWallpaperChangeRequest = Date.distantPast

    /// Loads `currentWallpaper` shortly: as soon as there's a frame of the outgoing video to
    /// cover the switch with, and no later than 0.15s.
    ///
    /// Switches in quick succession wait longer, so only the last of a burst is loaded.
    /// Rebuilding the whole AVPlayerItem pipeline on every single assignment meant spamming
    /// "Next Wallpaper" tore it down and rebuilt it again on every intermediate selection, most
    /// of which get superseded within milliseconds: wasted decode setup, and a plausible match
    /// for a live report (2026-08-04) of a bright white "glare" appearing specifically during
    /// rapid switching: a new load started before the previous one ever produced a frame can
    /// leave the video layer briefly blank, and the (separately confirmed legitimate) native
    /// menu-bar-reveal blur would then be blurring that blank frame instead of real video content.
    private func scheduleWallpaperChange() {
        let requested = Date()
        let isBurst = requested.timeIntervalSince(lastWallpaperChangeRequest) < 0.5
        lastWallpaperChangeRequest = requested
        let longestWait: TimeInterval = isBurst ? 0.25 : 0.15

        pendingWallpaperChangeTimer?.invalidate()
        if !isBurst {
            // Stopped here, not just at the swap: the picture is about to be held still anyway,
            // and a stopped video hands over its frame about twice as fast (measured: median
            // about 55ms against 114ms). Has to come before `prepare`: the other way round no
            // frame arrived at all (0 of 16).
            isHoldingForNextWallpaper = true
            applyRateToPlayers(0)
        }
        switchFade.prepare(item: player.currentItem)
        let timer = Timer(timeInterval: 0.008, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            var isReady = false
            if !isBurst {
                // Again on each tick: a looping video may have moved on to its next item.
                self.switchFade.prepare(item: self.player.currentItem)
                isReady = self.switchFade.grabFrame(of: self.player.currentItem)
            }
            guard isReady || Date().timeIntervalSince(requested) >= longestWait else { return }
            timer.invalidate()
            self.applyCurrentWallpaperChange()
        }
        pendingWallpaperChangeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    var isWallpaperChangePending: Bool { pendingWallpaperChangeTimer != nil }

    /// Scales the video the way the wallpaper on this screen asks for. Read from the shared model:
    /// `currentWallpaper` isn't reassigned when only the scaling changes.
    func applyVideoFit() {
        let gravity = AppDelegate.shared.wallpaperViewModel.wallpaper(for: screenId).project
            .fit(otherwise: AppDelegate.shared.globalSettingsViewModel.settings.videoFit).videoGravity
        if let playerView, playerView.videoGravity != gravity { playerView.videoGravity = gravity }
    }

    private func applyCurrentWallpaperChange() {
        pendingWallpaperChangeTimer = nil
        didRetryCurrentItemAfterFailure = false
        // Before the swap and the new scaling: the cover shows the outgoing video as it looks now.
        switchFade.cover(playerView: playerView, item: player.currentItem)
        loadGeneration += 1
        let generation = loadGeneration
        let loading = currentWallpaper.wallpaperDirectory
        swapInFreshItems { [weak self] item in
            self?.whenFirstFrameArrives(of: item) { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.revealNewVideo(from: loading)
            }
        }
        // A video that never gets ready must not stay hidden behind the old one's picture.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.loadGeneration == generation else { return }
            self.revealNewVideo(from: loading)
        }
        applyVideoFit()
        // Force-apply rate and volume — a freshly loaded player starts out paused.
        // Reads `AppDelegate.shared.wallpaperViewModel.playRate` (the global source of truth), not
        // `self.playRate` — same stale-mirror race documented on `prepareFirstItem`
        // above: `VideoWallpaperView.updateNSView` assigns `viewModel.currentWallpaper` before it
        // reassigns `viewModel.playRate` in the same call, so `self.playRate` can still hold a
        // value from before the most recent slider/rate change at the exact moment this fires.
        // Confirmed live (2026-08-08): dragging Playback Rate to its max then immediately picking a
        // new wallpaper applied a stale intermediate rate instead of the one actually set.
        applyRateToPlayers(AppDelegate.shared.wallpaperViewModel.playRate)
        self.audioPlayer.volume = self.effectiveVolume
    }

    /// Told each time a newly loaded video has a picture.
    var onPicture: (() -> Void)?

    /// Set while an image is fading in over this video. It makes no sound, loads nothing more and
    /// doesn't move a playlist on.
    var isRetired = false {
        didSet {
            guard isRetired != oldValue else { return }
            if isRetired {
                pendingWallpaperChangeTimer?.invalidate()
                pendingWallpaperChangeTimer = nil
            }
            audioPlayer.volume = effectiveVolume
            applyRateToPlayers(AppDelegate.shared.wallpaperViewModel.playRate)
        }
    }

    private func revealNewVideo(from directory: URL) {
        onPicture?()
        switchFade.reveal()
        AppDelegate.shared.releaseClockWindows(showing: directory)
    }

    /// Builds a fresh video-only/audio-only item pair from `currentWallpaper`'s file and loads
    /// them into `videoLoop`/`audioPlayer`. The one way anything gets loaded: the first wallpaper,
    /// a switch, `retryAfterPlaybackFailure()` and a rebuild after a stop. Deliberately does NOT
    /// touch `didRetryCurrentItemAfterFailure` itself, since a retry needs this same load without
    /// resetting the guard that bounds it to one attempt. `onReady` runs once, with the first copy
    /// of the video that's ready to play.
    private func swapInFreshItems(onReady: ((AVPlayerItem) -> Void)? = nil) {
        // Explicit autorelease pool around the whole swap — confirmed live (2026-08-08) that
        // repeated wallpaper switches leave the process's resting footprint permanently elevated
        // even after the old item is replaced (a single switch measured a ~500MB transient spike,
        // and settled ~350MB above the pre-switch baseline afterward). Not a classic leak — `leaks`
        // finds nothing — but AVFoundation's ObjC APIs (`AVPlayerItem`, `AVURLAsset`,
        // `AVMutableComposition`) lean on autorelease, and creating a full new item + a composition
        // for the audio-only player every single switch is a lot of churn to leave for the run
        // loop's own pool to drain on its own schedule. Forcing it to drain deterministically right
        // here, instead of waiting, is a real, standard mitigation for exactly this pattern.
        autoreleasepool {
            let project = currentWallpaper.project
            let url = currentWallpaper.wallpaperDirectory.appending(path: project.file)
            // One shared `AVURLAsset`, not one built independently inside each of `videoOnlyItem`/
            // `audioOnlyItem` — each construction opens the file and parses its container/track
            // metadata (MP4 atoms, track descriptors) from scratch, so building two for the exact
            // same URL back-to-back on every wallpaper switch was doing that parse work twice for
            // nothing. Both builders read tracks off whichever asset they're handed either way.
            let asset = AVURLAsset(url: url)
            let videoTemplate = Self.videoOnlyItem(asset: asset)
            let newAudioItem = Self.audioOnlyItem(asset: asset)
            Self.capForwardBuffering(videoTemplate, newAudioItem)
            // The trim, checked once and used for both players: the looper repeats this range of
            // the video, and the audio is cut off and restarted at the same points.
            let loopRange = VideoLoop.range(trimStart: project.trimStart, trimEnd: project.trimEnd, duration: asset.duration)
            loopStart = loopRange.isValid ? loopRange.start : .zero
            if loopRange.isValid { newAudioItem.forwardPlaybackEndTime = loopRange.end }
            isHoldingForNextWallpaper = false

            videoLoop.start(template: videoTemplate, range: loopRange)
            // `nil`, not `newAudioItem`, for a non-driving screen — see `isDrivingScreen`'s own doc
            // comment for why attaching-then-muting isn't enough to actually avoid the decode cost.
            self.audioPlayer.replaceCurrentItem(with: isDrivingScreen ? newAudioItem : nil)
            prepareFirstItem(project: project, onReady: onReady)
        }
    }

    /// Guards against retrying a failed item forever if the file is genuinely unplayable (e.g.
    /// corrupted, or the undecodable-codec case `warnIfCodecMayNotDecode` already flags) — one
    /// retry per wallpaper is enough to recover from a transient failure (a flaky read on an
    /// external/network volume, the file briefly unavailable) without looping forever against a
    /// permanently broken one. Reset only when the wallpaper actually changes (in
    /// `applyCurrentWallpaperChange`/`init`), never by the retry itself.
    private var didRetryCurrentItemAfterFailure = false

    /// Posted once per screen, the first time that screen's very first wallpaper item produces a
    /// real decoded frame — `AppDelegate.setWallpaperWindows` waits for this (with a timeout
    /// fallback) before fading its window in, instead of guessing a fixed delay. `userInfo["screenId"]`
    /// carries which screen. See `whenFirstFrameArrives` for the detection mechanism.
    static let didProduceFirstFrameNotification = Notification.Name("VideoWallpaperViewModel.didProduceFirstFrame")

    private var readinessVideoOutput: AVPlayerItemVideoOutput?
    private weak var readinessItem: AVPlayerItem?
    private var readinessTimer: Timer?

    /// Detects when `item` has produced a real decoded frame — pattern from MirageWallpaper (a
    /// sibling macOS wallpaper engine in the same lineage as this app, reference/MirageWallpaper in
    /// this repo): attach a separate `AVPlayerItemVideoOutput` to the same item (doesn't interfere
    /// with the real rendering path — an item can have multiple outputs) and poll
    /// `hasNewPixelBuffer(forItemTime:)` against the item's own current time, rather than a fixed
    /// delay before revealing anything. `.status == .readyToPlay` alone isn't enough:
    /// it means the item COULD start, not that a frame has actually been decoded yet. Bounded by a
    /// 2s timeout so a wallpaper that's slow or never produces a frame (corrupt file, thermal
    /// throttling) still eventually reveals instead of leaving the desktop blank forever. Used for
    /// the first window reveal and for the dissolve between videos. A new wait replaces an
    /// unfinished one.
    private func whenFirstFrameArrives(of item: AVPlayerItem, _ action: @escaping () -> Void) {
        stopWaitingForFirstFrame()

        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        item.add(output)
        readinessVideoOutput = output
        readinessItem = item

        let deadline = Date().addingTimeInterval(2)
        let timer = Timer(timeInterval: 0.01, repeats: true) { [weak self, weak item] timer in
            guard let self, let item else { timer.invalidate(); return }
            let ready = output.hasNewPixelBuffer(forItemTime: item.currentTime())
            guard ready || Date() >= deadline else { return }
            self.stopWaitingForFirstFrame()
            action()
        }
        readinessTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopWaitingForFirstFrame() {
        readinessTimer?.invalidate()
        readinessTimer = nil
        if let readinessVideoOutput { readinessItem?.remove(readinessVideoOutput) }
        readinessVideoOutput = nil
        readinessItem = nil
    }

    /// `.readyToPlay` only means the item COULD start — it says nothing about a later failure. A
    /// corrupt read, a dropped external/network volume, or the file being deleted out from under
    /// the player mid-playback all surface as a failure, and until this was handled the desktop
    /// would just silently freeze on whatever frame was last decoded, with nothing in the player's
    /// own state to explain why and no attempt to recover — the exact class of gap a deep dive into
    /// a sibling macOS wallpaper engine's own renderer-crash handling (2026-09-02) surfaced as
    /// unaddressed there too.
    private func playbackDidFail(_ reason: String) {
        guard !didRetryCurrentItemAfterFailure else {
            WWLog.playback.error("[\(self.screenId, privacy: .public)] wallpaper item failed again after retry (\(reason, privacy: .public)) — giving up, desktop stays on last good frame")
            return
        }
        WWLog.playback.error("[\(self.screenId, privacy: .public)] wallpaper item failed (\(reason, privacy: .public)) — retrying once")
        didRetryCurrentItemAfterFailure = true
        retryAfterPlaybackFailure()
    }

    /// The recovery half of `playbackDidFail` — rebuilds the same wallpaper's items and
    /// swaps them back in. Uses `self.playRate`, not the global mirror `applyCurrentWallpaperChange`
    /// reads: this isn't a wallpaper switch racing a rate change, just recovering the one already
    /// playing, so the local value is already correct.
    private func retryAfterPlaybackFailure() {
        swapInFreshItems()
        applyRateToPlayers(playRate)
        self.audioPlayer.volume = self.effectiveVolume
    }

    /// `.rate = 0` alone doesn't cancel AVPlayer's internal "waiting to minimize stalling" state —
    /// it can still auto-resume on its own afterward (e.g. once enough of the asset is buffered).
    /// `.pause()` actually cancels that, so every rate-0 case goes through it instead of the raw
    /// property.
    /// `audioPlayer` exists purely to keep audio playing without tying it to the video render
    /// pipeline (see its declaration) — but built from the plain file URL, its `AVPlayerItem`
    /// still has a video track, and VideoToolbox allocates a real hardware decoder session for it
    /// regardless of whether anything ever reads its samples. A first attempt at fixing this
    /// disabled the video track post-creation (`AVPlayerItemTrack.isEnabled = false`) — that does
    /// stop sample delivery/decode work, but confirmed live (2026-08-04) via a clean kill/relaunch
    /// test (killed Wallwright, watched its two `VTDecoderXPCService` processes disappear;
    /// relaunched, watched exactly two new ones spawn immediately for a single enabled screen) that
    /// a second full decoder *session* still gets allocated — the disable happens too late, after
    /// the item (and VideoToolbox's session for it) already exists. Building `audioPlayer`'s item
    /// from a composition containing only the audio track means VideoToolbox never sees a video
    /// track for this item in the first place, so no second session gets created at all. Falls back
    /// to the plain file URL if the asset has no audio track or composition setup fails, so a
    /// wallpaper's own file stays the ultimate source of truth.
    private static func audioOnlyItem(asset: AVURLAsset) -> AVPlayerItem {
        let url = asset.url
        guard let audioTrack = asset.tracks(withMediaType: .audio).first else {
            // A silent wallpaper has nothing for this player to contribute at all — falling back
            // to the full file here (as an earlier version of this fix did) would mean
            // `audioPlayer` decodes the entire video a second time for a file with no audio to
            // ever play, defeating the whole point. An item over a genuinely empty composition
            // has zero tracks, so nothing (video or audio) ever gets decoded for it.
            WWLog.playback.notice("audioOnlyItem: no audio track found, using an empty (silent) item")
            return AVPlayerItem(asset: AVMutableComposition())
        }
        let composition = AVMutableComposition()
        guard let compositionTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            WWLog.playback.notice("audioOnlyItem: addMutableTrack failed, falling back to full URL")
            return AVPlayerItem(url: url)
        }
        do {
            try compositionTrack.insertTimeRange(CMTimeRange(start: .zero, duration: asset.duration), of: audioTrack, at: .zero)
        } catch {
            WWLog.playback.notice("audioOnlyItem: insertTimeRange failed (\(error.localizedDescription, privacy: .public)), falling back to full URL")
            return AVPlayerItem(url: url)
        }
        WWLog.playback.notice("audioOnlyItem: composition built successfully, using audio-only item")
        return AVPlayerItem(asset: composition)
    }

    /// Builds `player`'s (the visual layer's) item with ONLY the video track — the mirror image
    /// of `audioOnlyItem` above. `player.isMuted = true` silences OUTPUT, not decode: an item built
    /// straight from the file URL still carries the audio track, so this player was decoding audio
    /// a second time for nothing on top of `audioPlayer`'s own real decode of the same content —
    /// confirmed live (2026-08-31) via `SystemUsageMonitor` showing real, sustained CPU well above
    /// what a single video decode + single audio decode should cost for a wallpaper with audio. A
    /// composition with just the video track means there's no audio track for this item to ever
    /// decode at all. `preferredTransform` is copied over explicitly — `AVMutableCompositionTrack`
    /// doesn't inherit the source track's rotation/orientation metadata on its own, and losing it
    /// would show some videos sideways or upside down. Falls back to the plain file URL if the
    /// asset has no audio track (nothing to strip) or composition setup fails.
    private static func videoOnlyItem(asset: AVURLAsset) -> AVPlayerItem {
        let url = asset.url
        guard let videoTrack = asset.tracks(withMediaType: .video).first else {
            return AVPlayerItem(url: url)
        }
        warnIfCodecMayNotDecode(videoTrack: videoTrack, url: url)
        guard !asset.tracks(withMediaType: .audio).isEmpty else {
            // Already video-only — nothing to strip, no benefit to building a composition.
            return AVPlayerItem(url: url)
        }
        let composition = AVMutableComposition()
        guard let compositionTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            WWLog.playback.notice("videoOnlyItem: addMutableTrack failed, falling back to full URL")
            return AVPlayerItem(url: url)
        }
        do {
            try compositionTrack.insertTimeRange(CMTimeRange(start: .zero, duration: asset.duration), of: videoTrack, at: .zero)
        } catch {
            WWLog.playback.notice("videoOnlyItem: insertTimeRange failed (\(error.localizedDescription, privacy: .public)), falling back to full URL")
            return AVPlayerItem(url: url)
        }
        compositionTrack.preferredTransform = videoTrack.preferredTransform
        WWLog.playback.notice("videoOnlyItem: composition built successfully, using video-only item")
        return AVPlayerItem(asset: composition)
    }

    /// VP8/VP9 have no AVFoundation decode path on macOS at all (hardware or software) — an item
    /// built from one can still reach `.readyToPlay` and even advance its own play head with
    /// nothing in the player's own status/error to explain it, producing a wallpaper that just
    /// looks like a frozen/black desktop with no diagnostic anywhere. AV1 support is real but
    /// hardware-dependent (only recent Apple Silicon), so it's checked dynamically via
    /// VideoToolbox rather than assumed either way. This is detection/logging only, not a fix —
    /// making the actual codec play would need transcoding, which is out of scope here.
    private static func warnIfCodecMayNotDecode(videoTrack: AVAssetTrack, url: URL) {
        // `as!` to the optional type (not `as? CMFormatDescription`) is deliberate: a plain
        // conditional downcast to this CoreFoundation-bridged type is a hard compiler error here
        // ("conditional downcast ... will always succeed"), and this form sidesteps that while
        // still participating safely in the guard-let — it cannot crash, CMFormatDescription
        // toll-free bridging guarantees the cast succeeds whenever `raw` is non-nil.
        guard let raw = videoTrack.formatDescriptions.first, let formatDescription = raw as! CMFormatDescription? else {
            return
        }
        let codec = CMFormatDescriptionGetMediaSubType(formatDescription)
        let fourCC = fourCCString(codec)
        switch fourCC {
        case "vp08", "vp09":
            WWLog.playback.error("'\(url.lastPathComponent, privacy: .public)' uses video codec '\(fourCC, privacy: .public)' — macOS has no built-in decoder for this at all; this wallpaper will likely show as black/frozen despite playback appearing to run.")
        case "av01":
            guard !VTIsHardwareDecodeSupported(codec) else { return }
            WWLog.playback.error("'\(url.lastPathComponent, privacy: .public)' uses video codec 'av01' (AV1) and this Mac has no hardware decoder for it — depending on macOS version this may fail to decode, showing as black/frozen despite playback appearing to run.")
        default:
            break
        }
    }

    private static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        return String(bytes: bytes, encoding: .ascii) ?? "????"
    }

    /// Caps how far ahead AVFoundation is willing to buffer decoded frames — left unset (the
    /// default), AVFoundation picks its own buffering depth heuristically, which for a high-
    /// resolution local file can hold several seconds' worth of decoded frames in `IOSurface`-backed
    /// buffers at once. That heuristic exists mainly for network streaming, where buffering ahead
    /// hedges against variable download throughput; it buys nothing for these players, which always
    /// read a local file on this Mac's own disk and loop a typically-short clip repeatedly. A small,
    /// explicit cap keeps decoded-frame memory bounded without affecting playback smoothness — local
    /// disk I/O is far faster than real-time playback needs, so there's no stall risk in trading a
    /// large speculative buffer for a small one.
    private static func capForwardBuffering(_ items: AVPlayerItem...) {
        for item in items {
            item.preferredForwardBufferDuration = 1.0
        }
    }

    private static func apply(rate: Float, to players: AVPlayer...) {
        for player in players {
            if rate == 0 {
                player.pause()
            } else {
                player.rate = rate
            }
        }
    }

    /// What happens once the first copy of a newly loaded video is ready to play.
    ///
    /// Seeks to `project.thumbnailTimestamp`, but ONLY when the wallpaper was loaded while paused
    /// (e.g. the "pause on battery" policy) — a normally playing wallpaper starts at the start of
    /// its trim, which the looper already does. Deliberately reads
    /// `AppDelegate.shared.wallpaperViewModel.playRate` (the global source of truth) rather than
    /// `self.playRate`: `VideoWallpaperView.updateNSView` assigns `viewModel.currentWallpaper`
    /// (triggering a load) before it reassigns `viewModel.playRate` in the same call, so
    /// `self.playRate` can still hold the outgoing wallpaper's stale value at that moment. Part of
    /// loading only, never of `playRate`'s own `didSet`, so a manual pause mid-playback never
    /// jumps the frame.
    private func prepareFirstItem(project: WEProject, onReady: ((AVPlayerItem) -> Void)?) {
        let chosenFrame: Double? = AppDelegate.shared.wallpaperViewModel.playRate == 0
            ? project.thumbnailTimestamp.flatMap { $0 > 0 ? $0 : nil }
            : nil
        videoLoop.onFirstItemReady { [weak self] item in
            guard let self else { return }
            if let chosenFrame {
                self.player.seek(to: CMTime(seconds: chosenFrame, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
            if self.loopStart != .zero {
                self.audioPlayer.seek(to: self.loopStart, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            onReady?(item)
        }
    }

    var playRate: Float = 0 {
        didSet { applyRateToPlayers(playRate) }
    }

    /// `playVolume` is a single global value every screen's `VideoWallpaperViewModel` receives
    /// identically from `WallpaperViewModel.$playVolume` (see its own subscription below) — on a
    /// multi-monitor setup, every screen's own independent `audioPlayer` was applying that same
    /// nonzero volume and actually producing audible sound simultaneously, not just wastefully
    /// decoding. Confirmed live (2026-10-11): two screens playing the same audio-enabled wallpaper
    /// produced real phasing/echo, not just redundant CoreAudio work. Only the one "driving" screen
    /// (`PlaylistViewModel.drivingScreenId` — same designation that already decides which screen's
    /// `videoDidLoop` gets to advance a global playlist) is ever audible; every other
    /// screen's own `audioPlayer` is always treated as volume 0. `rate = 0` alone (what the
    /// zero-volume handling just below does) does NOT release the underlying audio decode session
    /// — same lesson already confirmed live elsewhere in this file for `player`'s own video decoder
    /// (see `teardownForStop`'s doc comment: only removing the item actually
    /// invalidates it, confirmed via `footprint`). So a non-driving screen's `audioPlayer` never
    /// gets a real `AVPlayerItem` attached in the first place — see every `audioPlayer
    /// .replaceCurrentItem`/`AVPlayer(playerItem:)` call site, all gated on `isDrivingScreen` now —
    /// rather than attaching one and relying on `rate`/`volume` to silence it after the fact.
    private var isDrivingScreen: Bool {
        screenId == AppDelegate.shared.playlistViewModel.drivingScreenId
    }

    private var effectiveVolume: Float {
        isDrivingScreen && !isRetired ? playVolume : 0
    }

    var playVolume: Float = 0 {
        didSet {
            self.audioPlayer.volume = effectiveVolume
            guard playVolume != oldValue else { return }
            if effectiveVolume == 0 {
                // Actually stops decode, not just silences output — every rate-reassertion call
                // site now routes through `applyRateToPlayers`, which already skips `audioPlayer`
                // whenever muted, but this covers the direct "just muted" transition too, since
                // nothing else necessarily re-fires at the moment volume itself changes.
                audioPlayer.rate = 0
            } else if audioPlayer.rate == 0, playRate > 0 {
                // Resuming from a mute-driven pause specifically (`audioPlayer.rate == 0` while
                // playback should be running) — not every nonzero-volume tick while already
                // audible, e.g. dragging the slider through several values shouldn't reseek on
                // every step. Audio has to catch back up to wherever video already is, not resume
                // from whatever position it was paused at.
                audioPlayer.seek(to: player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    guard let self else { return }
                    self.applyRateToPlayers(self.playRate)
                }
            }
        }
    }

    /// Applies `rate` to `player` normally, but to `audioPlayer` only when actually audible —
    /// muted or zero-volume means nothing should be decoding on that player at all (see
    /// `playVolume`'s own doc comment above). Every rate-reassertion call site in this class
    /// funnels through here instead of calling `Self.apply` on both players directly, so a muted
    /// wallpaper's audio decoder can't be silently reawakened by an unrelated pause/resume, loop
    /// restart, sleep/wake, or occlusion-change event that has nothing to do with volume.
    private func applyRateToPlayers(_ rate: Float) {
        let rate = isHoldingForNextWallpaper ? 0 : rate
        Self.apply(rate: rate, to: player)
        Self.apply(rate: effectiveVolume > 0 ? rate : 0, to: audioPlayer)
    }

    /// Set while a switch waits for the outgoing video's frame, and when the playlist moves on at
    /// the end of a pass. The looper has already begun the next pass by then, and the new
    /// wallpaper takes a moment to load, so the video is held still instead of starting over.
    /// Anything that re-applies the rate meanwhile has to respect it. Loading ends the hold.
    private var isHoldingForNextWallpaper = false

    private let videoLoop = VideoLoop()
    private let switchFade = VideoSwitchFade()
    /// Counts wallpaper switches, so a wait left over from an earlier one does nothing.
    private var loadGeneration = 0

    /// Muted always — this player exists purely for visual rendering now. See `audioPlayer`.
    /// Its items are the looper's copies, which change on every pass.
    var player: AVPlayer { videoLoop.player }

    /// A second, fully independent player for the same file, with no `AVPlayerLayer`/`AVPlayerView`
    /// ever attached to it — this is what actually produces sound now, not `player`.
    ///
    /// Confirmed via direct log analysis (2026-07-25): `AVPlayerView`'s combined video+audio
    /// pipeline throws a cascade of internal errors (`FigAirPlay_Route`, `VRP` — video rendering
    /// pipeline) specifically after a lock/unlock cycle, and audio silently stops even though
    /// video keeps rendering. Since a plain `AVPlayer` with no view attached has no video
    /// rendering pipeline to speak of, it's immune to whatever's going wrong there — this plays
    /// audio the same way Spotify does: as a background process with no tie to any window or
    /// visual surface, so window occlusion/lock state can't touch it.
    var audioPlayer = AVPlayer()

    private var cancellables = Set<AnyCancellable>()

    /// Set by `VideoWallpaperView.makeNSView` right after creation. Needed so a lock/unlock cycle
    /// can force AVKit to rebuild its internal render pipeline (see `reattachPlayerLayer`) — `weak`
    /// since the NSView, not this view model, owns the lifetime.
    weak var playerView: AVPlayerView?

    /// Where the video and audio start again: the start of the trim, or of the file.
    private var loopStart = CMTime.zero

    /// Debounces `reattachPlayerLayer` — `systemDidWake` and `screenDidUnlock` both call it, and on
    /// a real lock/sleep/wake/unlock cycle both notifications fire (confirmed live, 2026-08-21: a
    /// wake logged at 18:48:42.154, the matching unlock at 18:48:43.621 — 1.47s apart) for what's a
    /// single "the user is back" event, running the full nil-then-reassign teardown/rebuild twice in
    /// a row for nothing. Whichever trigger fires first already does the real fix; the second is
    /// pure waste.
    private var lastReattachAt = Date.distantPast

    /// Which screen this instance renders for — needed so `videoDidLoop` can tell
    /// whether it's the one "driving" screen a global playlist advance should be decided from
    /// (see `PlaylistViewModel.drivingScreenId`), rather than every screen independently deciding.
    let screenId: String

    init(wallpaper currentWallpaper: WEWallpaper, screenId: String) {
        self.screenId = screenId
        self.currentWallpaper = currentWallpaper
        self.player.isMuted = true
        videoLoop.onLoop = { [weak self] in self?.videoDidLoop() }
        videoLoop.onFailure = { [weak self] reason in self?.playbackDidFail(reason) }
        // `preventsDisplaySleepDuringVideoPlayback` defaults to true on macOS — AVFoundation
        // treats an actively-playing video as something the user is watching and wants the
        // display kept awake for. A wallpaper plays continuously by design, so left at the
        // default this would silently defeat the system's own "turn display off after N minutes
        // of inactivity" setting entirely for as long as Wallwright is running, which in turn
        // means the "displayAsleep" pause policy could rarely even get a chance to fire (the
        // display could never *reach* asleep from idle timeout in the first place). Confirmed via
        // direct grep this was never set anywhere in the codebase before this fix.
        self.player.preventsDisplaySleepDuringVideoPlayback = false
        self.audioPlayer.preventsDisplaySleepDuringVideoPlayback = false
        // Local file playback shouldn't wait to buffer ahead before starting/resuming — waiting
        // is what produces a one-frame black flash right at a loop boundary or after a pause.
        self.player.automaticallyWaitsToMinimizeStalling = false
        self.audioPlayer.automaticallyWaitsToMinimizeStalling = false
        // After the player settings above, so the first load starts with them. The first frame is
        // only watched for here: on a later switch the window is already visible.
        swapInFreshItems { [weak self] item in
            self?.whenFirstFrameArrives(of: item) {
                // Also reached when an image gives way to a video, which makes this view anew.
                self?.onPicture?()
                AppDelegate.shared.releaseClockWindows(showing: currentWallpaper.wallpaperDirectory)
                NotificationCenter.default.post(
                    name: Self.didProduceFirstFrameNotification, object: nil, userInfo: ["screenId": screenId]
                )
            }
        }
        // Paired with screensDidSleep, not willSleep/didWake (system-sleep-only notifications) —
        // screensDidSleep also fires for plain display-idle-sleep with the system still fully
        // awake (e.g. "prevent sleep when display is off" while plugged in), which is common and
        // was the actual gap here: pausing correctly on screensDidSleep but only ever resuming on
        // full *system* wake left playback stuck paused forever after a display-only sleep/wake
        // cycle that never involved the system itself sleeping.
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(systemWillSleep(_:)), name: NSWorkspace.screensDidSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(systemDidWake(_:)), name: NSWorkspace.screensDidWakeNotification, object: nil)
        // Switching macOS Spaces occludes then re-reveals the wallpaper window (it's stationary
        // and joined to all Spaces, so the window itself isn't recreated, but AVFoundation's
        // playback pipeline can quietly resume on its own once visibility returns — confirmed
        // live: pausing, then switching Spaces and back, silently un-paused it). Re-asserting the
        // intended rate on every occlusion change (any window's, not just this one — cheap and
        // idempotent either way) closes that gap the same way systemDidWake already does for sleep.
        NotificationCenter.default.addObserver(self, selector: #selector(windowOcclusionStateDidChange), name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        // Primary, reliable trigger for the reattach fix — see `LockScreenSync.screenDidUnlockNotification`'s
        // doc comment for why `NSWindow.occlusionState` alone isn't trustworthy for this window.
        NotificationCenter.default.addObserver(self, selector: #selector(screenDidUnlock), name: LockScreenSync.screenDidUnlockNotification, object: nil)
        // See `LockScreenSync.screenDidLockNotification`'s own doc comment — without this, the
        // desktop decoder kept running behind the opaque lock screen for as long as that file's
        // own display-sleep-prevention assertion holds. No explicit resume needed on unlock:
        // `screenDidUnlock` above already calls `reattachPlayerLayer()`, which ends with
        // `applyRateToPlayers(AppDelegate.shared.wallpaperViewModel.playRate)`.
        NotificationCenter.default.addObserver(self, selector: #selector(screenDidLock), name: LockScreenSync.screenDidLockNotification, object: nil)

        // Directly observe playRate/playVolume changes from the shared WallpaperViewModel
        let wvm = AppDelegate.shared.wallpaperViewModel
        wvm.$playRate
            .receive(on: DispatchQueue.main)
            .sink { [weak self] rate in
                self?.playRate = rate
            }
            .store(in: &cancellables)
        wvm.$playVolume
            .receive(on: DispatchQueue.main)
            .sink { [weak self] volume in
                self?.playVolume = volume
            }
            .store(in: &cancellables)
        // See `WallpaperViewModel.isStopped`'s own doc comment — this is what actually releases
        // (and later rebuilds) this screen's real `VTDecoderXPCService` hardware-decoder session
        // in response to a "Stop (free memory)" policy, rather than just hiding the window.
        wvm.$isStopped
            .receive(on: DispatchQueue.main)
            .sink { [weak self] stopped in
                if stopped { self?.teardownForStop() } else { self?.rebuildAfterStop() }
            }
            .store(in: &cancellables)
    }

    /// Releases every video and audio item — removing them is what actually invalidates the
    /// underlying `VTDecompressionSession` and lets `VTDecoderXPCService` drop its buffer pool,
    /// confirmed live via `footprint` on the real decoder process (114MB for the video item, freed
    /// on teardown). Idempotent: a no-op if already torn down (multiple `.stop` policies can each
    /// set `isStopped = true` independently).
    private func teardownForStop() {
        guard videoLoop.isLoaded || audioPlayer.currentItem != nil else { return }
        switchFade.cancel()
        videoLoop.stop()
        audioPlayer.replaceCurrentItem(with: nil)
    }

    /// The inverse of `teardownForStop()` — reloads `currentWallpaper` through the same
    /// `swapInFreshItems()` every normal wallpaper switch already uses, so this gets the same
    /// trim and observer setup a switch does, not a second, parallel path to keep in sync.
    /// Idempotent: a no-op if playback was never actually torn down.
    private func rebuildAfterStop() {
        guard !videoLoop.isLoaded else { return }
        swapInFreshItems()
        applyRateToPlayers(playRate)
        self.audioPlayer.volume = self.effectiveVolume
    }

    deinit {
        pendingWallpaperChangeTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        readinessTimer?.invalidate()
        // Removing the items is what actually invalidates the underlying `VTDecompressionSession`
        // — see `teardownForStop()`'s own doc comment. Deallocating this instance without it (e.g.
        // `AppDelegate.rebuildWallpaperWindows()` tearing down old windows on a display change)
        // wasn't releasing the decoder session as reliably.
        videoLoop.stop()
        audioPlayer.replaceCurrentItem(with: nil)
    }

    /// The video finished a pass and the looper has begun the next one.
    private func videoDidLoop() {
        guard !isRetired else { return }
        // Only the one "driving" screen (see PlaylistViewModel.drivingScreenId) gets to decide
        // whether a global playlist advance happens here — every other screen just keeps looping,
        // and picks up the new wallpaper on the next SwiftUI update once
        // WallpaperViewModel.wallpapers actually changes (same path any other wallpaper change
        // already takes).
        let isDriving = screenId == AppDelegate.shared.playlistViewModel.drivingScreenId
        if isDriving, AppDelegate.shared.playlistViewModel.mainScreenLoopEnded() {
            holdForNextWallpaper()
            return
        }

        // The video needs nothing. The audio is a second player on its own item, which stops at
        // its end, so it's sent back to the start each pass, which also keeps the two together.
        // It then takes the video's rate as it is now, not the wanted rate: if the video has been
        // paused meanwhile (lock, display sleep), the audio must stay paused too.
        //
        // Checking the item's own tracks rather than `currentWallpaper.project.hasAudio`: that
        // field can be nil for a wallpaper imported before audio probing existed, or if probing
        // failed, even when the file genuinely does have audio. A silent wallpaper's item is an
        // empty composition with nothing to restart.
        guard let audioItem = audioPlayer.currentItem, !audioItem.asset.tracks(withMediaType: .audio).isEmpty else { return }
        audioPlayer.seek(to: loopStart, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self, finished, self.audioPlayer.currentItem === audioItem else { return }
                Self.apply(rate: self.effectiveVolume > 0 ? self.player.rate : 0, to: self.audioPlayer)
            }
        }
    }

    private func holdForNextWallpaper() {
        isHoldingForNextWallpaper = true
        applyRateToPlayers(0)
        // Loading the next wallpaper ends the hold. If none arrives (every other playlist entry
        // turned out to be missing, say), carry on with this one rather than stay frozen.
        let held = player.currentItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.isHoldingForNextWallpaper, !self.isWallpaperChangePending,
                  self.player.currentItem === held else { return }
            self.isHoldingForNextWallpaper = false
            self.applyRateToPlayers(AppDelegate.shared.wallpaperViewModel.playRate)
        }
    }

    @objc private func playerDidStopPlaying(_ notification: Notification) {
        // Resume playback
        applyRateToPlayers(playRate)
    }

    @objc func systemWillSleep(_ notification: Notification) {
        WWLog.playback.notice("[\(self.screenId, privacy: .public)] systemWillSleep (screensDidSleep) fired")
        applyRateToPlayers(0)
    }

    /// See `LockScreenSync.screenDidLockNotification`'s own doc comment. Same shape as
    /// `systemWillSleep` just above — this is specifically the case that one doesn't cover: a real
    /// lock on AC power, where `LockScreenSync`'s own display-sleep-prevention assertion means
    /// `screensDidSleepNotification` won't fire for up to its `assertionTimeout`.
    @objc func screenDidLock(_ notification: Notification) {
        WWLog.playback.notice("[\(self.screenId, privacy: .public)] screenDidLock fired")
        applyRateToPlayers(0)
    }

    /// Fires on `LockScreenSync.screenDidUnlockNotification` — the reliable ground-truth signal
    /// for a real unlock. Unconditional (no elapsed-time gating like `windowOcclusionStateDidChange`
    /// needs): this notification only ever posts on an actual unlock, never on a Space-switch or
    /// other transient blip, so there's no "was this just a blip" ambiguity to guard against here.
    @objc private func screenDidUnlock(_ notification: Notification) {
        WWLog.playback.notice("[\(self.screenId, privacy: .public)] screenDidUnlock notification — reattaching unconditionally")
        reattachPlayerLayer()
    }

    @objc func systemDidWake(_ notification: Notification) {
        WWLog.playback.notice("[\(self.screenId, privacy: .public)] systemDidWake (screensDidWake) fired — playRate=\(self.playRate), player.rate=\(self.player.rate), timeControlStatus=\(self.player.timeControlStatus.rawValue)")
        // Global source of truth, not `self.playRate` — same staleness `prepareFirstItem`'s
        // own doc comment already covers: this fires from a direct `NSWorkspace` notification, with
        // no guaranteed ordering against `VideoWallpaperView.updateNSView`'s next render (which is
        // what actually syncs `self.playRate`). A policy that only decides to pause once awake
        // (e.g. battery status, which needs its own notification to fire after wake) hasn't
        // necessarily updated the global value's SwiftUI-synced local mirror yet either, but reading
        // the global directly removes the render-cycle half of that lag.
        applyRateToPlayers(AppDelegate.shared.wallpaperViewModel.playRate)
        // Full system sleep/wake (lid close, or a long enough display sleep) is exactly the kind of
        // suspension that wedges AVPlayerView's render pipeline the same way lock/unlock does — see
        // `reattachPlayerLayer`.
        reattachPlayerLayer()
    }

    @objc private func windowOcclusionStateDidChange(_ notification: Notification) {
        applyRateToPlayers(playRate)

        // The rate-reassertion above (any window, not just ours) is cheap/idempotent and is all a
        // normal desktop/Space switch actually needs — confirmed live (2026-07-30) it alone was
        // already enough for playback to quietly resume on its own after one.
        //
        // This used to ALSO call the disruptive `reattachPlayerLayer()` (nil-then-reassign
        // `AVPlayerView.player`, which unavoidably blanks the layer for a frame) once occlusion had
        // lasted >= 2s, on the theory that a real lock screen lasts much longer than a quick Space
        // blip. That theory was wrong in practice: confirmed live (2026-07-31) via
        // `[1] became visible after 16.33s`/`24.63s — calling reattachPlayerLayer()` entries that
        // lined up with nothing but ordinary desktop-switching (no lock/unlock, no sleep in that
        // window) — an entirely normal few-seconds-to-tens-of-seconds visit to another desktop
        // easily clears a 2s bar, so this fired, and forced a visible black flash, on almost every
        // real switch. There's no duration that reliably separates "quick Space blip" from "normal
        // desktop visit" — both routinely span the same few-second-to-a-minute range — so gating on
        // elapsed occlusion time here doesn't work. The genuine lock-screen case this was guarding
        // against is fully covered by `screenDidUnlock` below, which fires unconditionally off
        // `LockScreenSync`'s ground-truth Darwin notification, not off occlusion timing at all — so
        // nothing is lost by no longer also trying (and misfiring) here.
        guard let ownWindow = playerView?.window else { return }
        let isVisible = ownWindow.occlusionState.contains(.visible)
        WWLog.playback.debug("[\(self.screenId, privacy: .public)] occlusionStateDidChange (checking own window directly) — visible=\(isVisible)")
    }

    /// Detaches and reattaches the player from its `AVPlayerView` to force AVKit to rebuild its
    /// internal render pipeline. Confirmed via live log analysis (2026-07-29): after a lock/unlock
    /// cycle, `player.rate` reports 1.0 (AVFoundation thinks it's playing) but the IQ-CA compositing
    /// layer shows `displayed: 0` against hundreds of `enqueued` frames — the pipeline is wedged,
    /// not paused, so re-asserting `.rate` (which only ever toggles play/pause state) does nothing.
    /// Nil-ing `AVPlayerView.player` and reassigning it forces a fresh render connection instead.
    private func reattachPlayerLayer() {
        guard let view = playerView else {
            WWLog.playback.notice("[\(self.screenId, privacy: .public)] reattachPlayerLayer called but playerView is nil")
            return
        }
        // See `lastReattachAt`'s doc comment — collapses the wake+unlock double-fire into one run.
        let now = Date()
        guard now.timeIntervalSince(lastReattachAt) > 2 else {
            WWLog.playback.notice("[\(self.screenId, privacy: .public)] reattachPlayerLayer skipped — already ran \(now.timeIntervalSince(self.lastReattachAt), format: .fixed(precision: 2))s ago")
            return
        }
        lastReattachAt = now
        WWLog.playback.notice("[\(self.screenId, privacy: .public)] reattachPlayerLayer RUNNING — before: rate=\(self.player.rate), timeControlStatus=\(self.player.timeControlStatus.rawValue)")
        view.player = nil
        view.player = player
        // See `systemDidWake`'s identical fix and comment — same staleness risk, since this is
        // called from `systemDidWake` (among other places) with no guaranteed sync beforehand.
        applyRateToPlayers(AppDelegate.shared.wallpaperViewModel.playRate)
        WWLog.playback.notice("[\(self.screenId, privacy: .public)] reattachPlayerLayer DONE — after: rate=\(self.player.rate), timeControlStatus=\(self.player.timeControlStatus.rawValue)")
    }
}
