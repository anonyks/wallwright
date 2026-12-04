//
//  PackageContainmentTests.swift
//  WallwrightTests
//

import AppKit
import XCTest
@testable import Wallwright

/// A package is someone else's folder, and its project.json says which files importing it reads,
/// converts, moves and deletes. Only preparing is exercised here: it comes first for every package,
/// and writes nothing to the library.
final class PackageContainmentTests: XCTestCase {
    private var folder: URL!
    private var package: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "PackageContainmentTests-\(UUID().uuidString)")
        package = folder.appending(path: "package")
        try FileManager.default.createDirectory(at: package.appending(path: "media"), withIntermediateDirectories: true)
        try picture(at: package.appending(path: "preview.jpg"))
        try picture(at: folder.appending(path: "outside.jpg"))
        try Data("video".utf8).write(to: package.appending(path: "media/video.mp4"))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func picture(at url: URL) throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:])).write(to: url)
    }

    private func link(_ name: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(
            atPath: package.appending(path: name).path, withDestinationPath: target)
    }

    private func prepare(file: String = "media/video.mp4", preview: String = "preview.jpg", directory: URL? = nil) async throws -> PendingPackageImport {
        let project = WEProject(file: file, preview: preview, title: "Package", type: "video")
        try JSONEncoder().encode(project).write(to: package.appending(path: "project.json"))
        return try await PackageImporter.preparePending(at: directory ?? package)
    }

    private func assertRefused(
        file: String = "media/video.mp4", preview: String = "preview.jpg", directory: URL? = nil,
        _ line: UInt = #line
    ) async {
        do {
            _ = try await prepare(file: file, preview: preview, directory: directory)
            XCTFail("It was accepted", line: line)
        } catch PackageImportError.reachesOutside {
        } catch {
            XCTFail("\(error)", line: line)
        }
    }

    func testNamesThatStayBelowTheFolder() {
        for name in ["video.mp4", "media/video.mp4", "./video.mp4", "media/../video.mp4", "/video.mp4",
                     "..video.mp4", "video..mp4", "...", "media//video.mp4"] {
            XCTAssertTrue(PackageImporter.leadsInside(name), name)
        }
    }

    func testNamesThatLeaveTheFolderOrMeanTheFolderItself() {
        for name in ["../video.mp4", "media/../../video.mp4", "../package/video.mp4", "/../video.mp4",
                     "./../video.mp4", "..", "", ".", "/", "media/..",
                     // One character to Swift, a separator and then a mark to the file system.
                     "../\u{301}video.mp4", "media/../../\u{301}video.mp4",
                     // The file system would stop reading at the zero.
                     "..\u{0}video.mp4"] {
            XCTAssertFalse(PackageImporter.leadsInside(name), name.debugDescription)
        }
    }

    func testAPackageThatKeepsToItselfIsAccepted() async throws {
        let pending = try await prepare()

        XCTAssertEqual(pending.title, "Package")
    }

    func testAVideoNameLeadingOutsideIsRefused() async {
        await assertRefused(file: "../../Movies/holiday.mkv")
    }

    func testAPreviewNameLeadingOutsideIsRefused() async {
        // There is a picture there, so only the check stands in the way.
        await assertRefused(preview: "../outside.jpg")
    }

    func testALinkToAFolderOutsideIsRefused() async throws {
        try link("elsewhere", to: folder.path)

        await assertRefused(file: "elsewhere/video.mp4")
    }

    func testALinkNoNameMentionsIsRefusedToo() async throws {
        // Where a converted copy of the video would be written.
        try link("media/video-h264.mp4", to: "../../not-there-yet.mp4")

        await assertRefused()
    }

    func testALinkedProjectFileIsRefused() async throws {
        let project = WEProject(file: "media/video.mp4", preview: "preview.jpg", title: "Package", type: "video")
        try JSONEncoder().encode(project).write(to: folder.appending(path: "project.json"))
        try link("project.json", to: "../project.json")

        do {
            _ = try await PackageImporter.preparePending(at: package)
            XCTFail("It was accepted")
        } catch PackageImportError.reachesOutside {}
    }

    func testAPackageThatIsItselfALinkIsRefused() async throws {
        let door = folder.appending(path: "door")
        try FileManager.default.createSymbolicLink(at: door, withDestinationURL: package)

        await assertRefused(directory: door)
        // As a folder picked in an open panel is written.
        await assertRefused(directory: URL(fileURLWithPath: door.path, isDirectory: true))
    }

    func testAPackageReachedThroughALinkedParentIsAccepted() async throws {
        // A Steam library moved to another disk and linked back.
        let door = folder.appending(path: "door")
        try FileManager.default.createSymbolicLink(at: door, withDestinationURL: folder)

        _ = try await prepare(directory: door.appending(path: "package"))
    }
}
