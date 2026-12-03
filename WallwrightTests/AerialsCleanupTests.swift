//
//  AerialsCleanupTests.swift
//  WallwrightTests
//

import XCTest
@testable import Wallwright

/// The aerials folders belong to macOS. Only files Wallwright created may be deleted there.
final class AerialsCleanupTests: XCTestCase {
    private var root: URL!
    private var videos: URL { root.appending(path: "videos") }
    private var thumbs: URL { root.appending(path: "thumbnails") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        for dir in [videos, thumbs] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func addAsset(_ id: String) throws {
        try Data("v".utf8).write(to: videos.appending(path: "\(id).mov"))
        try Data("t".utf8).write(to: thumbs.appending(path: "\(id).png"))
    }

    private func names(in dir: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
    }

    func testOnlyTheGivenAssetsFilesAreRemoved() throws {
        let apple = UUID().uuidString, old = UUID().uuidString, current = UUID().uuidString
        for id in [apple, old, current] { try addAsset(id) }

        AerialsInjector.removeAssetFiles(ids: [old], videosDir: videos.path, thumbsDir: thumbs.path)

        XCTAssertEqual(try names(in: videos), ["\(apple).mov", "\(current).mov"])
        XCTAssertEqual(try names(in: thumbs), ["\(apple).png", "\(current).png"])
    }

    func testAnIDThatIsNotAUUIDRemovesNothing() throws {
        let apple = UUID().uuidString
        try addAsset(apple)

        AerialsInjector.removeAssetFiles(
            ids: ["", "../videos/\(apple)"], videosDir: videos.path, thumbsDir: thumbs.path)

        XCTAssertEqual(try names(in: videos), ["\(apple).mov"])
        XCTAssertEqual(try names(in: thumbs), ["\(apple).png"])
    }

    func testOnlyAssetsInOurCategoryCountAsOurs() {
        let manifest: [String: Any] = [
            "assets": [
                ["id": "apple", "categories": ["landscapes"]],
                ["id": "ours", "categories": ["mine"]],
                ["id": "uncategorized"],
            ]
        ]

        XCTAssertEqual(AerialsInjector.ownAssetIDs(inManifest: manifest, categoryID: "mine"), ["ours"])
    }
}
