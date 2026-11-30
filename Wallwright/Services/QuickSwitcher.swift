//
//  QuickSwitcher.swift
//  Wallwright
//
//  The library's search (⌘K), opened from any app by a global hotkey.
//

import Foundation

/// Remembers how the switcher was opened, so closing it puts things back: a library window it
/// had to open is closed again, and the app that was in front gets the keyboard back.
///
/// What it needs from the app is passed in, so the rules can be tested without any windows.
/// Main thread only.
final class QuickSwitcher {
    struct App {
        var isActive: () -> Bool
        var isLibraryVisible: () -> Bool
        var isSearchOpen: () -> Bool
        /// A sheet or panel the search can't open on top of.
        var isOtherPanelOpen: () -> Bool
        var showLibrary: () -> Void
        var closeLibrary: () -> Void
        var openSearch: () -> Void
        var closeSearch: () -> Void
        /// A way back to the app now in front, or nil if that's this one.
        var returnToFrontApp: () -> (() -> Void)?
    }

    private struct Session {
        let closesLibrary: Bool
        var goBack: (() -> Void)?
    }

    private let app: App
    private var session: Session?

    init(app: App) {
        self.app = app
    }

    /// The hotkey.
    func toggle() {
        // The app can go on counting the search as open after its window was closed under it.
        if !app.isLibraryVisible() {
            session = nil
        } else if app.isSearchOpen(), app.isActive() {
            app.closeSearch()
            return
        }
        guard !app.isOtherPanelOpen() else {
            app.showLibrary()
            return
        }
        // Before the library is shown, which changes both answers.
        if session == nil {
            session = Session(closesLibrary: !app.isLibraryVisible(), goBack: app.returnToFrontApp())
        }
        app.showLibrary()
        app.openSearch()
    }

    /// The search closed, by a choice, Escape or a click outside it.
    func searchDidClose() {
        guard let ended = session else { return }
        session = nil
        if ended.closesLibrary { app.closeLibrary() }
        ended.goBack?()
    }

    /// The choice leads somewhere in the app, so the library stays.
    func stayInLibrary() {
        session = nil
    }

    /// Another app was picked while the search was up. It keeps the keyboard.
    func appDidResignActive() {
        guard session != nil else { return }
        session?.goBack = nil
        app.closeSearch()
    }
}
