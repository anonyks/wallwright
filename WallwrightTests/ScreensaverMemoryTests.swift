//
//  ScreensaverMemoryTests.swift
//  WallwrightTests
//

import XCTest
@testable import Wallwright

/// What is saved as the user's own screensaver before Wallwright takes over, and what is put back.
final class ScreensaverMemoryTests: XCTestCase {
    private let ours: [String: Any] = [
        "moduleName": "WallwrightLockScreenExtension",
        "path": "/Applications/Wallwright.app/Contents/Extensions/WallwrightLockScreenExtension.appex",
        "type": "0",
    ]
    /// As macOS writes it: `type` is a number.
    private let theirs: [String: Any] = ["moduleName": "Flurry", "path": "/x/Flurry.saver", "type": 0]

    func testTheUsersModuleIsRememberedWithItsNumber() {
        let saved = AerialsInjector.screensaverToRemember(theirs)

        XCTAssertEqual(saved["path"] as? String, "/x/Flurry.saver")
        XCTAssertEqual(saved["type"] as? Int, 0)
        XCTAssertEqual(AerialsInjector.screensaverToRestore(saved)?["type"] as? Int, 0)
    }

    func testOurOwnModuleIsNeverRemembered() {
        XCTAssertTrue(AerialsInjector.screensaverToRemember(ours).isEmpty)
    }

    func testAnAlreadySavedModuleOfOursIsRemovedNotRestored() {
        XCTAssertNil(AerialsInjector.screensaverToRestore(ours))
    }

    func testNothingSetBeforeMeansTheSettingIsRemoved() {
        XCTAssertTrue(AerialsInjector.screensaverToRemember(nil).isEmpty)
        XCTAssertNil(AerialsInjector.screensaverToRestore([:]))
    }
}
