//
//  SteamWorkshopLeftovers.swift
//  Wallwright
//
//  Removes Steam Workshop downloads that never made it into the library. A download is removed
//  when its import succeeds or is skipped. One whose import failed is kept, so that trying again
//  doesn't fetch it again, and stayed on disk for good. Found 2026-12-07: a 337MB video left
//  since October.
//
//  Downloads still waiting for review are remembered (the review list itself lives in memory),
//  kept at launch, and offered for review again, so quitting first doesn't mean downloading again.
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

    /// Where the names of item folders waiting for review are kept between launches.
    static let awaitingReviewKey = "steamWorkshopAwaitingReview"

    private static func isItemName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.allSatisfy { (48...57).contains($0) }
    }

    /// The item folders in `directory` that these imports would come from, in review order.
    static func itemNames(of pending: [PendingPackageImport], in directory: URL = directory) -> [String] {
        let parent = directory.standardizedFileURL.path
        return pending.compactMap { item in
            let folder = item.sourceDirectory.standardizedFileURL
            guard item.sourceProvider == "steamworkshop",
                folder.deletingLastPathComponent().path == parent,
                isItemName(folder.lastPathComponent)
            else { return nil }
            return folder.lastPathComponent
        }
    }

    /// Saves which Steam downloads the review list is holding. Called on every change to it, so
    /// an import or skip forgets its item.
    static func rememberAwaitingReview(
        _ pending: [PendingPackageImport], in directory: URL = directory, defaults: UserDefaults = .standard
    ) {
        let names = itemNames(of: pending, in: directory)
        if names.isEmpty {
            defaults.removeObject(forKey: awaitingReviewKey)
        } else {
            defaults.set(names, forKey: awaitingReviewKey)
        }
    }

    /// The remembered item folders that are still there, in review order.
    static func awaitingReview(in directory: URL = directory, defaults: UserDefaults = .standard) -> [URL] {
        let names = (defaults.stringArray(forKey: awaitingReviewKey) ?? []).filter(isItemName)
        var seen = Set<String>()
        return names.compactMap { name in
            guard seen.insert(name).inserted else { return nil }
            let folder = directory.appending(path: name, directoryHint: .isDirectory)
            guard let type = try? FileManager.default.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType,
                type == .typeDirectory
            else { return nil }
            return folder
        }
    }

    /// Run at launch, before any download can start: removes what nothing is waiting for, and
    /// returns the downloads to offer for review again.
    static func tidy(in directory: URL = directory, defaults: UserDefaults = .standard) -> [URL] {
        let waiting = awaitingReview(in: directory, defaults: defaults)
        remove(from: directory, keeping: Set(waiting.map(\.lastPathComponent)))
        return waiting
    }

    /// Removes every item folder in `directory`, named by its Workshop ID, except those in
    /// `keeping`. Anything not named like an item is left alone, and so is everything if
    /// `directory` is itself a link. A link named like an item is removed, not what it points to.
    /// Returns the names removed.
    @discardableResult
    static func remove(from directory: URL = directory, keeping: Set<String> = []) -> [String] {
        let fm = FileManager.default
        guard let type = try? fm.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType,
            type == .typeDirectory,
            let names = try? fm.contentsOfDirectory(atPath: directory.path)
        else { return [] }
        let removed = names.filter { name in
            guard isItemName(name), !keeping.contains(name) else { return false }
            return (try? fm.removeItem(at: directory.appending(path: name))) != nil
        }
        if !removed.isEmpty {
            WWLog.importing.notice("Removed \(removed.count) Steam Workshop downloads left from before")
        }
        return removed.sorted()
    }
}
