//
//  LockScreenSurface.swift
//  WallwrightLockScreenExtension
//
//  One remote CAContext/plain CALayer per (displayID) — no Metal, no vendored renderer. See
//  reference/WallpaperMachine/Extension/WallpaperSurface.swift's own `init` for the CAContext/
//  CALayer setup pattern this mirrors (read in full this session); everything else here is new
//  and much smaller, since Wallwright only ever needs to decode a plain video file, not render an
//  arbitrary Wallpaper Engine scene graph.
//
//  Two content paths, proven live in this order (2026-10-28):
//  - M0, static image: a one-time CGImage-to-IOSurface decode (`applyImage`) — proved the private
//    CAContext/XPC pipeline end to end with the smallest possible rendering surface, so an ABI
//    mistake would be cheap to diagnose. Confirmed working against the real WallpaperAgent: a
//    clean acquire/snapshot/update round trip, no errors, nothing crashed.
//  - M1, live video (`applyVideo`): `AVPlayerItemVideoOutput` pulls decoded frames as
//    IOSurface-backed `CVPixelBuffer`s directly — no per-frame CGImage/CPU copy, unlike M0's
//    one-time still. The poster image from `applyImage` stays on screen until the first real
//    video frame is ready, then frames replace it on a timer matching the video's frame rate (see
//    `sourceFrameRate`'s own doc comment).
//

import AVFoundation
import AppKit
import CoreGraphics
import CoreVideo
import IOKit.ps
import IOSurface

@MainActor
final class LockScreenSurface {
    let context: CAContext
    private let root: CALayer
    private var currentImageSurface: IOSurface?
    /// A frame with a picture in it, for the battery still when the first frame is blank. Decoded
    /// when first shown.
    private var batteryImageName: String?
    private var batteryImageSurface: IOSurface?

    private var player: AVPlayer?
    private var videoOutput: AVPlayerItemVideoOutput?
    private var frameTimer: Timer?
    private var loopObserver: NSObjectProtocol?

    /// The video's own frame rate, capped by `startFrameTimer` at 60 on power and 30 on battery.
    /// A fixed 12 here used to show only one frame in five of a 60fps video, which read as the
    /// lock screen playing slower than the desktop.
    private var sourceFrameRate: Double = 30
    private var timerRate: Double = 30
    /// Runs only while the screen is locked: pauses playback while the display is asleep (it used
    /// to keep decoding and pulling frames then) and follows power source changes. Polled, so it
    /// doesn't depend on this extension process receiving workspace sleep/wake notifications.
    private var playbackMonitor: Timer?
    private let displayID: CGDirectDisplayID
    /// The video this surface should play. The player for it only exists while the screen is
    /// locked: an idle one still holds a hardware decoder (measured 30MB) on the unlocked desktop.
    private var videoURL: URL?
    /// "Laptop on battery" asks for the still instead of the video while on battery.
    private var stillOnBattery = false
    /// Delays the release after unlock, so a quick re-lock reuses the player.
    private var releaseTimer: Timer?
    private static let releaseDelay: TimeInterval = 5
    private var playerCreatedAt: Date?
    private var framesShown = 0
    private var timerStartedAt: Date?

    init(displayID: UInt32?, size: CGSize, scale: CGFloat) throws {
        self.displayID = displayID ?? CGMainDisplayID()
        context = try WallpaperPrivateRuntime.context(displayID: displayID)
        root = CALayer()
        root.frame = CGRect(origin: .zero, size: size)
        root.contentsScale = scale
        root.contentsGravity = .resizeAspectFill
        context.layer = root
        CATransaction.flush()
    }

    /// Decodes `relativeImageName` (resolved against the exchange directory by
    /// `WallpaperPrivateRuntime.asset(_:)`, which already rejects path traversal) and installs it
    /// as this surface's content — both the live `root.contents` WallpaperAgent composites via the
    /// remote CAContext, and the cached `currentImageSurface` a later `snapshot` XPC call can
    /// answer from without redoing any decode work. Also used as `applyVideo`'s poster frame, and
    /// as `snapshot`'s answer even while video is playing — a live video frame is never cached for
    /// that purpose, since the poster is a perfectly representative cheap stand-in and avoids
    /// synchronizing with the frame timer from an XPC callout.
    func applyImage(relativeImageName: String) throws {
        stopVideo()
        batteryImageName = nil
        batteryImageSurface = nil
        let surface = try Self.surface(named: relativeImageName)
        currentImageSurface = surface
        installContents(surface)
    }

    private static func surface(named relativeImageName: String) throws -> IOSurface {
        let url = try WallpaperPrivateRuntime.asset(relativeImageName)
        guard let image = NSImage(contentsOf: url),
            let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else {
            throw WallpaperPrivateRuntime.failure("Could not decode lock-screen image: \(relativeImageName)")
        }
        return try ioSurface(from: cgImage)
    }

    /// What to show while no video plays, also `snapshot`'s answer.
    var stillSurface: IOSurface? {
        guard holdsStill, let batteryImageName else { return currentImageSurface }
        if batteryImageSurface == nil { batteryImageSurface = try? Self.surface(named: batteryImageName) }
        return batteryImageSurface ?? currentImageSurface
    }

    private func showStill() {
        if let stillSurface { installContents(stillSurface) }
    }

    /// Shows `relativePosterName` immediately (so there's never a blank frame while the video
    /// loads), then starts pulling live decoded frames from `relativeVideoName` once playback
    /// actually produces them. Muted unconditionally — matches every other "lock screen/
    /// background" decode path in this app (see `VideoWallpaperViewModel`), nobody expects sound
    /// from behind the lock screen. Loops via the same `AVPlayerItemDidPlayToEndTime` + seek-to-
    /// zero pattern already proven in `VideoWallpaperViewModel.swift`.
    func applyVideo(
        relativeVideoName: String, relativePosterName: String, stillOnBattery: Bool, batteryStillName: String?
    ) throws {
        try applyImage(relativeImageName: relativePosterName)
        self.stillOnBattery = stillOnBattery
        batteryImageName = batteryStillName
        showStill()

        let url = try WallpaperPrivateRuntime.asset(relativeVideoName)
        videoURL = url
        WallpaperPrivateRuntime.log("applyVideo: ready for \(relativeVideoName)")

        // Only auto-play if the screen is ACTUALLY locked right now — `acquire` can be (and
        // confirmed live, 2026-10-29, routinely is) called while the Mac is sitting unlocked on
        // the normal desktop (WallpaperAgent bookkeeping/export, not real on-screen display).
        // `pauseVideo()`/`resumeVideo()` only react to the NEXT lock/unlock transition, so without
        // this check, a surface acquired while already unlocked would decode indefinitely with
        // nothing to ever tell it to stop. The poster frame from `applyImage` above stays showing
        // either way — nothing is visibly blank.
        if Self.isScreenCurrentlyLocked() {
            resumeVideo()
        }
    }

    private func makePlayer(for url: URL) {
        playerCreatedAt = Date()
        loggedFirstFrame = false
        pullAttempts = 0
        pullFailures = 0
        let item = Self.videoOnlyItem(url: url)
        let sourceRate = AVURLAsset(url: url).tracks(withMediaType: .video).first?.nominalFrameRate ?? 0
        sourceFrameRate = sourceRate > 0 ? Double(sourceRate) : 30
        // Same cap `VideoWallpaperViewModel` already applies to the desktop player — without it,
        // AVFoundation falls back to its network-streaming heuristic and buffers several seconds
        // of decoded frames ahead, which is pure wasted RAM for a local file nobody is pre-seeking.
        item.preferredForwardBufferDuration = 1.0
        // The video's own kind of color (4:2:0 YCbCr), which Core Animation shows directly, not
        // BGRA. Asking for BGRA made the decoder hold converted copies as well: measured
        // 2026-11-29 on a 4K file, 596-628MB of decoder memory against 236MB for this. Drawn
        // through Core Animation into memory, 26 library videos came out the same either way to
        // within 1 of 255 in overall color (2026-11-30).
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ])
        item.add(output)
        videoOutput = output

        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .none
        // Local file playback shouldn't wait to buffer ahead before starting — same reasoning
        // `VideoWallpaperViewModel` already applies to the desktop player (see its own doc
        // comment): waiting is what produces a one-frame black flash at a loop boundary.
        player.automaticallyWaitsToMinimizeStalling = false
        // Defaults to true on macOS, which independently asserts "don't let the display sleep"
        // for as long as this player is actively playing — completely separate from, and able to
        // silently override, `LockScreenSync`'s own deliberately bounded 2-minute assertion (see
        // that file's own header comment on the 2h32m incident this exact mechanism caused once
        // already, there via `IOPMAssertionCreateWithName` instead of this property). Left at the
        // default here, a looping muted video would keep reasserting it for as long as the screen
        // stayed locked, defeating that bound through a different path than the one already fixed.
        player.preventsDisplaySleepDuringVideoPlayback = false
        self.player = player

        loopObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak player] _ in
            player?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    /// Back to the poster, which is the video's first frame, so the next lock starts the video
    /// from the beginning with no visible jump.
    private func releasePlayer() {
        releaseTimer?.invalidate()
        releaseTimer = nil
        guard player != nil else { return }
        removePlayer()
        showStill()
        WallpaperPrivateRuntime.log("Released video player")
    }

    private func removePlayer() {
        if let loopObserver { NotificationCenter.default.removeObserver(loopObserver) }
        loopObserver = nil
        player?.pause()
        if let item = player?.currentItem, let videoOutput { item.remove(videoOutput) }
        videoOutput = nil
        player = nil
    }

    private var loggedFirstFrame = false
    private var pullAttempts = 0
    private var pullFailures = 0

    private func pullVideoFrame() {
        pullAttempts += 1
        guard let player, let item = player.currentItem, let output = videoOutput else {
            pullFailures += 1
            return
        }
        let time = item.currentTime()
        guard output.hasNewPixelBuffer(forItemTime: time) else {
            pullFailures += 1
            if pullAttempts % 600 == 0 {
                WallpaperPrivateRuntime.debugLog("pullVideoFrame: no new pixel buffer (attempts=\(pullAttempts) failures=\(pullFailures) time=\(time.seconds))")
            }
            return
        }
        guard let pixelBuffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else {
            pullFailures += 1
            WallpaperPrivateRuntime.log("pullVideoFrame: hasNewPixelBuffer true but copyPixelBuffer returned nil")
            return
        }
        guard let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else {
            pullFailures += 1
            WallpaperPrivateRuntime.log("pullVideoFrame: pixel buffer has no IOSurface backing (format=\(CVPixelBufferGetPixelFormatType(pixelBuffer)))")
            return
        }
        if !loggedFirstFrame {
            loggedFirstFrame = true
            let delay = Date().timeIntervalSince(playerCreatedAt ?? Date()) * 1000
            let code = CVPixelBufferGetPixelFormatType(pixelBuffer)
            let format = String(bytes: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }, encoding: .ascii) ?? String(code)
            WallpaperPrivateRuntime.log("pullVideoFrame: first real frame installed (format=\(format), attempts=\(pullAttempts), \(Int(delay))ms after creating the player)")
        }
        framesShown += 1
        installContents(surface)
    }

    private func startFrameTimer() {
        stopFrameTimer()
        framesShown = 0
        timerStartedAt = Date()
        timerRate = targetFrameRate()
        let timer = Timer(timeInterval: 1 / Self.askRate(showing: timerRate, of: sourceFrameRate), repeats: true) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.pullVideoFrame() }
        }
        frameTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopFrameTimer() {
        frameTimer?.invalidate()
        frameTimer = nil
        guard let startedAt = timerStartedAt else { return }
        timerStartedAt = nil
        let seconds = Date().timeIntervalSince(startedAt)
        guard seconds >= 1 else { return }
        WallpaperPrivateRuntime.log(String(
            format: "playback: showed %.1f fps over %.0fs (target %.0f)",
            Double(framesShown) / seconds, seconds, timerRate
        ))
    }

    private static func isOnBattery() -> Bool {
        let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        let source = snapshot.flatMap { IOPSGetProvidingPowerSourceType($0)?.takeUnretainedValue() as String? }
        return source == kIOPSBatteryPowerValue
    }

    private func targetFrameRate() -> Double {
        min(sourceFrameRate, Self.isOnBattery() ? 30 : 60)
    }

    /// How often to ask the video for a new frame. Asking just as often as a 60fps video makes
    /// them, the two can fall into step so that one frame is missed and the next has already
    /// passed it. Measured 2026-12-02 in a windowless copy of this player on a 4096x2304 file:
    /// 7 of 31 runs lost frames (down to 39fps of 60); asking twice as often, none of 26.
    ///
    /// Not when the cap is below the video's rate (60fps on battery), where asking more often
    /// would show more than the cap. Not at 30fps and below either: nothing was lost there, so
    /// it would only add wakeups.
    private static func askRate(showing target: Double, of source: Double) -> Double {
        target > 30.5 && source <= target + 0.5 ? target * 2 : target
    }

    private var holdsStill: Bool { stillOnBattery && Self.isOnBattery() }

    /// Starts, stops or re-times playback to match the display and power state right now.
    private func updatePlayback() {
        if holdsStill {
            // Unplugged while locked: drop the player, which puts the still back.
            guard player != nil else { return }
            WallpaperPrivateRuntime.log("On battery: showing the still")
            stopFrameTimer()
            releasePlayer()
        } else if CGDisplayIsAsleep(displayID) != 0 {
            guard frameTimer != nil else { return }
            WallpaperPrivateRuntime.log("Display asleep — paused playback")
            stopFrameTimer()
            player?.pause()
        } else if frameTimer == nil || timerRate != targetFrameRate() {
            startPlayback()
        }
    }

    private func startPlayback() {
        guard let videoURL else { return }
        if player == nil { makePlayer(for: videoURL) }
        startFrameTimer()
        player?.play()
    }

    private func installContents(_ surface: IOSurface) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.contents = surface
        CATransaction.commit()
    }

    /// Strips any audio track before handing the item to `AVPlayer`, same pattern (and same
    /// synchronous, deprecated-but-fine `tracks(withMediaType:)` API) as
    /// `VideoWallpaperViewModel.videoOnlyItem(asset:)` — `player.isMuted = true` above silences
    /// output, not decode, so a wallpaper with an audio track would otherwise still spin up a
    /// CoreAudio/AudioToolbox decode pipeline here for sound nobody can hear behind the lock
    /// screen. Falls back to the plain URL item on any failure, never fails the whole surface over
    /// a missing optimization.
    private static func videoOnlyItem(url: URL) -> AVPlayerItem {
        let asset = AVURLAsset(url: url)
        guard let videoTrack = asset.tracks(withMediaType: .video).first,
            !asset.tracks(withMediaType: .audio).isEmpty
        else {
            return AVPlayerItem(url: url)
        }
        let composition = AVMutableComposition()
        guard
            let compositionTrack = composition.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else {
            return AVPlayerItem(url: url)
        }
        do {
            try compositionTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: asset.duration), of: videoTrack, at: .zero)
        } catch {
            return AVPlayerItem(url: url)
        }
        compositionTrack.preferredTransform = videoTrack.preferredTransform
        return AVPlayerItem(asset: composition)
    }

    /// Point-in-time lock-state check, used only at `applyVideo`'s own startup decision — ongoing
    /// state changes are driven by the real Darwin lock/unlock notifications in
    /// `LockScreenController`, not by polling this. `CGSessionCopyCurrentDictionary` is a public
    /// CoreGraphics API (no private framework, no entitlement) that works the same from a sandboxed
    /// process.
    private static func isScreenCurrentlyLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    /// Stops decoding without tearing the player down — unlike `stopVideo()`/`invalidate()`,
    /// resumable via `resumeVideo()`. Exists because WallpaperAgent itself doesn't invalidate this
    /// surface promptly on unlock — confirmed live (2026-10-28): it keeps an acquired surface alive
    /// for up to 5 minutes ("Scheduling disconnection for 5 minutes from now"), and without this,
    /// `frameTimer` kept pulling frames and `player` kept decoding via hardware VideoToolbox the
    /// entire time, on the normal unlocked desktop, for no one to see. `LockScreenController`
    /// drives this directly from the real Darwin lock/unlock notifications, not from WallpaperAgent's
    /// own (much coarser) acquire/invalidate lifecycle.
    func pauseVideo() {
        // The monitor runs without a player too, while on battery shows the still.
        playbackMonitor?.invalidate()
        playbackMonitor = nil
        guard player != nil else { return }
        stopFrameTimer()
        player?.pause()
        releaseTimer?.invalidate()
        let timer = Timer(timeInterval: Self.releaseDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.releasePlayer() }
        }
        releaseTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Reverses `pauseVideo()`. A no-op if there's no video configured (image-only wallpaper) or
    /// it's already running.
    func resumeVideo() {
        guard videoURL != nil, playbackMonitor == nil else { return }
        releaseTimer?.invalidate()
        releaseTimer = nil
        let monitor = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePlayback() }
        }
        playbackMonitor = monitor
        RunLoop.main.add(monitor, forMode: .common)
        // The monitor above starts the video if the power cable is plugged in.
        if holdsStill {
            releasePlayer()
            showStill()
            WallpaperPrivateRuntime.log("Screen locked on battery: showing the still")
            return
        }
        // The video starts from its first frame. A paused player keeps the frame it stopped on.
        if player == nil { showStill() }
        // Started without asking whether the display is asleep: waiting on that answer here would
        // cost a full monitor tick (1s) before the first frame if the display reported asleep
        // while locking. If it really is asleep, the monitor pauses playback within a second.
        WallpaperPrivateRuntime.log("Starting playback; display reports asleep: \(CGDisplayIsAsleep(displayID) != 0)")
        startPlayback()
    }

    /// Tears down the player/timer/observer — called before switching to a different content type
    /// and from `invalidate()`, so a rapid image/video toggle or a WallpaperAgent-initiated
    /// teardown never leaves a decode timer or observer running against a surface nobody reads
    /// from anymore.
    private func stopVideo() {
        playbackMonitor?.invalidate()
        playbackMonitor = nil
        releaseTimer?.invalidate()
        releaseTimer = nil
        stopFrameTimer()
        videoURL = nil
        removePlayer()
    }

    func invalidate() {
        stopVideo()
        context.invalidate()
    }

    /// CGImage → IOSurface, drawn directly into the surface's own backing memory (no intermediate
    /// CGImage-to-Data copy) — the same BGRA/premultiplied-first pixel layout
    /// `WallpaperPrivateRuntime.snapshotReply(_:)` hands back to WallpaperAgent unmodified.
    private static func ioSurface(from cgImage: CGImage) throws -> IOSurface {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else {
            throw WallpaperPrivateRuntime.failure("Lock-screen image has invalid dimensions.")
        }
        let properties: [IOSurfacePropertyKey: Any] = [
            .width: width,
            .height: height,
            .bytesPerElement: 4,
            .pixelFormat: kCVPixelFormatType_32BGRA,
        ]
        guard let surface = IOSurface(properties: properties) else {
            throw WallpaperPrivateRuntime.failure("Could not allocate IOSurface for lock-screen image.")
        }
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        guard
            let drawContext = CGContext(
                data: surface.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: surface.bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            )
        else {
            throw WallpaperPrivateRuntime.failure("Could not create a draw context for the lock-screen image.")
        }
        drawContext.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return surface
    }
}

/// Owns every active surface (one per WallpaperAgent-issued id) and answers the XPC calls
/// `LockScreenExtension.swift` forwards to it. Much smaller than
/// `reference/WallpaperMachine/Extension/WallpaperController.swift`'s own controller — no
/// multi-scene replace-in-place logic, since Wallwright only ever has one configured wallpaper at
/// a time (M0/M1 force-select, no System Settings picker — see the approved plan's Phase 2,
/// deferred).
@MainActor
final class LockScreenController {
    static let shared = LockScreenController()
    private var surfaces: [UUID: LockScreenSurface] = [:]
    private var configuration: LockScreenExchangeConfig?
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        reload()
        let darwinCenter = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            darwinCenter, observer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                let controller = Unmanaged<LockScreenController>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async { controller.reload() }
            }, LockScreenExchangeConfig.changedNotification as CFString, nil, .deliverImmediately
        )
        // Same ground-truth Darwin notifications `LockScreenSync.swift` listens to in the main
        // app — a sandboxed XPC extension can listen to these directly too, no entitlement needed.
        // Driving pause/resume from here instead of from WallpaperAgent's own acquire/invalidate
        // lifecycle is what actually stops decoding promptly on unlock — see `pauseVideo()`'s own
        // doc comment for why that lifecycle alone isn't enough.
        CFNotificationCenterAddObserver(
            darwinCenter, observer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                let controller = Unmanaged<LockScreenController>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async { controller.pauseAll() }
            }, "com.apple.sessionagent.screenIsUnlocked" as CFString, nil, .deliverImmediately
        )
        CFNotificationCenterAddObserver(
            darwinCenter, observer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                let controller = Unmanaged<LockScreenController>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async { controller.resumeAll() }
            }, "com.apple.sessionagent.screenIsLocked" as CFString, nil, .deliverImmediately
        )
    }

    private func pauseAll() {
        for surface in surfaces.values { surface.pauseVideo() }
        WallpaperPrivateRuntime.log("Screen unlocked — paused \(surfaces.count) surface(s)")
    }

    private func resumeAll() {
        for surface in surfaces.values { surface.resumeVideo() }
        WallpaperPrivateRuntime.log("Screen locked — resumed \(surfaces.count) surface(s)")
    }

    func reload() {
        let next = try? WallpaperPrivateRuntime.configuration()
        guard next != configuration else { return }
        configuration = next
        guard let next else {
            WallpaperPrivateRuntime.log("Configuration unavailable — no wallpaper to show.")
            return
        }
        for surface in surfaces.values { try? Self.apply(next, to: surface) }
        WallpaperPrivateRuntime.log("Configuration loaded revision=\(next.revision)")
    }

    /// M1 if `videoFileName` is set, M0's static image otherwise — the one place this branch is
    /// made, used by both `reload()` (an already-acquired surface picking up a new selection) and
    /// `acquire()` (a freshly created one).
    private static func apply(_ configuration: LockScreenExchangeConfig, to surface: LockScreenSurface) throws {
        if let videoFileName = configuration.videoFileName {
            try surface.applyVideo(
                relativeVideoName: videoFileName, relativePosterName: configuration.imageFileName,
                stillOnBattery: configuration.stillOnBattery ?? false,
                batteryStillName: configuration.batteryImageFileName)
        } else {
            try surface.applyImage(relativeImageName: configuration.imageFileName)
        }
    }

    func acquire(id value: Any?, request: Any?, reply: @escaping (Any?, Error?) -> Void) {
        do {
            guard let id = WallpaperPrivateRuntime.identifier(value), let request,
                let destination = WallpaperPrivateRuntime.field("destination", in: request),
                let size = WallpaperPrivateRuntime.field("size", in: destination) as? CGSize,
                let scale = WallpaperPrivateRuntime.field("scaleFactor", in: destination) as? CGFloat
            else {
                throw WallpaperPrivateRuntime.failure("Unsupported lock-screen creation request.")
            }
            let displayID = WallpaperPrivateRuntime.field("directDisplayID", in: destination) as? UInt32
            // Diagnostic — see WallpaperPrivateRuntime.describeFields's own doc comment. Removed
            // once it's established whether a screen-saver-context acquire carries a
            // distinguishing field this handler should branch on.
            WallpaperPrivateRuntime.debugLog(
                "acquire request fields: \(WallpaperPrivateRuntime.describeFields(request))"
            )
            reload()
            guard let configuration else {
                throw WallpaperPrivateRuntime.failure("No Wallwright wallpaper is configured for the lock screen.")
            }
            let surface = try surfaces[id] ?? LockScreenSurface(displayID: displayID, size: size, scale: scale)
            try Self.apply(configuration, to: surface)
            surfaces[id] = surface
            let contextReply = try WallpaperPrivateRuntime.contextReply(surface.context.contextId)
            reply(contextReply, nil)
            WallpaperPrivateRuntime.log("Acquired id=\(id) display=\(displayID.map(String.init) ?? "nil")")
        } catch {
            WallpaperPrivateRuntime.log("Acquire failed: \(error.localizedDescription)")
            reply(nil, error)
        }
    }

    func update(id value: Any?, request: Any?) throws {
        guard let id = WallpaperPrivateRuntime.identifier(value), surfaces[id] != nil else {
            throw WallpaperPrivateRuntime.failure("Unknown lock-screen surface.")
        }
        // M0 has nothing per-update to change (one static image, no presentation/activity-driven
        // behavior yet) — accepting the call without error is enough for WallpaperAgent to
        // consider the surface alive.
    }

    func invalidate(id value: Any?) {
        guard let id = WallpaperPrivateRuntime.identifier(value) else { return }
        surfaces[id]?.invalidate()
        surfaces.removeValue(forKey: id)
    }

    func snapshot(id value: Any?, reply: @escaping (Any?, Error?) -> Void) {
        guard let id = WallpaperPrivateRuntime.identifier(value), let surface = surfaces[id],
            let imageSurface = surface.stillSurface
        else {
            reply(nil, WallpaperPrivateRuntime.failure("No lock-screen snapshot is available yet."))
            return
        }
        do {
            let snapshotReply = try WallpaperPrivateRuntime.snapshotReply(imageSurface)
            reply(snapshotReply, nil)
        } catch {
            reply(nil, error)
        }
    }
}
