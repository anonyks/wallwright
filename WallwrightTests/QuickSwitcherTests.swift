//
//  QuickSwitcherTests.swift
//  WallwrightTests
//

import XCTest
@testable import Wallwright

final class QuickSwitcherTests: XCTestCase {
    /// Stands in for the app: what the switcher asks about, and what it was told to do.
    private final class FakeApp {
        var isActive = false
        var isLibraryVisible = false
        var isSearchOpen = false
        var isOtherPanelOpen = false
        /// False when this app is already in front.
        var hasFrontApp = true
        var log: [String] = []
        lazy var switcher = QuickSwitcher(app: QuickSwitcher.App(
            isActive: { self.isActive },
            isLibraryVisible: { self.isLibraryVisible },
            isSearchOpen: { self.isSearchOpen },
            isOtherPanelOpen: { self.isOtherPanelOpen },
            showLibrary: { self.log.append("show"); self.isLibraryVisible = true; self.isActive = true },
            closeLibrary: { self.log.append("close"); self.isLibraryVisible = false },
            openSearch: { self.isSearchOpen = true },
            closeSearch: { self.close() },
            returnToFrontApp: { self.hasFrontApp && !self.isActive ? { self.log.append("back"); self.isActive = false } : nil }
        ))

        /// The search closing for any reason, as the app reports it.
        func close() {
            guard isSearchOpen else { return }
            isSearchOpen = false
            switcher.searchDidClose()
        }
    }

    func testAWindowItOpenedIsClosedAndTheOtherAppGetsTheKeyboardBack() {
        let app = FakeApp()
        app.switcher.toggle()
        XCTAssertTrue(app.isSearchOpen)
        app.close()
        XCTAssertEqual(app.log, ["show", "close", "back"])
    }

    func testAnOpenLibraryStaysOpen() {
        let app = FakeApp()
        app.isLibraryVisible = true
        app.switcher.toggle()
        app.close()
        XCTAssertEqual(app.log, ["show", "back"])
    }

    func testFromTheLibraryItselfNothingElseMoves() {
        let app = FakeApp()
        app.isLibraryVisible = true
        app.isActive = true
        app.switcher.toggle()
        app.close()
        XCTAssertEqual(app.log, ["show"])
    }

    func testPressingAgainClosesIt() {
        let app = FakeApp()
        app.switcher.toggle()
        app.switcher.toggle()
        XCTAssertFalse(app.isSearchOpen)
        XCTAssertEqual(app.log, ["show", "close", "back"])
    }

    /// ⌘W with the search up: the window goes, but the search still counts as open.
    func testAfterTheWindowWasClosedUnderItTheNextPressOpensItAgain() {
        let app = FakeApp()
        app.switcher.toggle()
        app.isLibraryVisible = false
        app.log = []
        app.switcher.toggle()
        XCTAssertTrue(app.isSearchOpen)
        XCTAssertEqual(app.log, ["show"])
        app.close()
        XCTAssertEqual(app.log, ["show", "close"])
    }

    func testAChoiceInsideTheAppKeepsTheWindow() {
        let app = FakeApp()
        app.switcher.toggle()
        app.switcher.stayInLibrary()
        app.close()
        XCTAssertEqual(app.log, ["show"])
    }

    func testPickingAnotherAppDoesNotPullTheKeyboardBack() {
        let app = FakeApp()
        app.switcher.toggle()
        app.isActive = false
        app.switcher.appDidResignActive()
        XCTAssertFalse(app.isSearchOpen)
        XCTAssertEqual(app.log, ["show", "close"])
    }

    func testAnotherPanelIsLeftAlone() {
        let app = FakeApp()
        app.isOtherPanelOpen = true
        app.switcher.toggle()
        XCTAssertFalse(app.isSearchOpen)
        XCTAssertEqual(app.log, ["show"])
    }

    /// ⌘K, with the switcher never involved.
    func testASearchOpenedInTheLibraryClosesWithNoSideEffects() {
        let app = FakeApp()
        app.isLibraryVisible = true
        app.isActive = true
        app.isSearchOpen = true
        app.close()
        app.switcher.appDidResignActive()
        XCTAssertEqual(app.log, [])
    }

    func testOneUseLeavesNothingBehindForTheNext() {
        let app = FakeApp()
        app.switcher.toggle()
        app.switcher.stayInLibrary()
        app.close()
        app.log = []
        app.isActive = false
        app.switcher.toggle()
        app.close()
        XCTAssertEqual(app.log, ["show", "back"])
    }

    // MARK: Saved hotkeys

    private func roundTrip(_ settings: GlobalSettings) throws -> GlobalSettings {
        try JSONDecoder().decode(GlobalSettings.self, from: JSONEncoder().encode(settings))
    }

    func testAClearedHotkeyStaysCleared() throws {
        var settings = try JSONDecoder().decode(GlobalSettings.self, from: Data("{}".utf8))
        XCTAssertNotNil(settings.pauseHotkey)
        settings.pauseHotkey = nil
        settings.quickSwitcherHotkey = nil
        let saved = try roundTrip(settings)
        XCTAssertNil(saved.pauseHotkey)
        XCTAssertNil(saved.quickSwitcherHotkey)
        XCTAssertNotNil(saved.muteHotkey)
    }

    func testSettingsSavedWithoutAHotkeyGetTheDefault() throws {
        let settings = try JSONDecoder().decode(GlobalSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(settings.quickSwitcherHotkey?.characters, "K")
    }

    func testAChosenHotkeyIsKept() throws {
        var settings = try JSONDecoder().decode(GlobalSettings.self, from: Data("{}".utf8))
        let chosen = Hotkey(keyCode: 5, modifiers: 1_310_720, characters: "G")
        settings.quickSwitcherHotkey = chosen
        XCTAssertEqual(try roundTrip(settings).quickSwitcherHotkey, chosen)
    }
}
