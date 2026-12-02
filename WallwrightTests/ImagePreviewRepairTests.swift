//
//  ImagePreviewRepairTests.swift
//  WallwrightTests
//

import XCTest
@testable import Wallwright

final class ImagePreviewRepairTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs = []
        super.tearDown()
    }

    /// A package the way old imports made them: the preview is the image itself.
    private func makePackage(
        file: String = "big.png", preview: String? = nil, width: Int = 2000, height: Int = 1000,
        type: String = "image"
    ) throws -> (dir: URL, project: WEProject) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ImagePreviewRepairTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: width * 4, bitsPerPixel: 32
        ))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: dir.appending(path: file))
        let project = WEProject(file: file, preview: preview ?? file, title: "Old Import", type: type)
        try save(project, in: dir)
        return (dir, project)
    }

    private func save(_ project: WEProject, in dir: URL) throws {
        try JSONEncoder().encode(project).write(to: dir.appending(path: "project.json"))
    }

    private func savedProject(in dir: URL) throws -> WEProject {
        try JSONDecoder().decode(WEProject.self, from: Data(contentsOf: dir.appending(path: "project.json")))
    }

    private func names(in dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    }

    func testLargeImageGetsASmallPreviewAndIsLeftAlone() throws {
        let (dir, project) = try makePackage()
        let original = try Data(contentsOf: dir.appending(path: "big.png"))

        let updated = try XCTUnwrap(ImageImporter.replaceFullSizePreview(of: project, in: dir))

        XCTAssertEqual(updated.preview, "preview.jpg")
        XCTAssertEqual(updated.file, "big.png")
        XCTAssertEqual(try savedProject(in: dir), updated)
        XCTAssertEqual(ThumbnailDownsampler.longestSide(at: dir.appending(path: "preview.jpg")), 640)
        XCTAssertEqual(try Data(contentsOf: dir.appending(path: "big.png")), original)
    }

    func testImageNamedPreviewIsNotOverwritten() throws {
        let (dir, project) = try makePackage(file: "Preview.jpg")
        let original = try Data(contentsOf: dir.appending(path: "Preview.jpg"))

        let updated = try XCTUnwrap(ImageImporter.replaceFullSizePreview(of: project, in: dir))

        XCTAssertEqual(updated.preview, "thumbnail.jpg")
        XCTAssertEqual(updated.file, "Preview.jpg")
        XCTAssertEqual(try Data(contentsOf: dir.appending(path: "Preview.jpg")), original)
    }

    func testNothingIsOverwrittenWhenBothNamesAreTaken() throws {
        let (dir, project) = try makePackage()
        try Data("mine".utf8).write(to: dir.appending(path: "preview.jpg"))
        try Data("also mine".utf8).write(to: dir.appending(path: "thumbnail.jpg"))

        XCTAssertNil(ImageImporter.replaceFullSizePreview(of: project, in: dir))

        XCTAssertEqual(try Data(contentsOf: dir.appending(path: "preview.jpg")), Data("mine".utf8))
        XCTAssertEqual(try Data(contentsOf: dir.appending(path: "thumbnail.jpg")), Data("also mine".utf8))
        XCTAssertEqual(try savedProject(in: dir), project)
    }

    func testOtherPackagesAreLeftAlone() throws {
        let small = try makePackage(width: 1280, height: 720)
        let video = try makePackage(type: "video")
        let ownPreview = try makePackage(preview: "other.jpg")
        for package in [small, video, ownPreview] {
            let before = try names(in: package.dir)
            XCTAssertNil(ImageImporter.replaceFullSizePreview(of: package.project, in: package.dir))
            XCTAssertEqual(try names(in: package.dir), before)
            XCTAssertEqual(try savedProject(in: package.dir), package.project)
        }
    }

    func testUnreadableImageIsLeftAlone() throws {
        let (dir, project) = try makePackage()
        try Data("not an image".utf8).write(to: dir.appending(path: "big.png"))

        XCTAssertNil(ImageImporter.replaceFullSizePreview(of: project, in: dir))
        XCTAssertEqual(try names(in: dir), ["big.png", "project.json"])
    }

    func testAnEditSavedSinceTheScanReadTheProjectSurvives() throws {
        let (dir, stale) = try makePackage()
        var edited = stale
        edited.title = "Renamed"
        edited.isPinned = true
        try save(edited, in: dir)

        let updated = try XCTUnwrap(ImageImporter.replaceFullSizePreview(of: stale, in: dir))

        XCTAssertEqual(updated.title, "Renamed")
        XCTAssertEqual(updated.isPinned, true)
        XCTAssertEqual(try savedProject(in: dir), updated)
    }

    func testASecondScanWithTheOldProjectDoesNothingMore() throws {
        let (dir, project) = try makePackage()
        XCTAssertNotNil(ImageImporter.replaceFullSizePreview(of: project, in: dir))

        XCTAssertNil(ImageImporter.replaceFullSizePreview(of: project, in: dir))
        XCTAssertEqual(try names(in: dir), ["big.png", "preview.jpg", "project.json"])
    }
}
