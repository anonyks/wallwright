//
//  SteamWorkshopLeftovers.swift
//  Wallwright
//
//  Removes Steam Workshop downloads that never made it into the library. A download is removed
//  when its import succeeds or is skipped, but the review list lives only in memory, so one still
//  waiting when the app quits stayed on disk for good. So does one whose import failed, kept so
//  that trying again doesn't fetch it again. Found 2026-12-07: a 337MB video left since October.
//

import Foundation

enum SteamWorkshopLeftovers {
    /// Where steamcmd puts Wallpaper Engine items on a Mac. Wallpaper Engine has no Mac version,
    /// so nothing but steamcmd, run by Wallwright, fills this.
    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Steam/steamapps/workshop/content")
            .appending(path: SteamWorkshopService.wallpaperEngineAppId)
    }

    /// Removes every item folder in `directory`, named by its Workshop ID. Run at launch, when
    /// nothing is downloading and nothing is waiting for review. Anything not named like an item
    /// is left alone, and so is everything if `directory` is itself a link. A link named like an
    /// item is removed, not what it points to. Returns the names removed.
    @discardableResult
    static func remove(from directory: URL = directory) -> [String] {
        let fm = FileManager.default
        guard let type = try? fm.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType,
            type == .typeDirectory,
            let names = try? fm.contentsOfDirectory(atPath: directory.path)
        else { return [] }
        let removed = names.filter { name in
            guard !name.isEmpty, name.utf8.allSatisfy({ (48...57).contains($0) }) else { return false }
            return (try? fm.removeItem(at: directory.appending(path: name))) != nil
        }
        if !removed.isEmpty {
            WWLog.importing.notice("Removed \(removed.count) Steam Workshop downloads left from before")
        }
        return removed.sorted()
    }
}
