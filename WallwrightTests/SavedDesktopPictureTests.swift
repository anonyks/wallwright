//
//  SavedDesktopPictureTests.swift
//  WallwrightTests
//

import XCTest
@testable import Wallwright

/// Which desktop picture is remembered at launch, to be put back at quit.
final class SavedDesktopPictureTests: XCTestCase {
    private let library = URL(fileURLWithPath: "/Users/someone/Library/Application Support/Wallwright")

    private func remembered(_ path: String, ownWallpaperSelected: Bool = false) -> String? {
        AppDelegate.desktopPictureToRemember(
            URL(fileURLWithPath: path), ownWallpaperSelected: ownWallpaperSelected,
            ownDirectories: [library]
        )?.path
    }

    func testTheUsersPictureIsRemembered() {
        XCTAssertEqual(remembered("/Users/someone/Pictures/new.jpg"), "/Users/someone/Pictures/new.jpg")
    }

    func testNothingIsRememberedWhileOurWallpaperIsSelected() {
        XCTAssertNil(remembered("/System/Library/CoreServices/DefaultDesktop.heic", ownWallpaperSelected: true))
    }

    func testOurOwnFilesAreNotRemembered() {
        XCTAssertNil(remembered(library.path + "/Sunset/sunset.jpg"))
        XCTAssertNil(remembered("/Users/someone/Library/Caches/staticWP_A.tiff"))
    }

    func testAFolderThatOnlyStartsLikeOursIsTheUsers() {
        XCTAssertNotNil(remembered(library.path + " Photos/mine.jpg"))
    }
}
