//
//  SteamWorkshopLeftoversTests.swift
//  WallwrightTests
//

import XCTest
@testable import Wallwright

final class SteamWorkshopLeftoversTests: XCTestCase {
    private var folder: URL!
    private var downloads: URL!
    private var outside: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "SteamWorkshopLeftoversTests-\(UUID().uuidString)")
        downloads = folder.appending(path: "431960")
        outside = folder.appending(path: "outside")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: outside.appending(path: "keep.mp4"))
    }

    override func tearDown() {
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
}
