//
//  LegacyAerialCleanup.swift
//  Wallwright
//
//  Earlier versions also registered each video wallpaper as one of macOS's own "aerials": a copy
//  of the video and a thumbnail in Apple's folders, an entry in Apple's manifest, and a selection
//  in the wallpaper store. The lock screen extension does that job alone now. This takes away what
//  they left, including after a crash or force quit.
//
//  The store handling is adapted from LivePaper (MIT License, Copyright (c) 2026 Raunak Gupta)
//  https://github.com/Raunik2/LivePaper
//

import Foundation

enum LegacyAerialCleanup {
    /// The manifest category those versions filed their aerial under.
    static let categoryID = "WW000000-0000-4000-8000-000000000001"
    private static let assetIDKey = "AerialsAssetID"
    private static let obsoleteKeys = [assetIDKey, "AerialsLastSourceSize", "AerialsLastOSBuild"]

    struct Locations {
        /// macOS's `com.apple.wallpaper` support folder.
        let root: URL
        var videos: URL { root.appending(path: "aerials/videos") }
        var thumbnails: URL { root.appending(path: "aerials/thumbnails") }
        var manifest: URL { root.appending(path: "aerials/manifest/entries.json") }
        var store: URL { root.appending(path: "Store/Index.plist") }

        static let system = Locations(
            root: URL(fileURLWithPath: NSHomeDirectory())
                .appending(path: "Library/Application Support/com.apple.wallpaper"))
    }

    /// True if the system's default wallpaper is still an aerial an earlier version registered.
    static func isSelected(locations: Locations = .system, defaults: UserDefaults = .standard) -> Bool {
        guard let id = defaults.string(forKey: assetIDKey),
              let store = readStore(locations.store),
              let linked = (store["SystemDefault"] as? [String: Any])?["Linked"] as? [String: Any]
        else { return false }
        return isAerialSlot(linked, assetIDs: [id])
    }

    /// Does nothing once nothing is left, so every launch can call it. Returns whether the
    /// wallpaper store changed, which WallpaperAgent only notices after a restart.
    @discardableResult
    static func run(locations: Locations = .system, defaults: UserDefaults = .standard) -> Bool {
        var manifest = readManifest(locations.manifest)
        var ids = ownAssetIDs(inManifest: manifest ?? [:])
        if let saved = defaults.string(forKey: assetIDKey) { ids.insert(saved) }

        var storeChanged = false
        if !ids.isEmpty, var store = readStore(locations.store), clearAerialSlots(in: &store, assetIDs: ids) {
            storeChanged = writeStore(store, to: locations.store)
        }
        removeAssetFiles(ids: ids, videos: locations.videos, thumbnails: locations.thumbnails)

        if manifest != nil, removeOwnEntries(from: &manifest!) {
            do {
                let data = try JSONSerialization.data(
                    withJSONObject: manifest!, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: locations.manifest, options: .atomic)
            } catch {
                // The saved ID stays, so the next launch tries again.
                WWLog.aerial.error("LegacyAerialCleanup: failed to write entries.json: \(error)")
                return storeChanged
            }
            WWLog.aerial.notice("LegacyAerialCleanup: removed the old aerial registration")
        }
        obsoleteKeys.forEach { defaults.removeObject(forKey: $0) }
        return storeChanged
    }

    // MARK: - Manifest and files

    /// IDs of the manifest's assets in our own category.
    static func ownAssetIDs(inManifest manifest: [String: Any]) -> Set<String> {
        let assets = manifest["assets"] as? [[String: Any]] ?? []
        return Set(assets.compactMap { isOwnAsset($0) ? $0["id"] as? String : nil })
    }

    /// Takes our category and its assets out of the manifest, leaving Apple's. False if it had
    /// neither.
    static func removeOwnEntries(from manifest: inout [String: Any]) -> Bool {
        var changed = false
        if var categories = manifest["categories"] as? [[String: Any]],
           categories.contains(where: { $0["id"] as? String == categoryID }) {
            categories.removeAll { $0["id"] as? String == categoryID }
            manifest["categories"] = categories
            changed = true
        }
        if var assets = manifest["assets"] as? [[String: Any]], assets.contains(where: isOwnAsset) {
            assets.removeAll(where: isOwnAsset)
            manifest["assets"] = assets
            changed = true
        }
        return changed
    }

    private static func isOwnAsset(_ asset: [String: Any]) -> Bool {
        (asset["categories"] as? [String])?.contains(categoryID) == true
    }

    /// Deletes the video and thumbnail of each given asset, and nothing else. Both folders belong
    /// to macOS and hold Apple's own aerials, including videos the user downloaded. Removing every
    /// file that wasn't the current asset, as an earlier version did, deleted all of those on each
    /// wallpaper switch (confirmed 2026-12-03).
    static func removeAssetFiles(ids: Set<String>, videos: URL, thumbnails: URL) {
        for id in ids where UUID(uuidString: id) != nil {
            try? FileManager.default.removeItem(at: videos.appending(path: "\(id).mov"))
            try? FileManager.default.removeItem(at: thumbnails.appending(path: "\(id).png"))
        }
    }

    private static func readManifest(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    // MARK: - Store/Index.plist

    /// Empties the choices of every wallpaper slot pointing at one of `assetIDs`. The slot's other
    /// keys stay, and slots for anything else are left alone.
    @discardableResult
    static func clearAerialSlots(in dict: inout [String: Any], assetIDs: Set<String>) -> Bool {
        var changed = false
        for key in Array(dict.keys) {
            guard var nested = dict[key] as? [String: Any] else { continue }
            if isAerialSlot(nested, assetIDs: assetIDs) {
                var content = nested["Content"] as? [String: Any] ?? [:]
                content["Choices"] = [] as [Any]
                nested["Content"] = content
                dict[key] = nested
                changed = true
            } else if clearAerialSlots(in: &nested, assetIDs: assetIDs) {
                dict[key] = nested
                changed = true
            }
        }
        return changed
    }

    private static func isAerialSlot(_ slot: [String: Any], assetIDs: Set<String>) -> Bool {
        guard let content = slot["Content"] as? [String: Any],
              let first = (content["Choices"] as? [[String: Any]])?.first,
              first["Provider"] as? String == "com.apple.wallpaper.choice.aerials",
              let data = first["Configuration"] as? Data,
              let config = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                  as? [String: String],
              let id = config["assetID"]
        else { return false }
        return assetIDs.contains(id)
    }

    private static func readStore(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            as? [String: Any]
    }

    private static func writeStore(_ store: [String: Any], to url: URL) -> Bool {
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: store, format: .binary, options: 0)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            WWLog.aerial.error("LegacyAerialCleanup: failed to write wallpaper store: \(error)")
            return false
        }
    }
}
