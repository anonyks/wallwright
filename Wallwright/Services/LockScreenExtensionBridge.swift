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

    /// The wallpaper last handed to `publish(wallpaper:)`, so `republishCurrent()` can re-assert
    /// our selection without the caller needing to carry a `WEWallpaper` around.
    private var lastWallpaper: WEWallpaper?

    /// What the last publish that went through handed over. `publish(imageURL:videoURL:)` skips its
    /// copy, store write and restart when nothing would change. Added after confirmed-live evidence
    /// (2026-10-28, via the extension's own file log) that the visible "static" symptom was
    /// WallpaperAgent being killed and relaunched every few seconds, which never let playback run
    /// long enough to look alive.
    private var lastPublished: PublishedContent?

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

    /// Publishes a video wallpaper, with the video's own first frame as the poster (see
    /// `firstFramePosterURL`), falling back to the wallpaper's existing preview thumbnail if that
    /// decode fails for any reason.
    func publish(wallpaper: WEWallpaper) {
        lastWallpaper = wallpaper
        let videoURL = wallpaper.wallpaperDirectory.appending(path: wallpaper.project.file)
        let posterURL =
            firstFramePosterURL(for: videoURL, in: wallpaper.wallpaperDirectory)
            ?? wallpaper.wallpaperDirectory.appending(path: wallpaper.project.preview)
        publish(imageURL: posterURL, videoURL: videoURL)
    }

    /// Generates a poster from the video's own actual first frame (time zero), not
    /// `project.preview` — that field is a representative thumbnail picked at import time, often
    /// from partway through the clip, which made the lock screen look like it was "resuming
    /// mid-playback" for the brief instant between the poster showing and the first real decoded
    /// video frame arriving (reported live, 2026-10-29). Saved in the wallpaper's folder and used
    /// again, so repeated publishes of the same wallpaper still compare equal in
    /// `publish(imageURL:videoURL:)`'s own already-selected check. Same `AVAssetImageGenerator`
    /// configuration as `VideoImporter.regenerateThumbnail(for:atSeconds:)`'s own exact-frame
    /// capture. Returns nil (caller falls back to `project.preview`) on any failure: a
    /// slightly-wrong poster frame is a cosmetic issue, not worth failing the whole publish over.
    private func firstFramePosterURL(for videoURL: URL, in directory: URL) -> URL? {
        let bounds = Self.largestPanelPixels()
        // Reuse a previously-generated poster rather than re-decoding frame zero on every single
        // publish (every unlock/screensaver-stop that re-asserts the same unchanged wallpaper).
        if let saved = Self.savedPoster(in: directory, for: videoURL, covering: bounds) { return saved }

        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: videoURL))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        // The poster fills the screen until the video starts, so anything smaller shows as a soft
        // picture that snaps sharp. A video smaller than this isn't scaled up.
        generator.maximumSize = bounds

        let semaphore = DispatchSemaphore(value: 0)
        var resultImage: CGImage?
        generator.generateCGImageAsynchronously(for: .zero) { cgImage, _, _ in
            resultImage = cgImage
            semaphore.signal()
        }
        // Bounded, not indefinite — an unreadable/corrupt video would otherwise hang this queue's
        // thread forever. 3s is generous for a single-frame decode; this only runs once per
        // wallpaper directory thanks to the cache check above, not on every publish.
        guard semaphore.wait(timeout: .now() + 3) == .success else {
            WWLog.aerial.error("LockScreenExtensionBridge: timed out generating first-frame poster")
            return nil
        }

        guard let cgImage = resultImage, let data = NSImage(cgImage: cgImage, size: .zero).jpegData else {
            return nil
        }
        let posterURL = directory.appending(path: Self.posterName(covering: bounds))
        do {
            try data.write(to: posterURL, options: .atomic)
            Self.removePosters(in: directory, except: posterURL)
            return posterURL
        } catch {
            WWLog.aerial.error("LockScreenExtensionBridge: failed to write first-frame poster: \(error)")
            return nil
        }
    }

    private static let posterPrefix = "lock-screen-poster"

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
    static func posterName(covering bounds: CGSize) -> String {
        "\(posterPrefix)-\(Int(bounds.width))x\(Int(bounds.height)).jpg"
    }

    /// A poster already made for a screen at least this big, from the video as it is now. One made
    /// for a bigger screen stays in use, so plugging a monitor in and out doesn't remake it.
    static func savedPoster(in directory: URL, for video: URL, covering bounds: CGSize) -> URL? {
        posters(in: directory).first { poster in
            let size = poster.deletingPathExtension().lastPathComponent
                .dropFirst(posterPrefix.count + 1).split(separator: "x").compactMap { Int($0) }
            return size.count == 2 && size[0] >= Int(bounds.width) && size[1] >= Int(bounds.height)
                && isPoster(poster, currentFor: video)
        }
    }

    /// Also takes away the unsized, 640 pixel posters of earlier versions.
    static func removePosters(in directory: URL, except kept: URL) {
        for poster in posters(in: directory) where poster.lastPathComponent != kept.lastPathComponent {
            try? FileManager.default.removeItem(at: poster)
        }
    }

    private static func posters(in directory: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix(posterPrefix) && $0.hasSuffix(".jpg") }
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
        guard let lastWallpaper else { return }
        publish(wallpaper: lastWallpaper)
    }

    /// Copies `imageURL` (M0, or M1's poster frame) and, when present, `videoURL` (M1) into the
    /// shared exchange directory, publishes a new `LockScreenExchangeConfig`, posts the Darwin
    /// "changed" notification (so an already-running extension re-reads it immediately rather
    /// than waiting for the next `acquire`), then selects this extension in `Store/Index.plist`
    /// and restarts WallpaperAgent.
    func publish(imageURL: URL, videoURL: URL? = nil) {
        let content = PublishedContent([imageURL] + (videoURL.map { [$0] } ?? []))
        if content == lastPublished, isCurrentlySelected() {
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
        } catch {
            WWLog.aerial.error("LockScreenExtensionBridge: failed to copy lock-screen asset: \(error)")
            return
        }

        let config = LockScreenExchangeConfig(
            imageFileName: imageFileName, videoFileName: videoURL != nil ? videoFileName : nil
        )
        guard let data = try? JSONEncoder().encode(config) else {
            WWLog.aerial.error("LockScreenExtensionBridge: failed to encode configuration.json")
            return
        }
        let configURL = exchangeDir.appendingPathComponent(LockScreenExchangeConfig.fileName)
        do {
            try data.write(to: configURL, options: .atomic)
        } catch {
            WWLog.aerial.error("LockScreenExtensionBridge: failed to write configuration.json: \(error)")
            return
        }

        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(LockScreenExchangeConfig.changedNotification as CFString), nil, nil, true
        )

        guard updateWallpaperStore() else {
            WWLog.aerial.error("LockScreenExtensionBridge: failed to update wallpaper store")
            return
        }
        configureScreensaverForWallwright()
        lastPublished = content
        WWLog.aerial.notice("LockScreenExtensionBridge: published revision=\(config.revision), selecting extension")
        restartWallpaperAgent()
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
    private func configureScreensaverForWallwright() {
        let extensionPath = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Extensions/WallwrightLockScreenExtension.appex").path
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

    private func updateWallpaperStore() -> Bool {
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
    func remove() {
        lastWallpaper = nil
        lastPublished = nil
        // Even when our wallpaper isn't selected: the screen saver can be set without it.
        ScreensaverMemory.restore()
        let storeURL = URL(fileURLWithPath: storePath)
        guard let data = try? Data(contentsOf: storeURL),
            var store = try? PropertyListSerialization.propertyList(
                from: data, options: .mutableContainersAndLeaves, format: nil
            ) as? [String: Any]
        else { return }

        guard Self.clearOwnSlots(in: &store, providerID: providerID) else { return }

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
    private static func clearOwnSlots(in dict: inout [String: Any], providerID: String) -> Bool {
        var changed = false
        for key in Array(dict.keys) {
            guard var nested = dict[key] as? [String: Any] else { continue }
            if isOwnSlot(nested, providerID: providerID) {
                var content = nested["Content"] as? [String: Any] ?? [:]
                content["Choices"] = [] as [Any]
                nested["Content"] = content
                dict[key] = nested
                changed = true
                continue
            }
            if clearOwnSlots(in: &nested, providerID: providerID) {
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
