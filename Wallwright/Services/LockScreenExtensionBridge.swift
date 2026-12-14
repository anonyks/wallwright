//
//  LockScreenExtensionBridge.swift
//  Wallwright
//
//  The main app's side of the ExtensionKit wallpaper: hands the current video to
//  WallwrightLockScreenExtension through LockScreenExchangeConfig (shared with the extension
//  target), selects the extension as the system's desktop and lock screen wallpaper and screen
//  saver, then restarts WallpaperAgent so it picks the selection up.
//
//  Proven live end to end (2026-10-28): a manual out-of-band invocation produced a clean
//  acquire/snapshot/update/export round trip against the real WallpaperAgent (no errors, nothing
//  crashed), and the duck-video test wallpaper used for that test played live, muted, on the real
//  lock screen. It is a private interface and can break on any macOS update.
//

import AVFoundation
import AppKit
import IOKit.graphics

final class LockScreenExtensionBridge {
    static let shared = LockScreenExtensionBridge()

    private let providerID = "com.wallwright.Wallwright.LockScreenExtension"
    /// Must match `LockScreenSettingsProvider`'s `WallpaperChoiceIdentity.descriptor.configuration`
    /// (`Data("current".utf8)`) byte for byte — see `updateWallpaperStore()`'s own doc comment.
    private let choiceConfiguration = Data("current".utf8)
    private let storePath = NSString(
        string: "~/Library/Application Support/com.apple.wallpaper/Store/Index.plist"
    ).expandingTildeInPath
    private let imageFileName = "lock-screen.jpg"
    private let videoFileName = "lock-screen.mov"
    private let batteryImageFileName = "lock-screen-battery.jpg"

    /// The wallpaper last handed to `publish(wallpaper:)`, so `republishCurrent()` can re-assert
    /// our selection without the caller needing to carry a `WEWallpaper` around.
    private var lastWallpaper: WEWallpaper?
    /// Same for a still picture (`publishStill`), never set together with `lastWallpaper`.
    private var lastStill: WEWallpaper?

    /// What the last publish that went through handed over. `publish(imageURL:videoURL:)` skips its
    /// copy, store write and restart when nothing would change. Added after confirmed-live evidence
    /// (2026-10-28, via the extension's own file log) that the visible "static" symptom was
    /// WallpaperAgent being killed and relaunched every few seconds, which never let playback run
    /// long enough to look alive.
    private var lastPublished: PublishedContent?
    /// The configuration the extension has now, kept so a settings change can be passed on alone.
    private var lastConfig: LockScreenExchangeConfig?
    /// From "Laptop on battery". Only touched on the `DesktopUpdates` queue.
    private var stillOnBattery = false

    /// The files of one publish, with their sizes and dates: a crop rewrites a video under the
    /// same name, and the lock screen has to get the new one.
    struct PublishedContent: Equatable {
        private struct File: Equatable {
            let path: String
            let size: Int?
            let modified: Date?
        }

        private let files: [File]

        init(_ urls: [URL]) {
            files = urls.map { url in
                // Not `resourceValues`, which a URL caches.
                let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
                return File(
                    path: url.path, size: attributes?[.size] as? Int,
                    modified: attributes?[.modificationDate] as? Date)
            }
        }
    }

    private init() {}

    /// Publishes a video wallpaper, with the video's own first frame as the poster (see `poster`),
    /// falling back to the wallpaper's existing preview thumbnail if that decode fails for any
    /// reason.
    func publish(wallpaper: WEWallpaper) {
        lastWallpaper = wallpaper
        lastStill = nil
        let directory = wallpaper.wallpaperDirectory
        let videoURL = directory.appending(path: wallpaper.project.file)
        let poster = Self.poster(for: videoURL, in: directory)
        publish(
            imageURL: poster ?? directory.appending(path: wallpaper.project.preview),
            videoURL: videoURL,
            batteryImageURL: poster.flatMap { Self.batteryStill(for: videoURL, in: directory, poster: $0) })
    }

    /// Shows a still picture on the lock screen and the screen saver, not the desktop. Both read
    /// the "Idle" wallpaper, which taking a video down leaves empty, and macOS then shows its own
    /// default (2026-12-13: Apple's aerials ran with it empty, ours with this extension in it).
    func publishStill(wallpaper: WEWallpaper) {
        lastStill = wallpaper
        lastWallpaper = nil
        let directory = wallpaper.wallpaperDirectory
        let source = directory.appending(path: wallpaper.project.file)
        // A Dynamic Desktop picture gets the frame for the time, as on the desktop.
        let frame = wallpaper.project.isDynamicDesktop == true ? Self.currentFrame(of: source) : nil
        publish(imageURL: Self.lockStill(for: source, in: directory, frame: frame) ?? source, lockScreenOnly: true)
    }

    /// Again for the time of day; nothing for a video.
    func republishStill() {
        guard let lastStill else { return }
        publishStill(wallpaper: lastStill)
    }

    /// `currentFrameIndex` reads `NSApp` (main thread only) for 2 frames, so that case reads the setting.
    static func currentFrame(of source: URL) -> Int {
        let count = DynamicDesktopHEIC.frameCount(in: source)
        if count == 2 { return UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" ? 1 : 0 }
        return DynamicDesktopHEIC.currentFrameIndex(frameCount: count)
    }

    /// The picture (or its `frame`) as a JPEG at the biggest screen's size, next to the original.
    /// Reused until the picture changes; nil if it can't be made.
    static func lockStill(for source: URL, in directory: URL, frame: Int? = nil) -> URL? {
        let bounds = largestPanelPixels()
        let prefix = frame.map { String(format: "\(stillPrefix)-f%02d", $0) } ?? stillPrefix
        guard
            let url = savedPoster(in: directory, for: source, covering: bounds, prefix: prefix)
                ?? decodedStill(at: source, covering: bounds, frame: frame ?? 0).flatMap({
                    save($0, in: directory, covering: bounds, prefix: prefix)
                })
        else { return nil }
        pruneStills(in: directory, keeping: url)
        return url
    }

    /// Removes other stills once they are 12 hours old: the desktop picture can still be an earlier
    /// frame, and a file removed under it would bring macOS's default back.
    static func pruneStills(in directory: URL, keeping kept: URL, olderThan age: TimeInterval = 12 * 3600) {
        for still in posters(in: directory, prefix: stillPrefix) where still.lastPathComponent != kept.lastPathComponent {
            let modified = (try? FileManager.default.attributesOfItem(atPath: still.path))?[.modificationDate] as? Date
            if let modified, Date().timeIntervalSince(modified) > age { try? FileManager.default.removeItem(at: still) }
        }
    }

    /// Big enough to cover `bounds` and no bigger, and never scaled up.
    static func decodedStill(at url: URL, covering bounds: CGSize, frame: Int = 0) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            frame >= 0, frame < CGImageSourceGetCount(source),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, frame, nil) as? [CFString: Any],
            let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue, width > 0,
            let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, height > 0
        else { return nil }
        let scale = min(1, max(bounds.width / width, bounds.height / height))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: (max(width, height) * scale).rounded(.up),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, frame, options as CFDictionary)
    }

    /// The video's own actual first frame (time zero), not `project.preview`: that is a thumbnail
    /// picked at import time, often from partway through the clip, which made the lock screen look
    /// like it was "resuming mid-playback" until the first decoded video frame arrived (reported
    /// live, 2026-10-29). Saved in the wallpaper's folder and used again, so repeated publishes of
    /// the same wallpaper still compare equal in `publish(imageURL:videoURL:)`'s own
    /// already-selected check. Returns nil (caller falls back to `project.preview`) on any failure.
    static func poster(for videoURL: URL, in directory: URL) -> URL? {
        let bounds = largestPanelPixels()
        // Reuse a previously-generated poster rather than re-decoding frame zero on every single
        // publish (every unlock/screensaver-stop that re-asserts the same unchanged wallpaper).
        if let saved = savedPoster(in: directory, for: videoURL, covering: bounds) { return saved }
        guard let image = frame(of: videoURL, at: .zero, fitting: bounds) else { return nil }
        return save(image, in: directory, covering: bounds, prefix: posterPrefix)
    }

    /// Where in a video to look for a picture, as fractions of its length: the quarters first, then
    /// between them.
    private static let stillSearchPoints = [0.25, 0.5, 0.75, 0.125, 0.375, 0.625, 0.875]

    /// A picture for the battery still when the first frame has none: some videos open on solid
    /// black or white, which would then stay on the lock screen. Nil when the poster will do, or
    /// when nothing better is found.
    static func batteryStill(for videoURL: URL, in directory: URL, poster: URL) -> URL? {
        guard isBlank(poster) else { return nil }
        let bounds = largestPanelPixels()
        if let saved = savedPoster(in: directory, for: videoURL, covering: bounds, prefix: batteryStillPrefix) {
            return saved
        }
        let duration = CMTimeGetSeconds(AVURLAsset(url: videoURL).duration)
        guard duration.isFinite, duration > 0 else { return nil }
        for fraction in stillSearchPoints {
            let time = CMTime(seconds: duration * fraction, preferredTimescale: 600)
            if let image = frame(of: videoURL, at: time, fitting: bounds), !isBlank(image) {
                return save(image, in: directory, covering: bounds, prefix: batteryStillPrefix)
            }
        }
        return nil
    }

    static func isBlank(_ url: URL) -> Bool {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 64,
        ] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options)
        else { return false }
        return isBlank(image)
    }

    /// Nearly one flat shade: brightness varies by under 4 of 255, which leaves room for the noise
    /// of compression but not for anything to look at.
    static func isBlank(_ image: CGImage) -> Bool {
        let width = 64, height = 36
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return false }
        let mean = pixels.reduce(0.0) { $0 + Double($1) } / Double(pixels.count)
        let variance = pixels.reduce(0.0) { $0 + pow(Double($1) - mean, 2) } / Double(pixels.count)
        return variance.squareRoot() < 4
    }

    /// The exact frame at `time`, no bigger than `bounds`: a still fills the screen, so anything
    /// smaller than that shows as soft. A video smaller than this isn't scaled up.
    ///
    /// A video whose picture starts after zero has no frame exactly there, and asking for one fails
    /// ("Cannot Open"), so the next frame the video does have is taken, however much later.
    static func frame(of videoURL: URL, at time: CMTime, fitting bounds: CGSize) -> CGImage? {
        let asset = AVURLAsset(url: videoURL)
        for tolerance in [CMTime.zero, CMTime.positiveInfinity] {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = tolerance
            generator.maximumSize = bounds

            let semaphore = DispatchSemaphore(value: 0)
            var result: CGImage?
            generator.generateCGImageAsynchronously(for: time) { image, _, _ in
                result = image
                semaphore.signal()
            }
            // Bounded, not indefinite: an unreadable or corrupt video would otherwise hang this
            // queue's thread forever. 3s is generous for a single frame, and saved stills are reused.
            guard semaphore.wait(timeout: .now() + 3) == .success else {
                WWLog.aerial.error("LockScreenExtensionBridge: timed out reading a frame for a still")
                return nil
            }
            if let result { return result }
        }
        return nil
    }

    private static func save(_ image: CGImage, in directory: URL, covering bounds: CGSize, prefix: String) -> URL? {
        guard let data = NSImage(cgImage: image, size: .zero).jpegData else { return nil }
        let url = directory.appending(path: posterName(covering: bounds, prefix: prefix))
        do {
            try data.write(to: url, options: .atomic)
            removePosters(in: directory, except: url, prefix: prefix)
            return url
        } catch {
            WWLog.aerial.error("LockScreenExtensionBridge: failed to write a lock screen still: \(error)")
            return nil
        }
    }

    static let posterPrefix = "lock-screen-poster"
    static let batteryStillPrefix = "lock-screen-battery"
    static let stillPrefix = "lock-screen-still"

    /// The widest and tallest panel sizes among the connected screens, asleep ones included. The
    /// panel's own pixels, not those of a scaled "More Space" mode, which renders bigger than the
    /// screen can show. CoreGraphics rather than `NSScreen`: publishing runs off the main thread.
    static func largestPanelPixels() -> CGSize {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &displays, &count)
        let panels = displays.prefix(Int(count)).compactMap { display -> CGDisplayMode? in
            let modes = CGDisplayCopyAllDisplayModes(display, nil) as? [CGDisplayMode] ?? []
            return modes.first { $0.ioFlags & UInt32(kDisplayModeNativeFlag) != 0 }
                ?? CGDisplayCopyDisplayMode(display)
        }
        guard let width = panels.map(\.pixelWidth).max(), let height = panels.map(\.pixelHeight).max()
        else { return CGSize(width: 1920, height: 1080) }
        return CGSize(width: width, height: height)
    }

    /// The name says what screen size the poster was made for, which its own size can't: a poster
    /// of a small video is smaller than the screen and still as good as it gets.
    static func posterName(covering bounds: CGSize, prefix: String = posterPrefix) -> String {
        "\(prefix)-\(Int(bounds.width))x\(Int(bounds.height)).jpg"
    }

    /// A poster already made for a screen at least this big, from the video as it is now. One made
    /// for a bigger screen stays in use, so plugging a monitor in and out doesn't remake it.
    static func savedPoster(
        in directory: URL, for video: URL, covering bounds: CGSize, prefix: String = posterPrefix
    ) -> URL? {
        posters(in: directory, prefix: prefix).first { poster in
            let size = poster.deletingPathExtension().lastPathComponent
                .dropFirst(prefix.count + 1).split(separator: "x").compactMap { Int($0) }
            return size.count == 2 && size[0] >= Int(bounds.width) && size[1] >= Int(bounds.height)
                && isPoster(poster, currentFor: video)
        }
    }

    /// Also takes away the unsized, 640 pixel posters of earlier versions.
    static func removePosters(in directory: URL, except kept: URL, prefix: String = posterPrefix) {
        for poster in posters(in: directory, prefix: prefix)
        where poster.lastPathComponent != kept.lastPathComponent {
            try? FileManager.default.removeItem(at: poster)
        }
    }

    private static func posters(in directory: URL, prefix: String) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".jpg") }
            .map { directory.appending(path: $0) }
    }

    /// Whether a saved poster can be used again: it has content, and the video hasn't been
    /// rewritten since (a crop keeps the name).
    static func isPoster(_ poster: URL, currentFor video: URL) -> Bool {
        let fm = FileManager.default
        guard let attributes = try? fm.attributesOfItem(atPath: poster.path),
            let size = attributes[.size] as? Int, size > 0,
            let posterDate = attributes[.modificationDate] as? Date,
            let videoDate = (try? fm.attributesOfItem(atPath: video.path))?[.modificationDate] as? Date
        else { return false }
        return posterDate >= videoDate
    }

    /// Re-publishes whatever `publish(wallpaper:)` last set, without needing the caller to carry a
    /// `WEWallpaper` reference. A no-op if nothing has been published yet this session (the current
    /// wallpaper isn't a video). Self-debounces via `publish(imageURL:videoURL:)`'s own
    /// already-selected check, so this only restarts WallpaperAgent when something else has taken
    /// the selection away or the files have changed.
    func republishCurrent() {
        if let lastWallpaper {
            publish(wallpaper: lastWallpaper)
        } else if let lastStill {
            publishStill(wallpaper: lastStill)
        }
    }

    /// Copies `imageURL` (M0, or M1's poster frame) and, when present, `videoURL` (M1) into the
    /// shared exchange directory, publishes a new `LockScreenExchangeConfig`, posts the Darwin
    /// "changed" notification (so an already-running extension re-reads it immediately rather
    /// than waiting for the next `acquire`), then selects this extension in `Store/Index.plist`
    /// and restarts WallpaperAgent.
    /// `lockScreenOnly` selects it for "Idle" and the screen saver only (`publishStill`).
    func publish(imageURL: URL, videoURL: URL? = nil, batteryImageURL: URL? = nil, lockScreenOnly: Bool = false) {
        let content = PublishedContent([imageURL] + [videoURL, batteryImageURL].compactMap { $0 })
        if content == lastPublished, lockScreenOnly ? isLockScreenOnlySelected() : isCurrentlySelected() {
            WWLog.aerial.notice("LockScreenExtensionBridge: already selected with unchanged content, skipping restart")
            return
        }
        // Set again only once this one has gone through, so a failure is retried.
        lastPublished = nil

        let exchangeDir = LockScreenExchangeConfig.exchangeDirectory
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: exchangeDir, withIntermediateDirectories: true)
            try Self.atomicCopy(from: imageURL, to: exchangeDir.appendingPathComponent(imageFileName))
            if let videoURL {
                try Self.atomicCopy(from: videoURL, to: exchangeDir.appendingPathComponent(videoFileName))
            }
            if let batteryImageURL {
                try Self.atomicCopy(
                    from: batteryImageURL, to: exchangeDir.appendingPathComponent(batteryImageFileName))
            }
        } catch {
            WWLog.aerial.error("LockScreenExtensionBridge: failed to copy lock-screen asset: \(error)")
            return
        }

        let config = LockScreenExchangeConfig(
            imageFileName: imageFileName, videoFileName: videoURL != nil ? videoFileName : nil,
            stillOnBattery: stillOnBattery,
            batteryImageFileName: batteryImageURL != nil ? batteryImageFileName : nil
        )
        guard hand(over: config) else { return }

        // The notification above is enough for a new picture: no WallpaperAgent restart.
        if lockScreenOnly, isLockScreenOnlySelected() {
            lastPublished = content
            WWLog.aerial.notice("LockScreenExtensionBridge: new still handed over, selection unchanged")
            return
        }

        guard updateWallpaperStore(lockScreenOnly: lockScreenOnly, picture: imageURL) else {
            WWLog.aerial.error("LockScreenExtensionBridge: failed to update wallpaper store")
            return
        }
        configureScreensaverForWallwright()
        lastPublished = content
        WWLog.aerial.notice("LockScreenExtensionBridge: published revision=\(config.revision), selecting extension")
        restartWallpaperAgent()
    }

    /// Writes configuration.json and tells a running extension to read it.
    private func hand(over config: LockScreenExchangeConfig) -> Bool {
        let configURL = LockScreenExchangeConfig.exchangeDirectory
            .appendingPathComponent(LockScreenExchangeConfig.fileName)
        do {
            try JSONEncoder().encode(config).write(to: configURL, options: .atomic)
        } catch {
            WWLog.aerial.error("LockScreenExtensionBridge: failed to write configuration.json: \(error)")
            return false
        }
        lastConfig = config
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(LockScreenExchangeConfig.changedNotification as CFString), nil, nil, true
        )
        return true
    }

    static func keepsStillOnBattery(_ policy: GSPlayback) -> Bool {
        policy == .pause || policy == .stop
    }

    /// Passes a change of "Laptop on battery" on to the extension. Only the configuration is
    /// written, so nothing restarts. Call on the `DesktopUpdates` queue.
    func setStillOnBattery(_ still: Bool) {
        guard still != stillOnBattery else { return }
        stillOnBattery = still
        guard var config = lastConfig else { return }
        config.stillOnBattery = still
        config.revision = UUID().uuidString
        _ = hand(over: config)
    }

    /// Copies `source` to `destination` atomically, tolerating a destination that already exists
    /// (replaces it in one step) instead of a separate exists-check/remove/copy sequence. Confirmed
    /// live (2026-10-29): that older sequence raced when more than one `publish()` call landed close
    /// together (e.g. overlapping app launches during an install/relaunch cycle) — one call's
    /// `removeItem` and another's `copyItem` could interleave, leaving the second `copyItem` failing
    /// with "item with the same name already exists" even though the file had just been removed.
    /// Copying to a temp file first and using `replaceItemAt` closes that window.
    private static func atomicCopy(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        let tempURL = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString)-\(destination.lastPathComponent)")
        try fm.copyItem(at: source, to: tempURL)
        defer { try? fm.removeItem(at: tempURL) }
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: destination)
        }
    }

    /// Points the classic `com.apple.screensaver` module at our own `.appex`. Confirmed live
    /// (2026-10-29), via the extension's own diagnostic log, that the lock phase and the screen
    /// saver phase are two separate request paths: `acquire` was never called during a screen saver
    /// activation, only during real lock events, so leaving the setting alone and hoping
    /// "Automatic" picks up our content doesn't work. Pointing the module at the `.appex` does: the
    /// classic screen saver loader has special bridging for `com.apple.wallpaper` extensions.
    /// `remove()` puts the user's own module back.
    private var extensionPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Extensions/WallwrightLockScreenExtension.appex").path
    }

    private func configureScreensaverForWallwright() {
        let currentPath = ScreensaverMemory.currentModule()?["path"] as? String
        // Before the check below: with our module already set and nothing saved, quitting would
        // otherwise leave it set.
        ScreensaverMemory.remember()
        guard currentPath != extensionPath else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        task.arguments = [
            "-currentHost", "write", "com.apple.screensaver",
            "moduleDict", "-dict",
            "moduleName", "WallwrightLockScreenExtension",
            "path", extensionPath,
            "type", "0",
        ]
        try? task.run()
        task.waitUntilExit()
    }

    /// Selects this extension, by its bundle ID as `Provider`, in every wallpaper slot.
    ///
    /// `Configuration` IS required, even though this extension doesn't read its selection out of
    /// it (it reads `configuration.json` from the shared exchange directory instead) — confirmed
    /// live (2026-10-28): omitting the key entirely makes WallpaperAgent's own plist decoder throw
    /// `DecodingError.keyNotFound` on the WHOLE Index.plist, which makes it silently fall back to
    /// whatever was selected before rather than erroring loudly.
    ///
    /// The bytes themselves also matter, which an empty dict got wrong — confirmed live
    /// (2026-10-29) via direct Store/Index.plist patching + log inspection across several real
    /// auto-idle-triggered lock cycles: `WallpaperAgent`'s `assetManager` decides "is screen saver
    /// supported for this choice" by matching this exact `(Provider, Configuration)` pair against
    /// `LockScreenSettingsProvider`'s cached screenSaver view model, whose
    /// `WallpaperChoiceIdentity.descriptor.configuration` is literally `Data("current".utf8)`. An
    /// empty dict never matches that, so the match silently failed on every single lock — not just
    /// the ones that happened to also hit a stale cache — and `WallpaperAgent` fell back to Apple's
    /// own `com.apple.wallpaper.choice.aerials` as the actual screen-saver content every time,
    /// which is what was showing up as "it reverts to the default wallpaper." Matching these bytes
    /// exactly (`Self.choiceConfigurationBytes` below) is what fixed it; confirmed clean across a
    /// genuinely untouched auto-idle lock (no `assetManager`/fallback log lines at all, vs. the
    /// previous "Screen saver is not supported... falling back to system default" on every one).
    /// Cheap existing-state check `publish(imageURL:videoURL:)` uses to decide whether a restart
    /// is actually necessary, and `AppDelegate.saveCurrentWallpaper` to tell whose wallpaper is
    /// set. Reads `SystemDefault` only (every slot this bridge writes is set to the same value in
    /// one call, so checking one is representative of all of them).
    func isCurrentlySelected() -> Bool {
        let storeURL = URL(fileURLWithPath: storePath)
        guard let data = try? Data(contentsOf: storeURL),
            let store = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                as? [String: Any],
            let systemDefault = store["SystemDefault"] as? [String: Any],
            let linked = systemDefault["Linked"] as? [String: Any],
            let content = linked["Content"] as? [String: Any],
            let choices = content["Choices"] as? [[String: Any]],
            let first = choices.first
        else { return false }
        return (first["Provider"] as? String) == providerID
    }

    /// Whether it is the "Idle" wallpaper (only `AllSpacesAndDisplays` keeps it: macOS drops it from
    /// the display and default slots), the screen saver, and no desktop is left empty.
    func isLockScreenOnlySelected() -> Bool {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: storePath)),
            let store = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                as? [String: Any],
            !Self.hasEmptyLinkedSlot(in: store),
            let all = store["AllSpacesAndDisplays"] as? [String: Any],
            let idle = all["Idle"] as? [String: Any],
            let content = idle["Content"] as? [String: Any],
            let choices = content["Choices"] as? [[String: Any]],
            let first = choices.first
        else { return false }
        return (first["Provider"] as? String) == providerID
            && (ScreensaverMemory.currentModule()?["path"] as? String) == extensionPath
    }

    private func updateWallpaperStore(lockScreenOnly: Bool = false, picture: URL? = nil) -> Bool {
        let storeURL = URL(fileURLWithPath: storePath)
        let storeDir = (storePath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: storeDir, withIntermediateDirectories: true)

        var store: [String: Any]
        if let data = try? Data(contentsOf: storeURL),
            let parsed = try? PropertyListSerialization.propertyList(
                from: data, options: .mutableContainersAndLeaves, format: nil
            ) as? [String: Any]
        {
            store = parsed
        } else {
            store = [:]
        }

        let choice: [String: Any] = [
            "Provider": providerID, "Files": [] as [Any], "Configuration": choiceConfiguration,
        ]
        if lockScreenOnly {
            // The shape macOS keeps: `Type` "idle" and only an `Idle` slot (a video's `Linked` goes).
            let idle: [String: Any] = [
                "Content": ["Choices": [choice], "Shuffle": "$null", "EncodedOptionValues": "$null"],
                "LastSet": Date(), "LastUse": Date(),
            ]
            store["AllSpacesAndDisplays"] = ["Type": "idle", "Idle": idle]
            if let picture { _ = Self.fillEmptyLinkedSlots(in: &store, picture: picture) }
            return writeStore(store, to: storeURL)
        }
        let content: [String: Any] = ["Choices": [choice]]
        let linked: [String: Any] = ["Content": content, "LastSet": Date(), "LastUse": Date()]
        let entry: [String: Any] = ["Type": "linked", "Linked": linked]

        store["SystemDefault"] = entry
        store["AllSpacesAndDisplays"] = entry
        if var displays = store["Displays"] as? [String: Any] {
            for key in displays.keys { displays[key] = entry }
            store["Displays"] = displays
        }
        // Only ever replace `Default` and each individual `Displays.<id>` entry within a space —
        // never the `Displays` dict itself (confirmed live, 2026-10-28: overwriting it wholesale
        // produced `DecodingError.typeMismatch` on WallpaperAgent's next read, since `Displays` is
        // itself a dict of per-display entries, not a slot that can directly hold a `Linked`
        // entry).
        if var spaces = store["Spaces"] as? [String: Any] {
            for spaceKey in spaces.keys {
                if var space = spaces[spaceKey] as? [String: Any] {
                    if space["Default"] != nil { space["Default"] = entry }
                    if var spaceDisplays = space["Displays"] as? [String: Any] {
                        for dKey in spaceDisplays.keys { spaceDisplays[dKey] = entry }
                        space["Displays"] = spaceDisplays
                    }
                    spaces[spaceKey] = space
                }
            }
            store["Spaces"] = spaces
        }

        return writeStore(store, to: storeURL)
    }

    /// The entries that choose a desktop: the default, each display, and both for each space.
    private static func desktopEntryPaths(in store: [String: Any]) -> [[String]] {
        var paths: [[String]] = [["SystemDefault"]]
        for display in (store["Displays"] as? [String: Any] ?? [:]).keys { paths.append(["Displays", display]) }
        for (space, value) in store["Spaces"] as? [String: Any] ?? [:] {
            paths.append(["Spaces", space, "Default"])
            for display in ((value as? [String: Any])?["Displays"] as? [String: Any] ?? [:]).keys {
                paths.append(["Spaces", space, "Displays", display])
            }
        }
        return paths
    }

    private static func entry(at path: [String], in store: [String: Any]) -> [String: Any]? {
        var node: Any = store
        for key in path { guard let next = (node as? [String: Any])?[key] else { return nil }; node = next }
        return node as? [String: Any]
    }

    private static func isEmptyLinked(_ entry: [String: Any]) -> Bool {
        guard entry["Type"] as? String == "linked", let linked = entry["Linked"] as? [String: Any] else { return false }
        return ((linked["Content"] as? [String: Any])?["Choices"] as? [Any] ?? []).isEmpty
    }

    private static func replacing(_ path: ArraySlice<String>, in dict: [String: Any], with value: [String: Any])
        -> [String: Any]
    {
        guard let key = path.first else { return dict }
        var copy = dict
        copy[key] = path.count == 1 ? value : replacing(path.dropFirst(), in: dict[key] as? [String: Any] ?? [:], with: value)
        return copy
    }

    /// A `linked` desktop with nothing chosen, which is what taking our video down leaves, shows
    /// macOS's own default wallpaper on a lock (2026-12-14: the space in use after a reboot was one).
    static func hasEmptyLinkedSlot(in store: [String: Any]) -> Bool {
        desktopEntryPaths(in: store).contains { entry(at: $0, in: store).map(isEmptyLinked) ?? false }
    }

    /// Gives each of those the picture, as a desktop of its own the way macOS keeps one.
    @discardableResult
    static func fillEmptyLinkedSlots(in store: inout [String: Any], picture: URL) -> Bool {
        guard let configuration = try? PropertyListSerialization.data(
            fromPropertyList: ["type": "imageFile", "url": ["relative": picture.absoluteString]] as [String: Any],
            format: .binary, options: 0)
        else { return false }
        func slot(_ choices: [[String: Any]]) -> [String: Any] {
            [
                "Content": ["Choices": choices, "Shuffle": "$null", "EncodedOptionValues": "$null"],
                "LastSet": Date(), "LastUse": Date(),
            ]
        }
        let choice: [String: Any] = [
            "Provider": "com.apple.wallpaper.choice.image", "Files": [] as [Any], "Configuration": configuration,
        ]
        var changed = false
        for path in desktopEntryPaths(in: store) {
            guard let existing = entry(at: path, in: store), isEmptyLinked(existing) else { continue }
            let filled: [String: Any] = ["Type": "individual", "Desktop": slot([choice]), "Idle": slot([])]
            store = replacing(path[...], in: store, with: filled)
            changed = true
        }
        return changed
    }

    private func writeStore(_ store: [String: Any], to storeURL: URL) -> Bool {
        guard let newData = try? PropertyListSerialization.data(fromPropertyList: store, format: .binary, options: 0)
        else { return false }
        do {
            let tmpURL = URL(fileURLWithPath: storePath + ".tmp")
            try newData.write(to: tmpURL)
            _ = try FileManager.default.replaceItemAt(storeURL, withItemAt: tmpURL)
            return true
        } catch {
            WWLog.aerial.error("LockScreenExtensionBridge: failed to write wallpaper store: \(error)")
            return false
        }
    }

    /// Puts the user's screen saver back, and clears this extension's selection from the Store
    /// slots `updateWallpaperStore()` writes, then restarts WallpaperAgent. Leaving a selection in
    /// place with no process left running to maintain it produces stale, frozen or blank wallpaper
    /// state. No restart when this extension isn't selected, so switching between two image
    /// wallpapers doesn't restart WallpaperAgent for nothing.
    /// `keepingLockScreenStill` (going to a picture) leaves "Idle" and the screen saver ours.
    func remove(keepingLockScreenStill: Bool = false) {
        lastWallpaper = nil
        if !keepingLockScreenStill {
            lastStill = nil
            lastPublished = nil
            lastConfig = nil
            // Even when our wallpaper isn't selected: the screen saver can be set without it.
            ScreensaverMemory.restore()
        }
        let storeURL = URL(fileURLWithPath: storePath)
        guard let data = try? Data(contentsOf: storeURL),
            var store = try? PropertyListSerialization.propertyList(
                from: data, options: .mutableContainersAndLeaves, format: nil
            ) as? [String: Any]
        else { return }

        guard Self.clearOwnSlots(in: &store, providerID: providerID, keeping: keepingLockScreenStill ? ["Idle"] : [])
        else { return }

        guard let newData = try? PropertyListSerialization.data(fromPropertyList: store, format: .binary, options: 0)
        else { return }
        do {
            let tmpURL = URL(fileURLWithPath: storePath + ".tmp")
            try newData.write(to: tmpURL)
            _ = try FileManager.default.replaceItemAt(storeURL, withItemAt: tmpURL)
            WWLog.aerial.notice("LockScreenExtensionBridge: cleared own selection")
            restartWallpaperAgent()
        } catch {
            WWLog.aerial.error("LockScreenExtensionBridge: failed to clear wallpaper store: \(error)")
        }
    }

    /// Empties the choices of every slot selecting this extension's `Provider` id.
    @discardableResult
    static func clearOwnSlots(in dict: inout [String: Any], providerID: String, keeping: Set<String> = [])
        -> Bool
    {
        var changed = false
        for key in Array(dict.keys) where !keeping.contains(key) {
            guard var nested = dict[key] as? [String: Any] else { continue }
            if isOwnSlot(nested, providerID: providerID) {
                var content = nested["Content"] as? [String: Any] ?? [:]
                content["Choices"] = [] as [Any]
                nested["Content"] = content
                dict[key] = nested
                changed = true
                continue
            }
            if clearOwnSlots(in: &nested, providerID: providerID, keeping: keeping) {
                dict[key] = nested
                changed = true
            }
        }
        return changed
    }

    private static func isOwnSlot(_ slot: [String: Any], providerID: String) -> Bool {
        guard let content = slot["Content"] as? [String: Any],
            let choices = content["Choices"] as? [[String: Any]],
            let first = choices.first
        else { return false }
        return (first["Provider"] as? String) == providerID
    }

    /// `killall` needs no permission, and launchd starts the agent again with fresh state.
    func restartWallpaperAgent() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        task.arguments = ["WallpaperAgent"]
        try? task.run()
        task.waitUntilExit()
    }
}
