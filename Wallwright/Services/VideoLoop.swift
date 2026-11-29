//
//  VideoLoop.swift
//  Wallwright
//
//  Plays one video over and over without the pause at each restart.
//

import AVFoundation
import Combine

/// Wraps `AVPlayerLooper`, which queues the next pass before the current one ends. Jumping back
/// with a seek when the item ended instead held the last frame for a moment on every restart
/// (measured 2026-11-29: 88-100ms on a 4K 30fps wallpaper against 33ms between frames, and
/// 33-39ms with the looper).
///
/// The looper plays copies of the item it's given, so `player.currentItem` changes on every pass.
/// Nothing outside should hold on to an item: use `onLoop`, `onFailure` and `onFirstItemReady`.
///
/// Main thread only.
final class VideoLoop {
    let player = AVQueuePlayer()

    /// A pass finished and the next one has begun.
    var onLoop: (() -> Void)?
    /// The video couldn't be played. Called at most once per `start`.
    var onFailure: ((String) -> Void)?

    private var looper: AVPlayerLooper?
    private var observers = Set<AnyCancellable>()
    private var firstReady: AnyCancellable?

    /// False before the first `start` and after `stop`.
    var isLoaded: Bool { looper != nil }

    /// The part of the file to repeat. Invalid, which the looper reads as the whole file, unless
    /// a trim leaves something real to play: the looper raises an exception on an empty range.
    static func range(trimStart: Double?, trimEnd: Double?, duration: CMTime) -> CMTimeRange {
        let total = duration.seconds
        guard total.isFinite, total > 0 else { return .invalid }
        let start = min(max(trimStart ?? 0, 0), total)
        let end = trimEnd.map { $0 > 0 ? min($0, total) : total } ?? total
        guard end - start >= minimumLength, start > 0 || end < total else { return .invalid }
        return CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            end: CMTime(seconds: end, preferredTimescale: 600)
        )
    }

    private static let minimumLength = 0.1

    /// Replaces whatever was loaded. Leaves the player's rate to the caller.
    func start(template: AVPlayerItem, range: CMTimeRange) {
        stop()
        let looper = AVPlayerLooper(player: player, templateItem: template, timeRange: range)
        self.looper = looper
        var reportedFailure = false
        let fail: (Error?) -> Void = { [weak self] error in
            guard !reportedFailure else { return }
            reportedFailure = true
            self?.onFailure?(error?.localizedDescription ?? "unknown")
        }

        looper.publisher(for: \.loopCount)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak looper] count in
                // A stale count from a replaced looper must not count as a pass of the new one.
                guard let self, count > 0, self.looper === looper else { return }
                self.onLoop?()
            }
            .store(in: &observers)

        // The looper fails when it can't use the template at all; an item fails when playing it
        // goes wrong later (a vanished or unreadable file).
        looper.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak looper] status in
                guard status == .failed, self?.looper === looper else { return }
                fail(looper?.error)
            }
            .store(in: &observers)
        player.publisher(for: \.currentItem)
            .map { item -> AnyPublisher<AVPlayerItem?, Never> in
                guard let item else { return Just(nil).eraseToAnyPublisher() }
                return item.publisher(for: \.status).map { $0 == .failed ? item : nil }.eraseToAnyPublisher()
            }
            .switchToLatest()
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak looper] item in
                guard self?.looper === looper else { return }
                fail(item.error)
            }
            .store(in: &observers)
    }

    /// Runs `action` once, with the first item that's ready to play. Replaces an earlier request,
    /// and is dropped if the video is replaced first.
    func onFirstItemReady(_ action: @escaping (AVPlayerItem) -> Void) {
        firstReady = player.publisher(for: \.currentItem)
            .compactMap { $0 }
            .map { item in item.publisher(for: \.status).filter { $0 == .readyToPlay }.map { _ in item } }
            .switchToLatest()
            .first()
            .receive(on: DispatchQueue.main)
            .sink(receiveValue: action)
    }

    /// Releases every copy of the item, which is what lets the video decoder go.
    func stop() {
        observers.removeAll()
        firstReady = nil
        looper?.disableLooping()
        looper = nil
        player.removeAllItems()
    }
}
