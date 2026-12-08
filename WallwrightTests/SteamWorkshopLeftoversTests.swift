//
//  SteamWorkshopLeftoversTests.swift
//  WallwrightTests
//

import AppKit
import XCTest
@testable import Wallwright

final class SteamWorkshopLeftoversTests: XCTestCase {
    private var folder: URL!
    private var downloads: URL!
    private var outside: URL!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "SteamWorkshopLeftoversTests-\(UUID().uuidString)")
        downloads = folder.appending(path: "431960")
        outside = folder.appending(path: "outside")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: outside.appending(path: "keep.mp4"))
        suite = "SteamWorkshopLeftoversTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func item(_ name: String, files: [String] = []) throws {
        let url = downloads.appending(path: name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for file in files { try Data("x".utf8).write(to: url.appending(path: file)) }
    }

    private func names(in url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    func testDownloadsLeftBehindAreRemoved() throws {
        try item("3819021758", files: ["91.mp4", "preview.jpg", "project.json"])
        try item("3818892184")

        let removed = SteamWorkshopLeftovers.remove(from: downloads)

        XCTAssertEqual(removed, ["3818892184", "3819021758"])
        XCTAssertEqual(names(in: downloads), [])
    }

    func testAnythingNotNamedLikeAnItemIsLeftAlone() throws {
        try item("notes")
        try item("123abc")
        try Data("x".utf8).write(to: downloads.appending(path: ".DS_Store"))

        XCTAssertEqual(SteamWorkshopLeftovers.remove(from: downloads), [])
        XCTAssertEqual(names(in: downloads), [".DS_Store", "123abc", "notes"])
    }

    func testALinkNamedLikeAnItemIsRemovedButNotWhatItPointsTo() throws {
        try FileManager.default.createSymbolicLink(at: downloads.appending(path: "42"), withDestinationURL: outside)

        XCTAssertEqual(SteamWorkshopLeftovers.remove(from: downloads), ["42"])
        XCTAssertEqual(names(in: outside), ["keep.mp4"])
    }

    func testNothingIsRemovedThroughALinkedFolder() throws {
        try FileManager.default.moveItem(at: outside, to: folder.appending(path: "elsewhere"))
        let elsewhere = folder.appending(path: "elsewhere")
        try FileManager.default.createDirectory(at: elsewhere.appending(path: "7"), withIntermediateDirectories: true)
        let door = folder.appending(path: "door")
        try FileManager.default.createSymbolicLink(at: door, withDestinationURL: elsewhere)

        XCTAssertEqual(SteamWorkshopLeftovers.remove(from: door), [])
        XCTAssertEqual(names(in: elsewhere), ["7", "keep.mp4"])
    }

    func testAMissingFolderIsFine() {
        XCTAssertEqual(SteamWorkshopLeftovers.remove(from: folder.appending(path: "missing")), [])
    }

    func testTheFolderIsSteamsWallpaperEngineDownloads() {
        XCTAssertEqual(
            SteamWorkshopLeftovers.directory.path,
            FileManager.default.homeDirectoryForCurrentUser.path
                + "/Library/Application Support/Steam/steamapps/workshop/content/431960")
    }

    // MARK: Downloads waiting for review

    private var waiting: [String] { defaults.stringArray(forKey: SteamWorkshopLeftovers.awaitingReviewKey) ?? [] }

    /// A Steam download the way the review list holds it.
    private func pending(_ directory: URL, from provider: String? = "steamworkshop") async throws -> PendingPackageImport {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:])).write(to: directory.appending(path: "preview.jpg"))
        try Data("video".utf8).write(to: directory.appending(path: "video.mp4"))
        let project = WEProject(file: "video.mp4", preview: "preview.jpg", title: directory.lastPathComponent, type: "video")
        try JSONEncoder().encode(project).write(to: directory.appending(path: "project.json"))
        return try await PackageImporter.preparePending(at: directory, sourceProvider: provider)
    }

    func testTheReviewListIsRememberedInOrder() async throws {
        let list = [
            try await pending(downloads.appending(path: "300")),
            try await pending(outside.appending(path: "400")),
            try await pending(downloads.appending(path: "100")),
            try await pending(downloads.appending(path: "500"), from: nil),
        ]

        SteamWorkshopLeftovers.rememberAwaitingReview(list, in: downloads, defaults: defaults)

        // Only Steam's own downloads: not a folder elsewhere, not one dragged in by hand.
        XCTAssertEqual(waiting, ["300", "100"])
    }

    func testImportingOrSkippingTheLastOneForgetsIt() async throws {
        var list = [try await pending(downloads.appending(path: "300"))]
        SteamWorkshopLeftovers.rememberAwaitingReview(list, in: downloads, defaults: defaults)

        list.removeFirst()
        SteamWorkshopLeftovers.rememberAwaitingReview(list, in: downloads, defaults: defaults)

        XCTAssertNil(defaults.object(forKey: SteamWorkshopLeftovers.awaitingReviewKey))
    }

    func testDownloadsWaitingForReviewAreKeptAndOfferedAgain() throws {
        try item("3819021758", files: ["91.mp4", "project.json"])
        try item("3818892184", files: ["12.mp4"])
        try item("3798756534", files: ["7.mp4"])
        defaults.set(["3798756534", "3819021758"], forKey: SteamWorkshopLeftovers.awaitingReviewKey)

        let offered = SteamWorkshopLeftovers.tidy(in: downloads, defaults: defaults)

        XCTAssertEqual(offered.map(\.lastPathComponent), ["3798756534", "3819021758"])
        XCTAssertEqual(names(in: downloads), ["3798756534", "3819021758"])
        XCTAssertEqual(names(in: offered[1]), ["91.mp4", "project.json"])
    }

    func testOnlyRealItemFoldersAreOfferedAgain() throws {
        try item("1")
        try item("notes")
        try FileManager.default.createSymbolicLink(at: downloads.appending(path: "42"), withDestinationURL: outside)
        defaults.set(["9", "1", "1", "notes", "../outside", "42", ""], forKey: SteamWorkshopLeftovers.awaitingReviewKey)

        let offered = SteamWorkshopLeftovers.tidy(in: downloads, defaults: defaults)

        // A remembered one that's gone, a name that isn't an item, a repeat, and a link are not
        // offered. The link is removed as usual, not what it points to.
        XCTAssertEqual(offered.map(\.lastPathComponent), ["1"])
        XCTAssertEqual(names(in: downloads), ["1", "notes"])
        XCTAssertEqual(names(in: outside), ["keep.mp4"])
    }

    func testWithNothingRememberedEverythingGoesAsBefore() throws {
        try item("3819021758")

        XCTAssertEqual(SteamWorkshopLeftovers.tidy(in: downloads, defaults: defaults), [])
        XCTAssertEqual(names(in: downloads), [])
    }

    func testAnOfferedDownloadComesBackAsASteamImport() async throws {
        let folder = try await pending(downloads.appending(path: "3819021758")).sourceDirectory
        // The same call Wallwright makes at launch for each download it offers again.
        let again = try await PackageImporter.preparePending(
            at: folder, sourceId: folder.lastPathComponent, sourceProvider: "steamworkshop")

        XCTAssertEqual(again.sourceId, "3819021758")
        XCTAssertEqual(SteamWorkshopLeftovers.itemNames(of: [again], in: downloads), ["3819021758"])
    }
}
