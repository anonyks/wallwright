//
//  ScreensaverMemory.swift
//  Wallwright
//
//  The screen saver module the user had before Wallwright pointed it at its own extension: saved
//  before the first override, put back once no video wallpaper needs it.
//
//  Adapted from LivePaper (MIT License, Copyright (c) 2026 Raunak Gupta)
//  https://github.com/Raunik2/LivePaper
//

import Foundation

enum ScreensaverMemory {
    private static let domain = "com.apple.screensaver" as CFString
    private static let moduleKey = "moduleDict" as CFString
    /// Named for the aerials method that first saved it. Kept, so a module saved by an earlier
    /// version is still put back.
    private static let savedKey = "AerialsSavedScreensaverModuleDict"

    /// An empty dictionary means "nothing to put back", nil means "not saved yet". The values keep
    /// their own types: macOS stores `type` as a number, and reading the module as text-only failed
    /// for any such setting, so it was saved as empty and lost.
    private static var saved: [String: Any]? {
        get { UserDefaults.standard.dictionary(forKey: savedKey) }
        set { UserDefaults.standard.set(newValue, forKey: savedKey) }
    }

    static func currentModule() -> [String: Any]? {
        // The ByHost domain, where macOS keeps the active module. `UserDefaults` can't read it.
        CFPreferencesCopyValue(moduleKey, domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
            as? [String: Any]
    }

    static func isWallwright(_ module: [String: Any]) -> Bool {
        (module["path"] as? String)?.hasSuffix("/WallwrightLockScreenExtension.appex") == true
    }

    /// What to save as the user's own module. Never Wallwright's: it was once saved as the
    /// "previous" screensaver, so restoring changed nothing and each launch saved it again
    /// (confirmed 2026-12-04).
    static func moduleToRemember(_ current: [String: Any]?) -> [String: Any] {
        guard let current, !isWallwright(current) else { return [:] }
        return current
    }

    /// What to put back for a saved value, or nil to remove the setting and leave macOS to its
    /// default. That includes a saved Wallwright module from before the rule above.
    static func moduleToRestore(_ saved: [String: Any]) -> [String: Any]? {
        guard saved["path"] is String, !isWallwright(saved) else { return nil }
        return saved
    }

    /// Call before pointing the screensaver anywhere. Only the first call saves: later ones would
    /// find our own override in place.
    static func remember() {
        guard saved == nil else { return }
        saved = moduleToRemember(currentModule())
    }

    /// Puts back what `remember` saved. Without this, switching from a video wallpaper to an image
    /// left the screensaver pointed at the video extension with nothing to play: a manual lock
    /// showed the image, but an idle lock goes through the screensaver first. Does nothing if
    /// nothing was saved.
    static func restore() {
        guard let module = saved else { return }
        saved = nil
        // Not through `/usr/bin/defaults`, which would write the module's number back as text.
        // A nil value removes the setting.
        CFPreferencesSetValue(
            moduleKey, moduleToRestore(module) as CFPropertyList?,
            domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
    }
}
