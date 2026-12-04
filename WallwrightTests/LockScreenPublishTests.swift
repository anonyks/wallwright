//
//  LockScreenPublishTests.swift
//  WallwrightTests
//

import XCTest
@testable import Wallwright

/// When the lock screen has to be handed new files: a crop rewrites a video under the same name.
final class LockScreenPublishTests: XCTestCase {
    private var root: URL!
    private var video: URL { root.appending(path: "video.mp4") }
    private var poster: URL { root.appending(path: "poster.jpg") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ text: String, to url: URL, at seconds: TimeInterval) throws {
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: url.path)
    }

    func testUnchangedFilesCompareEqual() throws {
        try write("video", to: video, at: 1_000)

        XCTAssertEqual(
            LockScreenExtensionBridge.PublishedContent([video]),
            LockScreenExtensionBridge.PublishedContent([video]))
    }

    func testARewrittenFileCountsAsNew() throws {
        try write("video", to: video, at: 1_000)
        let before = LockScreenExtensionBridge.PublishedContent([video])

        try write("VIDEO", to: video, at: 2_000)

        XCTAssertNotEqual(before, LockScreenExtensionBridge.PublishedContent([video]))
    }

    func testThePosterIsRemadeOnceTheVideoIsNewer() throws {
        try write("video", to: video, at: 1_000)
        XCTAssertFalse(LockScreenExtensionBridge.isPoster(poster, currentFor: video))

        try write("poster", to: poster, at: 1_500)
        XCTAssertTrue(LockScreenExtensionBridge.isPoster(poster, currentFor: video))

        try write("cropped", to: video, at: 2_000)
        XCTAssertFalse(LockScreenExtensionBridge.isPoster(poster, currentFor: video))
    }

    func testAnEmptyPosterIsRemade() throws {
        try write("video", to: video, at: 1_000)
        try write("", to: poster, at: 1_500)

        XCTAssertFalse(LockScreenExtensionBridge.isPoster(poster, currentFor: video))
    }
}
