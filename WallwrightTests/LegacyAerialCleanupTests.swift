//
//  LegacyAerialCleanupTests.swift
//  WallwrightTests
//

import XCTest
@testable import Wallwright

/// Taking away what earlier versions registered as an aerial. The folders, manifest and store
/// belong to macOS: only Wallwright's own parts may go.
final class LegacyAerialCleanupTests: XCTestCase {
    private var locations: LegacyAerialCleanup.Locations!
    private var defaults: UserDefaults!
    private let suite = "LegacyAerialCleanupTests-\(UUID().uuidString)"
    private let apple = UUID().uuidString, ours = UUID().uuidString

    override func setUpWithError() throws {
        locations = .init(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        defaults = UserDefaults(suiteName: suite)
        for dir in [locations.videos, locations.thumbnails,
                    locations.manifest.deletingLastPathComponent(), locations.store.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: locations.root)
    }

    private func addAsset(_ id: String) throws {
        try Data("v".utf8).write(to: locations.videos.appending(path: "\(id).mov"))
        try Data("t".utf8).write(to: locations.thumbnails.appending(path: "\(id).png"))
    }

    private func names(in dir: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
    }

    private func writeManifest() throws {
        let manifest: [String: Any] = [
            "version": 1,
            "categories": [["id": "landscapes"], ["id": LegacyAerialCleanup.categoryID]],
            "assets": [
                ["id": apple, "categories": ["landscapes"]],
                ["id": ours, "categories": [LegacyAerialCleanup.categoryID]],
            ],
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: locations.manifest)
    }

    private func slot(_ assetID: String) throws -> [String: Any] {
        let configuration = try PropertyListSerialization.data(
            fromPropertyList: ["assetID": assetID], format: .binary, options: 0)
        let choice: [String: Any] = ["Provider": "com.apple.wallpaper.choice.aerials", "Configuration": configuration]
        return ["Linked": ["Content": ["Choices": [choice]]]]
    }

    private func writeStore(_ store: [String: Any]) throws {
        try PropertyListSerialization.data(fromPropertyList: store, format: .binary, options: 0)
            .write(to: locations.store)
    }

    private func choiceCount(in key: String) throws -> Int? {
        let store = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: locations.store), options: [], format: nil) as? [String: Any]
        let linked = (store?[key] as? [String: Any])?["Linked"] as? [String: Any]
        return ((linked?["Content"] as? [String: Any])?["Choices"] as? [Any])?.count
    }

    func testOnlyOurPartsAreTakenAway() throws {
        for id in [apple, ours] { try addAsset(id) }
        try writeManifest()
        try writeStore(["SystemDefault": try slot(ours), "AllSpacesAndDisplays": try slot(apple)])
        defaults.set(ours, forKey: "AerialsAssetID")
        XCTAssertTrue(LegacyAerialCleanup.isSelected(locations: locations, defaults: defaults))

        XCTAssertTrue(LegacyAerialCleanup.run(locations: locations, defaults: defaults))

        XCTAssertEqual(try names(in: locations.videos), ["\(apple).mov"])
        XCTAssertEqual(try names(in: locations.thumbnails), ["\(apple).png"])
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: locations.manifest)) as? [String: Any]
        XCTAssertEqual((manifest?["assets"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, [apple])
        XCTAssertEqual((manifest?["categories"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, ["landscapes"])
        XCTAssertEqual(try choiceCount(in: "SystemDefault"), 0)
        XCTAssertEqual(try choiceCount(in: "AllSpacesAndDisplays"), 1)
        XCTAssertNil(defaults.string(forKey: "AerialsAssetID"))
        XCTAssertFalse(LegacyAerialCleanup.isSelected(locations: locations, defaults: defaults))
    }

    func testWithNothingLeftNothingIsRewritten() throws {
        try addAsset(apple)
        let manifest = Data(#"{"assets":[],"categories":[]}"#.utf8)
        try manifest.write(to: locations.manifest)
        try writeStore(["SystemDefault": try slot(apple)])

        XCTAssertFalse(LegacyAerialCleanup.run(locations: locations, defaults: defaults))

        XCTAssertEqual(try Data(contentsOf: locations.manifest), manifest)
        XCTAssertEqual(try names(in: locations.videos), ["\(apple).mov"])
        XCTAssertEqual(try choiceCount(in: "SystemDefault"), 1)
    }

    func testAnIDThatIsNotAUUIDRemovesNothing() throws {
        try addAsset(apple)

        LegacyAerialCleanup.removeAssetFiles(
            ids: ["", "../videos/\(apple)"], videos: locations.videos, thumbnails: locations.thumbnails)

        XCTAssertEqual(try names(in: locations.videos), ["\(apple).mov"])
        XCTAssertEqual(try names(in: locations.thumbnails), ["\(apple).png"])
    }
}
