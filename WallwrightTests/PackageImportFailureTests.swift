//
//  PackageImportFailureTests.swift
//  WallwrightTests
//

import AppKit
import XCTest
@testable import Wallwright

/// What's kept and what's said when a package import fails. A successful import here does go
/// into the real library, and is removed again afterward.
final class PackageImportFailureTests: XCTestCase {
    private var folder: URL!
    private var imported: [URL] = []

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "PackageImportFailureTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        for url in imported { try? FileManager.default.removeItem(at: url) }
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func picture(at url: URL) throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:])).write(to: url)
    }

    /// A video package whose video can't be read, or an image package that imports.
    private func package(_ name: String, type: String) throws -> URL {
        let directory = folder.appending(path: name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try picture(at: directory.appending(path: "preview.jpg"))
        let file = type == "video" ? "video.mp4" : "picture.jpg"
        if type == "video" {
            try Data("not a video".utf8).write(to: directory.appending(path: file))
        } else {
            try picture(at: directory.appending(path: file))
        }
        let project = WEProject(file: file, preview: "preview.jpg", title: name, type: type)
        try JSONEncoder().encode(project).write(to: directory.appending(path: "project.json"))
        return directory
    }

    private func pending(_ directory: URL, from provider: String?) async throws -> PendingPackageImport {
        try await PackageImporter.preparePending(at: directory, sourceProvider: provider)
    }

    private func library() -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.wallpapersDirectory.path)) ?? [])
    }

    func testAFailedSteamImportSaysWhyAndKeepsTheDownload() async throws {
        let download = try package("Broken \(UUID().uuidString)", type: "video")
        let before = library()

        do {
            try await PackageImporter.importAndRelease(try await pending(download, from: "steamworkshop"))
            XCTFail("It was imported")
        } catch {
            XCTAssertEqual(error.localizedDescription, VideoTranscoderError.probeFailed.localizedDescription)
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: download.appending(path: "video.mp4").path))
        XCTAssertEqual(library(), before)
    }

    func testAnImportedSteamDownloadIsRemoved() async throws {
        let download = try package("Fine \(UUID().uuidString)", type: "image")

        imported.append(try await PackageImporter.importAndRelease(try await pending(download, from: "steamworkshop")))

        XCTAssertFalse(FileManager.default.fileExists(atPath: download.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: imported[0].appending(path: "picture.jpg").path))
    }

    func testAnImportedFolderOfTheUsersOwnIsKept() async throws {
        let own = try package("Own \(UUID().uuidString)", type: "image")

        imported.append(try await PackageImporter.importAndRelease(try await pending(own, from: nil)))

        XCTAssertTrue(FileManager.default.fileExists(atPath: own.appending(path: "picture.jpg").path))
    }

    func testAZipSaysWhichWallpapersWereNotImported() async throws {
        let contents = folder.appending(path: "contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let web = try package("Web Thing", type: "web")
        try FileManager.default.moveItem(at: web, to: contents.appending(path: "Web Thing"))
        let zip = folder.appending(path: "wallpapers.zip")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", contents.path, zip.path]
        try ditto.run()
        ditto.waitUntilExit()
        XCTAssertEqual(ditto.terminationStatus, 0)
        let before = library()

        let result = await ZipImporter.importZip(at: zip)

        XCTAssertEqual(result.imported, 0)
        XCTAssertEqual(result.failures, [
            "Web Thing: \(PackageImportError.unsupportedType("web").localizedDescription)",
        ])
        XCTAssertEqual(library(), before)
    }

    func testTheAlertListsEachWallpaperAndWhy() {
        let one = WPImportError.notImported(["A: no"])
        XCTAssertEqual(one.errorDescription, "Couldn't Import a Wallpaper")
        XCTAssertEqual(one.failureReason, "A: no")

        let seven = WPImportError.notImported((1...7).map { "\($0): no" })
        XCTAssertEqual(seven.errorDescription, "Couldn't Import 7 Wallpapers")
        XCTAssertEqual(seven.failureReason, "1: no\n2: no\n3: no\n4: no\n5: no\nand 2 more")
    }
}
