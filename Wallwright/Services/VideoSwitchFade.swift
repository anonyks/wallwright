//
//  VideoSwitchFade.swift
//  Wallwright
//
//  Dissolves from one video wallpaper to the next.
//

import AVKit

/// Holds the outgoing video's last frame over the player while the next video loads, then fades it
/// out. Without it the switch was a hard cut, and the player layer had nothing to show for a
/// moment (measured 2026-11-30 on 25 library videos: not ready for 10-55ms).
///
/// A still frame, not two videos playing at once: the outgoing decoder is released as before.
///
/// Call `prepare` as soon as a switch is asked for, then `grabFrame` until it has one, `cover`
/// right before the items are replaced, and `reveal` once the new video has a frame. If no frame can be had, nothing is covered and the
/// switch is a plain cut.
///
/// Main thread only.
final class VideoSwitchFade {
    static let duration: TimeInterval = 0.5

    private var output: AVPlayerItemVideoOutput?
    private weak var outputItem: AVPlayerItem?
    private var grabbedFrame: CVPixelBuffer?
    private(set) var cover: NSView?

    /// Starts collecting frames from the video that's about to be replaced. An output needs a
    /// moment before it has one to give (measured on 26 library videos: median 32-66ms by
    /// playback state, 135ms at most, also when paused).
    func prepare(item: AVPlayerItem?) {
        guard let item, item !== outputItem else { return }
        detachOutput()
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ])
        item.add(output)
        self.output = output
        outputItem = item
    }

    /// True once there's a frame of `item` to cover with, so the switch needn't wait longer.
    func grabFrame(of item: AVPlayerItem?) -> Bool {
        guard let output, let item, item === outputItem else { return false }
        if grabbedFrame == nil {
            grabbedFrame = output.copyPixelBuffer(forItemTime: item.currentTime(), itemTimeForDisplay: nil)
        }
        return grabbedFrame != nil
    }

    /// Puts the frame now showing over the player. `item` must still be the one given to
    /// `prepare`: a looping video moves on to a new item at each pass. A cover that's already up
    /// stays if there's no newer frame, so quick switches never uncover a half loaded video.
    func cover(playerView: AVPlayerView?, item: AVPlayerItem?) {
        defer { detachOutput() }
        guard let container = playerView?.contentOverlayView, let gravity = playerView?.videoGravity,
              let item, grabFrame(of: item), let frame = grabbedFrame,
              Self.canShowAsIs(frame, of: item),
              let surface = CVPixelBufferGetIOSurface(frame)?.takeUnretainedValue()
        else { return }

        let view = NSView(frame: container.bounds)
        view.autoresizingMask = [.width, .height]
        view.wantsLayer = true
        view.layer?.contents = surface
        view.layer?.contentsGravity = Self.contentsGravity(for: gravity)
        view.layer?.masksToBounds = true
        // Covers the new video too where Fit leaves bars.
        view.layer?.backgroundColor = NSColor.black.cgColor
        container.addSubview(view)
        cover?.removeFromSuperview()
        cover = view
    }

    /// Fades the cover out and removes it.
    func reveal() {
        guard let view = cover else { return }
        cover = nil
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            view.animator().alphaValue = 0
        }, completionHandler: {
            view.removeFromSuperview()
        })
    }

    /// Drops everything at once.
    func cancel() {
        detachOutput()
        cover?.removeFromSuperview()
        cover = nil
    }

    private func detachOutput() {
        if let output { outputItem?.remove(output) }
        output = nil
        outputItem = nil
        grabbedFrame = nil
    }

    /// A frame comes out as stored in the file. One that's meant to be turned, or stretched into
    /// another shape, would show wrong as a plain picture. A hair's difference in shape is let
    /// through: one library video has pixels 1921:1920.
    private static func canShowAsIs(_ frame: CVPixelBuffer, of item: AVPlayerItem) -> Bool {
        guard let track = item.tracks.compactMap(\.assetTrack).first(where: { $0.mediaType == .video }) else { return false }
        let turn = track.preferredTransform
        guard turn.a == 1, turn.b == 0, turn.c == 0, turn.d == 1 else { return false }
        let shown = item.presentationSize
        let width = CGFloat(CVPixelBufferGetWidth(frame)), height = CGFloat(CVPixelBufferGetHeight(frame))
        guard shown.width > 0, shown.height > 0, height > 0 else { return false }
        return abs((shown.width / shown.height) / (width / height) - 1) < 0.005
    }

    static func contentsGravity(for gravity: AVLayerVideoGravity) -> CALayerContentsGravity {
        switch gravity {
        case .resize: return .resize
        case .resizeAspect: return .resizeAspect
        default: return .resizeAspectFill
        }
    }
}
