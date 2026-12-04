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

    private let screen = CGSize(width: 3024, height: 1964)

    private func savedPoster(covering bounds: CGSize) -> String? {
        LockScreenExtensionBridge.savedPoster(in: root, for: video, covering: bounds)?.lastPathComponent
    }

    func testAPosterMadeForAScreenThisBigIsUsedAgain() throws {
        try write("video", to: video, at: 1_000)
        let name = LockScreenExtensionBridge.posterName(covering: screen)
        try write("poster", to: root.appending(path: name), at: 1_500)

        XCTAssertEqual(savedPoster(covering: screen), name)
        XCTAssertEqual(savedPoster(covering: CGSize(width: 1920, height: 1080)), name)
        XCTAssertNil(savedPoster(covering: CGSize(width: 3840, height: 2160)))
    }

    func testAPosterOfAnEarlierVersionIsRemade() throws {
        try write("video", to: video, at: 1_000)
        try write("small", to: root.appending(path: "lock-screen-poster.jpg"), at: 1_500)

        XCTAssertNil(savedPoster(covering: screen))
    }

    func testOnlyOtherPostersAreRemoved() throws {
        let kept = root.appending(path: LockScreenExtensionBridge.posterName(covering: screen))
        for url in [kept, root.appending(path: "lock-screen-poster.jpg"),
                    root.appending(path: "preview.jpg"), video] {
            try write("x", to: url, at: 1_000)
        }

        LockScreenExtensionBridge.removePosters(in: root, except: kept)

        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: root.path)),
            [kept.lastPathComponent, "preview.jpg", "video.mp4"])
    }

    func testOnlyPauseAndStopKeepTheStillOnBattery() {
        XCTAssertFalse(LockScreenExtensionBridge.keepsStillOnBattery(.keepRunning))
        XCTAssertTrue(LockScreenExtensionBridge.keepsStillOnBattery(.pause))
        XCTAssertTrue(LockScreenExtensionBridge.keepsStillOnBattery(.stop))
    }

    func testTheBatteryChoiceReachesTheExtension() throws {
        var config = LockScreenExchangeConfig(imageFileName: "a.jpg", videoFileName: "a.mov")
        config.stillOnBattery = true

        let read = try JSONDecoder().decode(
            LockScreenExchangeConfig.self, from: JSONEncoder().encode(config))

        XCTAssertEqual(read.stillOnBattery, true)
    }

    func testAConfigurationWithoutTheBatteryChoiceStillReads() throws {
        let old = Data(#"{"version":1,"revision":"r","imageFileName":"a.jpg","videoFileName":"a.mov"}"#.utf8)

        XCTAssertNil(try JSONDecoder().decode(LockScreenExchangeConfig.self, from: old).stillOnBattery)
    }

    private func picture(_ shade: (Int) -> CGFloat) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        for column in 0..<8 {
            context.setFillColor(gray: shade(column), alpha: 1)
            context.fill(CGRect(x: column * 80, y: 0, width: 80, height: 360))
        }
        return try XCTUnwrap(context.makeImage())
    }

    func testASolidFrameIsBlank() throws {
        XCTAssertTrue(LockScreenExtensionBridge.isBlank(try picture { _ in 0 }))
        XCTAssertTrue(LockScreenExtensionBridge.isBlank(try picture { _ in 1 }))
    }

    func testAFrameWithAPictureIsNotBlank() throws {
        XCTAssertFalse(LockScreenExtensionBridge.isBlank(try picture { $0 == 3 ? 0.5 : 0 }))
    }

    func testBatteryStillsAreKeptApartFromPosters() throws {
        try write("video", to: video, at: 1_000)
        let poster = LockScreenExtensionBridge.posterName(covering: screen)
        let battery = LockScreenExtensionBridge.posterName(
            covering: screen, prefix: LockScreenExtensionBridge.batteryStillPrefix)
        for name in [poster, battery] { try write("x", to: root.appending(path: name), at: 1_500) }

        XCTAssertEqual(savedPoster(covering: screen), poster)
        LockScreenExtensionBridge.removePosters(in: root, except: root.appending(path: poster))

        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: root.path)),
            [poster, battery, "video.mp4"])
    }

    func testAnEmptyPosterIsRemade() throws {
        try write("video", to: video, at: 1_000)
        try write("", to: poster, at: 1_500)

        XCTAssertFalse(LockScreenExtensionBridge.isPoster(poster, currentFor: video))
    }
}
