//
//  LockScreenLoop.swift
//  Wallwright
//
//  What the lock screen plays and how often it asks for frames. Compiled into both
//  WallwrightLockScreenExtension, which uses it, and the app, so that tests can reach it.
//

import AVFoundation

enum LockScreenLoop {
    /// A shorter video is lined up back to back until it lasts this long. Playing it again means
    /// jumping back to the start, which holds the picture for a moment, so that comes seldom
    /// instead of with every pass.
    static let minimumLength: TimeInterval = 120
    /// Enough for a video of a fifth of a second. A shorter one just jumps back sooner.
    static let maximumCopies = 600

    static func copies(of duration: TimeInterval) -> Int {
        guard duration > 0, duration.isFinite else { return 1 }
        return Int(max(1, min(Double(maximumCopies), (minimumLength / duration).rounded(.up))))
    }

    /// The video's picture alone, lined up as above. Without its sound, because muting silences
    /// output, not decoding. Falls back to the file as it is on any failure.
    static func item(url: URL) -> AVPlayerItem {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first else { return AVPlayerItem(url: url) }
        // From the first picture: a track can open on nothing, which would otherwise come round
        // with every copy.
        let start = track.segments.first { !$0.isEmpty }?.timeMapping.target.start ?? track.timeRange.start
        let range = CMTimeRange(start: start, end: track.timeRange.end)
        let count = copies(of: range.duration.seconds)
        if count == 1, asset.tracks(withMediaType: .audio).isEmpty { return AVPlayerItem(url: url) }
        let composition = AVMutableComposition()
        guard
            let lined = composition.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else {
            return AVPlayerItem(url: url)
        }
        do {
            try lined.insertTimeRanges(
                Array(repeating: NSValue(timeRange: range), count: count),
                of: Array(repeating: track, count: count), at: .zero)
        } catch {
            return AVPlayerItem(url: url)
        }
        lined.preferredTransform = track.preferredTransform
        return AVPlayerItem(asset: composition)
    }

    /// How often to ask for a new frame, to show `target` a second of a video that makes `source`.
    /// Asking just as often as the video makes them, the two can fall into step so that one frame
    /// is missed and the next has already passed it. Measured in a windowless copy of the player:
    /// at 60fps, 7 of 31 runs lost frames (down to 39), and none of 26 asking twice as often
    /// (2026-12-02). A 3s video at 25fps lined up as above showed 18.7 to 25 over 7 runs, and 25
    /// in all of 4 asking twice as often (2026-12-04).
    ///
    /// Not when the cap is below the video's rate (60fps on battery), where asking more often
    /// would show more than the cap.
    static func askRate(showing target: Double, of source: Double) -> Double {
        source <= target + 0.5 ? target * 2 : target
    }
}
