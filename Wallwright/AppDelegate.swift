//
//  AppDelegate.swift
//  Wallwright
//
//  Created by Haren on 2023/6/6.
//

import Cocoa
import SwiftUI
import AVKit
import os

class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    
    var statusItem: NSStatusItem!
    var systemUsageMenuItem: NSMenuItem!
    /// Items inserted for the "Now Playing" playlist section — tracked so `menuWillOpen(_:)` can
    /// remove exactly these before rebuilding, since (unlike Recent Wallpapers) this section's
    /// item count varies: present only while a playlist is active, absent otherwise.
    var nowPlayingMenuItems: [NSMenuItem] = []
    var settingsWindow: NSWindow!
    
    var mainWindowController: MainWindowController!
    
    var wallpaperWindows: [String: NSWindow] = [:]
    var clockWindows: [String: NSWindow] = [:]
    
    var contentViewModel = ContentViewModel()

    lazy var quickSwitcher = QuickSwitcher(app: QuickSwitcher.App(
        isActive: { NSApp.isActive },
        isLibraryVisible: { [unowned self] in mainWindowController.window.isVisible },
        isSearchOpen: { [unowned self] in contentViewModel.isCommandPaletteReveal },
        isOtherPanelOpen: { [unowned self] in
            let model = contentViewModel
            return model.isDisplaySettingsReveal || model.isClockSettingsReveal || model.isPlaylistSettingsReveal
                || model.isEditWallpaperReveal || model.isYouTubeImportReveal || model.isSteamWorkshopImportReveal
                || model.isDirectURLImportReveal || mainWindowController.window.attachedSheet != nil
        },
        showLibrary: { [unowned self] in
            // Comes to the desktop in use, also over a full screen app, rather than switching
            // to the one the library was last on. Put back once it's up.
            let window: NSWindow = mainWindowController.window
            let behavior = window.collectionBehavior
            window.collectionBehavior.formUnion([.moveToActiveSpace, .fullScreenAuxiliary])
            openMainWindow()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { window.collectionBehavior = behavior }
        },
        closeLibrary: { [unowned self] in mainWindowController.window.close() },
        openSearch: { [unowned self] in contentViewModel.isCommandPaletteReveal = true },
        closeSearch: { [unowned self] in contentViewModel.isCommandPaletteReveal = false },
        returnToFrontApp: {
            guard let front = NSWorkspace.shared.frontmostApplication, front != .current else { return nil }
            return { front.activate() }
        }
    ))
    var wallpaperViewModel = WallpaperViewModel()
    var globalSettingsViewModel = GlobalSettingsViewModel()
    var playlistViewModel = PlaylistViewModel()
    // Implicitly-unwrapped, constructed in `applicationDidFinishLaunching` instead of as a plain
    // stored-property default — `InboxLinksStore` is `@MainActor`-isolated (its own async import
    // pipeline mutates `@Published` state and needs that guarantee), and a stored property's
    // default-value expression runs before `AppDelegate` has any actor context of its own, which
    // the compiler correctly rejects. `applicationDidFinishLaunching` is AppKit-guaranteed main
    // thread, same pattern already used here for `mainWindowController`/`settingsWindow`.
    var inboxLinksStore: InboxLinksStore!
    
    var importOpenPanel: NSOpenPanel!

    /// Held for the app's entire lifetime to disable App Nap. Confirmed live via a CPU-sampling
    /// watch: this process sat at 3-5% CPU (actively decoding) for the first ~60 seconds after the
    /// screen locked, then flatlined to ~0% and stayed there — the classic App Nap signature, not
    /// anything specific to lock/display-sleep handling. Our wallpaper window can never become key
    /// or main by design (see WallpaperWindow below), which is exactly the profile App Nap targets
    /// once a window is fully occluded (guaranteed the moment the lock screen engages) for long
    /// enough. Without this, video decode (and therefore audio) silently stops mid-lock/screensaver
    /// even though nothing in our own code ever paused it.
    ///
    /// Uses `.userInitiatedAllowingIdleSystemSleep`, not the stronger `.userInitiated` this
    /// originally shipped with — confirmed live (2026-08-12) via `pmset -g assertions` that
    /// `.userInitiated` doesn't just exempt this process from App Nap, it also asserts
    /// `PreventUserIdleSystemSleep` for as long as it's held, i.e. for the app's entire lifetime.
    /// That meant the whole Mac never idle-slept while Wallwright was running, full stop — not a
    /// screen-stays-awake-while-a-video-plays situation, an actual "this laptop was on all day"
    /// bug. App Nap and idle system sleep are separate, unrelated mechanisms: exempting this
    /// process from the former doesn't require blocking the latter, and once the system genuinely
    /// sleeps, decode stopping is correct (the whole computer is suspended) — the `Allowing`
    /// variant asks for exactly that: still exempt from App Nap, but no opinion on system sleep.
    private var appNapActivity: NSObjectProtocol?

    static var shared = AppDelegate()
    
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Constructed here, first thing — `MainWindowController` (built at the bottom of this same
        // method) hosts `TopTabBar`/`InboxView`, both of which read `AppDelegate.shared.inboxLinksStore`
        // from a SwiftUI property initializer the moment they're constructed. Confirmed live: leaving
        // this in `applicationDidFinishLaunching` (which actually runs AFTER this method, not before
        // it) left `inboxLinksStore` nil when `MainWindowController()` at the bottom of this same
        // method force-unwrapped it, crashing on every launch.
        inboxLinksStore = InboxLinksStore()

        // Every browse tab (MotionBgs, MoeWalls, Wallper, DesktopHut, UHDPaper, AlphaCoders) loads
        // its thumbnails through plain `AsyncImage`/`RetryingAsyncImage`, which both go through
        // `URLSession.shared` and, by default, Foundation's own `URLCache.shared` — never
        // explicitly sized anywhere in this app, so it was left at whatever Foundation's own
        // undocumented default happens to be. Set explicitly before any image fetch can possibly
        // start, so this cache actually has a real, known, bounded ceiling instead of an
        // unaccountable one. Set on `URLCache.shared` (not a dedicated `URLSession`) since that's
        // exactly the cache `URLSession.shared` — and therefore every plain `AsyncImage` in this
        // app — already reads from.
        URLCache.shared = URLCache(memoryCapacity: 50 * 1024 * 1024, diskCapacity: 200 * 1024 * 1024)

        // 创建设置视窗
        setSettingsWindow()
        
        // 创建桌面壁纸视窗
        setWallpaperWindows()

        // 监听显示器连接/断开
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )

        // Inbox: reuses notifications this app already subscribes to elsewhere for the same reason
        // (LockScreenSync/FullscreenAppMonitor react to unlock; VideoWallpaperViewModel/
        // GlobalSettingsService react to wake) — network state doesn't survive sleep or a lock
        // cycle, so the SSE connection needs the same "re-establish on these exact transitions"
        // treatment, not a new timer. `start()` is idempotent (see InboxTransport's own doc
        // comment), so calling it from four places costs nothing beyond the first real connect
        // (or first reconnect after an actual drop).
        ActiveInboxTransport.shared.onLinkReceived = { [weak self] url in
            self?.inboxLinksStore.add(urlString: url)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(inboxTransportShouldReconnect),
            name: LockScreenSync.screenDidUnlockNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(inboxTransportShouldReconnect),
            name: NSWorkspace.screensDidWakeNotification, object: nil
        )
        ActiveInboxTransport.shared.start()

        // 创建化左上角菜单栏
        setMainMenu()
        
        // 创建化右上角常驻菜单栏
        setStatusMenu()
        
        // 创建主视窗
        self.mainWindowController = MainWindowController()
    }
    
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        // NSMenu.copy() archives/unarchives each item via NSKeyedArchiver, which requires every
        // custom NSMenuItem.view to conform to NSCoding — ShortcutMenuItemView doesn't (full
        // NSCoding support for a view holding a Selector + weak target isn't worth it for a
        // cosmetic row), so a naive `.copy()` here crashed instantly the moment a Dock right-click
        // needed to duplicate a Mute/Pause item (confirmed via crash log: fatalError inside
        // ShortcutMenuItemView.init(coder:)). Building a fresh menu by hand sidesteps NSCoding
        // entirely instead of trying to make the view archivable.
        guard let sourceItems = self.statusItem.menu?.items else { return nil }
        let dockMenu = NSMenu()
        for item in sourceItems {
            // System Usage doesn't belong in the Dock menu — it's a one-shot copy of whatever
            // text was last sampled for the status bar menu (menuWillOpen refreshes it live, but
            // the Dock menu has no equivalent hook), so it would just show stale CPU/Memory
            // numbers frozen at some earlier point rather than anything current.
            guard item !== systemUsageMenuItem else { continue }
            if let shared = item.view as? ShortcutMenuItemView {
                // No custom `.view` here — Apple's own "Views in Menu Items" guide documents that
                // menu item views aren't supported in the Dock menu at all (Dock.app renders this
                // menu out-of-process, and a custom NSView can't cross that boundary the way a
                // plain NSMenuItem can). The underlying NSMenuItem's own `.action` is always nil by
                // design (`ShortcutMenuItemView` handles clicks itself — see
                // `NSMenuItem.withShortcutHint`), so the real action/title come from the view
                // itself; `target` is always `self` at every real call site (every file that builds
                // one of these is an `AppDelegate` extension), so that's hardcoded here rather than
                // exposing the view's own private `target` just for this.
                let fresh = NSMenuItem(title: shared.currentTitle, action: shared.action, keyEquivalent: "")
                fresh.target = self
                dockMenu.addItem(fresh)
            } else if item.isSeparatorItem {
                // Skip a separator immediately following another separator (or opening the
                // menu) — dropping System Usage above would otherwise leave two back-to-back
                // separators with nothing between them.
                if dockMenu.items.last?.isSeparatorItem != false { continue }
                dockMenu.addItem(.separator())
            } else {
                let copy = NSMenuItem(title: item.title, action: item.action, keyEquivalent: item.keyEquivalent)
                copy.target = item.target
                copy.image = item.image
                // Never `copy.submenu = item.submenu` — an `NSMenu` can only have one `supermenu`
                // at a time, so handing the SAME live instance to a second `NSMenuItem` here threw
                // `NSInternalInconsistencyException` (`NSMenuItem.m:1563`) every single time this
                // ran, confirmed live via Console across multiple real app launches. The only
                // submenu-bearing item today is Recent Wallpapers, and `buildRecentWallpapersMenu()`
                // is already a pure factory (reads `wallpaperViewModel.recentWallpapers`, builds a
                // fresh `NSMenu`, no side effects) — calling it again here gives the Dock menu its
                // own independent, equally-fresh copy instead of stealing the status bar's.
                if item.hasSubmenu {
                    copy.submenu = buildRecentWallpapersMenu()
                }
                copy.isEnabled = item.isEnabled
                dockMenu.addItem(copy)
            }
        }
        // `dockMenu.items.removeLast()` mutates a copy of the array Swift hands back from the
        // getter, not the menu itself — the "Quit" item it was meant to drop was never actually
        // removed. `removeItem(at:)` operates on the real menu.
        if dockMenu.numberOfItems > 0 {
            dockMenu.removeItem(at: dockMenu.numberOfItems - 1)
        }
        return dockMenu
    }
    
// MARK: - delegate methods
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Disable App Nap for the whole app lifetime — see appNapActivity's doc comment. Held,
        // never ended, since a wallpaper needs to keep rendering/playing for as long as the app runs.
        // `.userInitiatedAllowingIdleSystemSleep`, not `.userInitiated` — see appNapActivity's doc
        // comment for why the stronger option was silently keeping the whole Mac from ever sleeping.
        appNapActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Continuous video wallpaper playback"
        )

        saveCurrentWallpaper()
        // Skip for video wallpapers, same as didCurrentWallpaperChange does — calling
        // setDesktopImageURL for a video creates a second, competing wallpaper choice that fights
        // AerialsInjector's own registration (root-caused earlier: the aerials extension launches
        // but decodes zero frames when this happens). This unconditional startup call was
        // reintroducing that exact bug on every launch.
        if wallpaperViewModel.currentWallpaper.project.type != "video" {
            let wallpaper = wallpaperViewModel.wallpaper(for: WallpaperViewModel.mainScreenId())
            // `setPlacehoderWallpaper` is a plain synchronous call (see its own doc comment) —
            // dispatched here, same as `didCurrentWallpaperChange`, so a slow `setDesktopImageURL`
            // IPC call doesn't stall app launch on the main thread.
            DesktopUpdates.applySwitch {
                AppDelegate.shared.setPlacehoderWallpaper(with: wallpaper)
            }
        } else {
            // Explicit, deterministic re-injection at launch for the video case — mirrors
            // `didCurrentWallpaperChange`'s own video branch. Confirmed live (2026-07-31) that
            // relying solely on that reactive path firing at launch (via
            // `GlobalSettingsService.didFinishLaunchingNotification`'s `$wallpapers` subscription,
            // which only re-syncs if its "fires immediately on subscribe" emission happens to land
            // after `wallpapers` is actually populated) isn't reliable enough on its own: after
            // quitting or an OS restart, a stale aerial registration from the *previous* session
            // was found left dangling in the Store, producing inconsistent stale/frozen/blank
            // wallpaper state per screen until something unrelated forced a resync. This call can
            // race the reactive path also firing at launch for the same wallpaper — that used to
            // mean two full `killall WallpaperAgent` restarts for one real "app started" event
            // (confirmed live 2026-08-31, `AerialsInjector.inject()` always restarts, it's not
            // actually cheap to call twice); `AerialsInjector.inject()` now debounces a same-URL
            // re-injection on its own, so this call staying here is safe regardless of whether the
            // reactive path also fires.
            // Main screen, not the selected one, like the reactive path. Whichever of the two
            // asks last replaces the other, so they have to mean the same wallpaper.
            let wallpaper = wallpaperViewModel.wallpaper(for: WallpaperViewModel.mainScreenId())
            PaletteExporter.export(for: wallpaper)
            DesktopUpdates.applySwitch {
                // Same ordering as `didCurrentWallpaperChange`'s video branch, and for the same
                // reason (see its own doc comment) — `inject()` first, including the WallpaperAgent
                // restart it always ends with, THEN `setPlacehoderWallpaper` so its
                // `setDesktopImageURL` call is the last thing that happens and isn't wiped out by
                // that restart.
                let videoURL = wallpaper.wallpaperDirectory.appending(path: wallpaper.project.file)
                AerialsInjector.shared.inject(videoURL: videoURL, name: wallpaper.project.title)
                LockScreenExtensionBridge.shared.publish(wallpaper: wallpaper)
                AppDelegate.shared.setPlacehoderWallpaper(with: wallpaper)
                WallpaperChangeHook.run(for: wallpaper)
            }
        }
        registerBundledClockFonts()
        LockScreenSync.shared.start()
        AerialsInjector.shared.resumeHealthMonitoringIfNeeded()
        CommandListener.shared.start()
        WallpaperLibraryWatcher.shared.start()

        // 显示桌面壁纸
        for (_, window) in self.wallpaperWindows {
            window.orderFront(nil)
        }
        // Clock windows are created reactively by GlobalSettingsService's settings subscription,
        // which fires immediately on subscribe with the current value — calling setClockWindows()
        // here too would create a second, orphaned set that never gets cleaned up.

        if globalSettingsViewModel.isFirstLaunch {
            // Before centering: building the interface can change the window's size.
            self.mainWindowController.installContentIfNeeded()
            self.mainWindowController.window.center()
            self.mainWindowController.window.makeKeyAndOrderFront(nil)
        }
    }
    
    func applicationDidResignActive(_ notification: Notification) {
        quickSwitcher.appDidResignActive()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        WWLog.playback.notice("applicationDidBecomeActive fired")
        NSApp.activate(ignoringOtherApps: true)
        ActiveInboxTransport.shared.start()
    }

    /// Shared by the unlock and system-wake observers registered in `applicationDidFinishLaunching`
    /// — both just mean "the network connection may have dropped, try reconnecting," and `start()`
    /// is already a no-op if the connection is still alive.
    @objc private func inboxTransportShouldReconnect() {
        ActiveInboxTransport.shared.start()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        WWLog.playback.notice("applicationShouldHandleReopen fired — hasVisibleWindows=\(flag), mainWindow.isVisible=\(self.mainWindowController.window.isVisible), settingsWindow.isVisible=\(self.settingsWindow.isVisible)")
        if !self.mainWindowController.window.isVisible && !settingsWindow.isVisible {
            // `openMainWindow()`, not a bare `makeKeyAndOrderFront` — that call alone doesn't
            // activate the app, so the window appeared but keyboard focus silently stayed on
            // whatever was frontmost before (Terminal, Finder, ...) until the user clicked inside
            // it. `openMainWindow()` already does both.
            WWLog.playback.notice("applicationShouldHandleReopen — calling openMainWindow()")
            openMainWindow()
        }

        return true
    }
    
    func applicationWillTerminate(_ notification: Notification) {
        // Flush GlobalSettingsService's and PlaylistViewModel's own saves synchronously — both now
        // debounce their disk write (see `settingsSaveCancellable`/`playlistSaveCancellable`) so a
        // slider drag doesn't hammer disk, which means a change made right before quit could still
        // be sitting in the debounce window otherwise.
        globalSettingsViewModel.save()
        playlistViewModel.save()

        // Backstop for every UserDefaults write in the app, not just GlobalSettingsService's own
        // (which already synchronizes on every save) — covers recent wallpapers, hidden MotionBgs
        // items, and anything else written to standard defaults elsewhere.
        UserDefaults.standard.synchronize()

        // Tear down the aerial registration BEFORE restoring the original desktop image below —
        // confirmed live (2026-07-31) that leaving it in place on quit left the Store/Index.plist
        // lock/idle slots pointing at a video with no Wallwright process left running to maintain
        // it (health-monitoring, WallpaperAgent prewarming), producing stale/frozen/blank wallpaper
        // state that varied per screen and got worse across a subsequent lock/unlock, until the
        // next full relaunch happened to resync things. Mirrors the exact cleanup
        // `didCurrentWallpaperChange`'s non-video branch already does when switching away from a
        // video wallpaper while the app keeps running — quitting deserves the same clean teardown.
        // Deliberately synchronous here (not dispatched to a background queue like most of
        // `AerialsInjector`'s other call sites): this needs to fully finish before the process
        // actually exits, which an async dispatch can't guarantee.
        AerialsInjector.shared.remove()
        LockScreenExtensionBridge.shared.remove()

        if let wallpaper = UserDefaults.standard.url(forKey: "OSWallpaper") {
            for screen in NSScreen.screens {
                try? NSWorkspace.shared.setDesktopImageURL(wallpaper, for: screen)
            }
        }
        
        let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        do {
            let filesURL = try FileManager.default.contentsOfDirectory(at: cacheDirectory,
                                                                       includingPropertiesForKeys: nil,
                                                                       options: .skipsHiddenFiles)
            for url in filesURL {
                if url.lastPathComponent.contains("staticWP") {
                    try FileManager.default.removeItem(at: url)
                }
            }
        } catch {
            WWLog.app.error("Failed to clear stale static-wallpaper cache files: \(error)")
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

// MARK: - misc methods
    @objc func openSettingsWindow() {
        NSApp.activate(ignoringOtherApps: true)
        // `.center()` used to run here unconditionally on every open — since `settingsWindow` is
        // the same long-lived `NSWindow` instance for the whole app session (just shown/hidden via
        // `close()`/`makeKeyAndOrderFront`, not recreated), that reset whatever position/size the
        // user had just left it at, even within the same session. Centering (only when there's
        // nothing saved to restore) now happens once, at creation, in `setSettingsWindow()`.
        self.settingsWindow.makeKeyAndOrderFront(nil)
    }
    
    @objc func openMainWindow() {
        WWLog.playback.notice("openMainWindow() called")
        self.mainWindowController.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    
// MARK: Set Settings Window
    func setSettingsWindow() {
        // `FreelyDraggableWindow`, not a plain `NSWindow` — see its own doc comment (MainWindow.swift):
        // same reasoning as the main library window, just applied here too so Settings isn't stuck
        // with AppKit's much tighter default `constrainFrameRect` while the main window isn't.
        self.settingsWindow = FreelyDraggableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 300),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        self.settingsWindow.title = "Settings"
        self.settingsWindow.isReleasedWhenClosed = false
        self.settingsWindow.toolbarStyle = .preference
        // Same real desktop vibrancy as the main library window — see `MainWindowController`'s and
        // `WindowGlassBackground`'s own comments for why both `isOpaque`/`backgroundColor` here AND
        // `SettingsView`'s own `WindowGlassBackground` layer are needed together.
        self.settingsWindow.isOpaque = false
        self.settingsWindow.backgroundColor = .clear
        // Unlike `MainWindowController` (which already calls `setFrameAutosaveName("MainWindow")`),
        // this window never registered a frame autosave name at all — its size/position was never
        // persisted across launches, and `openSettingsWindow()` used to force-`.center()` it back
        // to the default 480×300 on every single open, even within the same session. Restores a
        // previously-saved frame as part of this same call (per `setFrameAutosaveName`'s documented
        // behavior) and reports whether one existed; centering now only happens the very first
        // time, when there's nothing saved yet.
        let hadSavedFrame = self.settingsWindow.setFrameAutosaveName("SettingsWindow")
        if !hadSavedFrame {
            self.settingsWindow.center()
        }

        self.settingsWindow.delegate = self
        
        let toolbar = NSToolbar(identifier: "SettingsToolbar")
        toolbar.delegate = self
        
        toolbar.selectedItemIdentifier = SettingsToolbarIdentifiers.general
        
        self.settingsWindow.toolbar = toolbar
        self.settingsWindow.contentView = NSHostingView(rootView: SettingsView().environmentObject(self.globalSettingsViewModel))
    }
    
// MARK: Set Wallpaper Windows - One per screen
    func setWallpaperWindows() {
        for screen in NSScreen.screens {
            let screenId = WallpaperViewModel.screenId(for: screen)
            guard wallpaperViewModel.isScreenEnabled(screenId) else { continue }

            let window = WallpaperWindow()
            window.styleMask = [.borderless, .fullSizeContentView]
            window.level = NSWindow.Level(Int(CGWindowLevelForKey(.desktopWindow)))
            // `.fullScreenNone`, not `.fullScreenAuxiliary` (tried first, didn't help) — matches
            // `ClockOverlayWindow`'s already-established `collectionBehavior` in this exact
            // codebase, which explicitly opts OUT of fullscreen-Space participation. A genuinely
            // fullscreen app covers 100% of its own Space, so this window was never visible there
            // either way — `.canJoinAllSpaces` was still pulling it into that Space's WindowServer
            // bookkeeping for zero visual benefit, which is what made it a plausible vector for a
            // reported artifact (rectangular strip corruption across several unrelated windows at
            // once in Mission Control, right after this window gets abruptly destroyed/recreated).
            // No regression expected on exiting fullscreen: that returns focus to a normal desktop
            // Space, where this window is already present via `.canJoinAllSpaces` regardless —
            // nothing about the now-gone fullscreen Space's own wallpaper visibility was ever real.
            window.collectionBehavior = [.stationary, .canJoinAllSpaces, .fullScreenNone]
            window.isMovable = false
            // Never left at NSWindow's default background (a light system color) — anything the
            // player layer doesn't cover for even a moment (a frame swap, the brief gap before the
            // first frame decodes) showed through as a white border around the video. Black matches
            // StaticImageWallpaperView's own backstop, so video and image wallpapers look consistent.
            window.backgroundColor = .black
            window.isOpaque = true
            // NSWindow's default `hasShadow = true` was never overridden here — for a borderless,
            // desktop-level backdrop window this has no visual purpose, but the shadow itself still
            // rendered: a soft, LIGHTER gradient right along the window's own edges. Confirmed live
            // via screenshot: this is what showed up as a thin bright seam at the boundary between
            // two adjacent displays' wallpaper windows (and is the more likely real explanation for
            // the original border report too, not the AVPlayerView sizing/background fixes above).
            window.hasShadow = false
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.canHide = false
            window.canBecomeVisibleWithoutLogin = true
            window.isReleasedWhenClosed = false
            // Found via reference/macos-wallpaperengine (Paradox07127), a sibling macOS wallpaper
            // engine: its own wallpaper window explicitly disables macOS's window state-restoration
            // system. Without this, the OS can cache a snapshot of this window to restore after a
            // crash/relaunch — exactly the kind of stale cached window state that was a plausible
            // contributor to the rectangular-strip Mission Control artifact already fixed via the
            // alpha fade-in above. Zero downside: nothing about a wallpaper window should ever be
            // "restored" from a prior session's snapshot regardless.
            window.isRestorable = false
            window.ignoresMouseEvents = true
            // Starts fully transparent, faded in below — verified pattern from MirageWallpaper (a
            // sibling macOS wallpaper engine in the same `wallpaper-engine-mac` lineage, reference/
            // MirageWallpaper in this repo): its own wallpaper window starts at `alphaValue = 0` and
            // is only revealed once its render pipeline confirms real content is ready, specifically
            // to avoid ever presenting an in-flux window during creation. Two earlier attempts at
            // this app's own reported artifact (rectangular strip corruption in Mission Control,
            // right after this window is destroyed/recreated) — reordering `setFrame` after
            // `contentView`, then two different `collectionBehavior` fullscreen-Space flags — were
            // both unverified guesses that didn't help; this is copying a working pattern instead.
            window.alphaValue = 0
            window.contentView = NSHostingView(rootView:
                WallpaperView(viewModel: self.wallpaperViewModel, screenId: screenId)
            )
            window.setFrame(screen.frame, display: true)
            wallpaperWindows[screenId] = window
            // Waits for `VideoWallpaperViewModel`'s real first-decoded-frame signal (see its own
            // doc comment — an `AVPlayerItemVideoOutput`-based check, not a status flag) rather than
            // a fixed guessed delay: reveals as soon as there's genuinely something to show, and
            // still reveals a static-image wallpaper (which never posts this notification, having
            // no video pipeline) or a wallpaper whose first frame is unusually slow, via the 0.8s
            // fallback. Whichever fires first wins; `revealOnce` guards against both firing.
            var revealOnce: (() -> Void)?
            var readyObserver: NSObjectProtocol?
            revealOnce = { [weak window] in
                window?.animator().alphaValue = 1
                if let readyObserver { NotificationCenter.default.removeObserver(readyObserver) }
                revealOnce = nil
            }
            readyObserver = NotificationCenter.default.addObserver(
                forName: VideoWallpaperViewModel.didProduceFirstFrameNotification, object: nil, queue: .main
            ) { notification in
                guard notification.userInfo?["screenId"] as? String == screenId else { return }
                revealOnce?()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                revealOnce?()
            }
        }
    }

    /// Rebuild wallpaper windows without changing enabled state.
    func rebuildWallpaperWindows() {
        for (_, window) in wallpaperWindows { window.close() }
        wallpaperWindows.removeAll()
        setWallpaperWindows()
        for (_, window) in wallpaperWindows { window.orderFront(nil) }
    }

    /// Called when monitors connect/disconnect — auto-enables newly connected screens.
    /// `didChangeScreenParametersNotification` is documented to fire multiple times for a single
    /// real event (resolution change, dock/undock, sleep/wake with an external display attached —
    /// often several intermediate fires, sometimes with genuinely different intermediate signatures,
    /// as the OS settles on a final configuration). Rebuilding every wallpaper/clock window (tearing
    /// down and recreating every `AVPlayer`) on each spurious fire is wasted decode/GPU work and can
    /// cause a visible flicker. Debounced on top of the signature check below — the signature check
    /// alone only catches an exact-duplicate re-fire, not a burst of several different-but-transient
    /// configurations, so only whatever's still current after a short quiet period actually rebuilds.
    private var lastScreenConfigurationSignature: String?
    private var pendingScreensChangedWorkItem: DispatchWorkItem?

    @objc func screensChanged() {
        WWLog.playback.notice("screensChanged() notification received — debouncing 0.5s")
        pendingScreensChangedWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let signature = Self.screenConfigurationSignature()
            guard signature != self.lastScreenConfigurationSignature else {
                WWLog.playback.notice("screensChanged() — signature unchanged, skipping rebuild")
                return
            }
            self.lastScreenConfigurationSignature = signature

            let connectedIds = Set(NSScreen.screens.map { WallpaperViewModel.screenId(for: $0) })
            // Gated on `knownScreens`, not `enabledScreens` — a display the user explicitly
            // disabled stays disabled across a resolution change/sleep-wake/dock-undock, since
            // those all re-fire this for the SAME already-known screen ID. Only a genuinely new
            // (never-before-seen) display gets auto-enabled. See `knownScreens`' own doc comment.
            for id in connectedIds where !self.wallpaperViewModel.knownScreens.contains(id) {
                self.wallpaperViewModel.enabledScreens.insert(id)
                self.wallpaperViewModel.knownScreens.insert(id)
            }
            self.wallpaperViewModel.pruneOrphanedLegacyScreenIDs()
            // `selectedScreenId` drives which screen picking a wallpaper in the Library actually
            // targets (`WallpaperViewModel.nextCurrentWallpaper`'s `willSet`) — if the display it
            // was pointed at just disconnected, leaving it pointed at that now-gone ID meant every
            // subsequent Library click silently wrote to a phantom screen entry instead of the
            // display the user can actually see, with no visible sign anything was wrong.
            if !connectedIds.contains(self.wallpaperViewModel.selectedScreenId) {
                self.wallpaperViewModel.selectedScreenId = WallpaperViewModel.mainScreenId()
            }
            WWLog.playback.notice("screensChanged() — signature CHANGED, rebuilding wallpaper windows")
            self.rebuildWallpaperWindows()
            self.rebuildClockWindows()
        }
        pendingScreensChangedWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
    }

    private static func screenConfigurationSignature() -> String {
        NSScreen.screens
            .map { "\(WallpaperViewModel.screenId(for: $0))@\($0.frame.debugDescription)" }
            .sorted()
            .joined(separator: "|")
    }

    // MARK: Set Clock Overlay Windows — one per enabled screen, only when the setting is on
    /// `unseen` windows go on screen already transparent, for a fade to bring in.
    func setClockWindows(unseen: Bool = false) {
        builtClockLayout = ClockLayout(globalSettingsViewModel.settings)
        guard globalSettingsViewModel.settings.showClockOverlay else { return }
        for screen in NSScreen.screens {
            let screenId = WallpaperViewModel.screenId(for: screen)
            guard wallpaperViewModel.isScreenEnabled(screenId) else { continue }
            let window = ClockOverlayWindow(screen: screen)
            clockWindows[screenId] = window
            if unseen { window.alphaValue = 0 }
            window.orderFront(nil)
        }
    }

    func rebuildClockWindows() {
        // Done when the hold ends, so the new layout doesn't show ahead of the new wallpaper.
        if clockHold != nil {
            clockHold?.needsRebuild = true
            return
        }
        clockMorph?.stop(atEnd: true)
        clockMorph = nil
        for (_, window) in clockWindows { window.close() }
        clockWindows.removeAll()
        setClockWindows()
    }

    /// The settings that need new windows when they change. Everything else redraws in place.
    /// Position isn't one: it changes on every drag step, and the window has already moved.
    struct ClockLayout: Equatable {
        let isShown: Bool
        let isDraggable: Bool
        let format: GSClockFormat
        let sizes: [Double]

        init(_ settings: GlobalSettings) {
            isShown = settings.showClockOverlay
            isDraggable = settings.clockDraggable
            format = settings.clockDayFont
            sizes = [settings.clockDayFontSize, settings.clockDateFontSize, settings.clockTimeFontSize,
                     settings.clockSummitLineLength].map { Double($0) }
        }
    }

    private var builtClockLayout: ClockLayout?

    /// For the settings listener, which reports a change a moment late. By then the windows may
    /// already have been made with it, and making them again would cut a fade short.
    func rebuildClockWindowsIfLayoutChanged() {
        guard builtClockLayout != ClockLayout(globalSettingsViewModel.settings) else { return }
        rebuildClockWindows()
    }

    /// What decides how the clock looks and where it sits.
    private struct ClockLook: Equatable {
        let profile: GSWallpaperClockPreset
        let colors: [NSColor]
        let isHorizontal: Bool?

        init(_ settings: GlobalSettings) {
            profile = GSWallpaperClockPreset(from: settings)
            let gradient = settings.resolvedClockGradient
            colors = gradient.map { [$0.start, $0.end] } ?? []
            isHorizontal = gradient?.horizontal
        }
    }

    private struct ClockHold {
        let id: Int
        /// The wallpaper whose picture is waited for.
        let directory: URL
        let look: ClockLook
        let started = Date()
        var needsRebuild = false
        var isEnding = false
    }

    private var clockHold: ClockHold?
    private var clockMorph: ClockMorph?
    private var lastClockHoldId = 0

    /// The clock takes on a new wallpaper's look as soon as it's picked, but the picture takes a
    /// moment to load. Call before the new look is applied: the clock stays as it is until
    /// `releaseClockWindows`.
    func holdClockWindows(for directory: URL) {
        guard !clockWindows.isEmpty else { return }
        for window in clockWindows.values { (window.contentView as? ClockOverlayView)?.isHeld = true }
        lastClockHoldId += 1
        let id = lastClockHoldId
        // A switch during a hold keeps the look that's still on screen.
        clockHold = ClockHold(
            id: id, directory: directory, look: clockHold?.look ?? ClockLook(globalSettingsViewModel.settings),
            needsRebuild: clockHold?.needsRebuild ?? false
        )
        // In case no new picture ever reports in (an unreadable file, a disabled screen).
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard self?.clockHold?.id == id else { return }
            self?.releaseClockWindows(showing: directory)
        }
    }

    /// A wallpaper's picture is appearing. If it's the one waited for, the clock changes with it.
    /// Pictures and timers left over from earlier switches report in too, and must not end the
    /// wait for a later one.
    func releaseClockWindows(showing directory: URL) {
        guard let hold = clockHold, !hold.isEnding, hold.directory.isSameWallpaperDirectory(as: directory) else { return }
        clockHold?.isEnding = true
        // An image can be ready almost at once, ahead of the new wallpaper's colors, which
        // take a few milliseconds to read.
        let wait = max(0, 0.05 - Date().timeIntervalSince(hold.started))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard self?.clockHold?.id == hold.id else { return }
            self?.endClockHold()
        }
    }

    private func endClockHold() {
        guard let hold = clockHold else { return }
        clockHold = nil
        // Nothing to fade between: a fade would only make the same clock flicker.
        guard hold.needsRebuild || ClockLook(globalSettingsViewModel.settings) != hold.look else {
            for window in clockWindows.values { (window.contentView as? ClockOverlayView)?.isHeld = false }
            return
        }

        // Mid way through an earlier switch's fade: carry on from where things are now.
        clockMorph?.stop(atEnd: false)
        // The old windows stay held, so they keep the old look while they fade away.
        let outgoing = clockWindows
        clockWindows.removeAll()
        setClockWindows(unseen: true)
        let morph = ClockMorph(outgoing: outgoing, incoming: clockWindows, duration: VideoSwitchFade.duration)
        clockMorph = morph
        morph.start()
    }
    
    func windowWillClose(_ notification: Notification) {
        // Was `globalSettingsViewModel.reset()` — that reloads `settings` from disk, discarding
        // anything still sitting in the 300ms save debounce (see `settingsSaveCancellable`'s doc
        // comment). A real, easily-reachable bug: change a toggle/slider in Settings, then close
        // the window (⌘W or the red button) within 300ms, and the change silently reverted the
        // next time anything read `settings`. `save()` is the correct flush here — same pattern
        // `applicationWillTerminate` already uses for exactly this class of "don't lose a pending
        // debounced write" situation, just on window close instead of quit.
        globalSettingsViewModel.save()
    }
    
    func saveCurrentWallpaper() {
        // Both can legitimately be nil (no main screen during a display reconfiguration/sleep-wake
        // transition; no desktop image URL for some system wallpaper configurations e.g. a solid
        // color) — force-unwrapping either was a real, if rare, crash vector. Bailing out here just
        // skips this save; the next call (this runs periodically elsewhere) picks it up normally.
        guard let mainScreen = NSScreen.main,
              let osWallpaper = NSWorkspace.shared.desktopImageURL(for: mainScreen)
        else { return }
        var wallpaper: URL {
            if let wallpaper = UserDefaults.standard.url(forKey: "OSWallpaper") {
                if wallpaper != osWallpaper {
                    if !wallpaper.lastPathComponent.contains("staticWP") {
                        return wallpaper
                    }
                }
            }
            return osWallpaper
        }
        UserDefaults.standard.set(wallpaper, forKey: "OSWallpaper")
    }
    
    /// Guards the image branch below against redundant `setDesktopImageURL` calls — see its own
    /// comment for why that call is expensive. Keyed per-screen (by `WallpaperViewModel.screenId`)
    /// since each screen can carry its own independent image assignment. Not persisted: a fresh
    /// launch should always run it at least once per screen, since nothing guarantees the OS's own
    /// desktop picture still matches what we last set (a macOS update, a reset, another app changing
    /// it).
    ///
    /// `setPlacehoderWallpaper`'s "image" case deliberately runs on whatever thread each call site
    /// dispatches it from (see that case's own comment on why it isn't self-dispatched to main) —
    /// `didChangeAdjustMenuBarTint`/`didCurrentWallpaperChange` can both legitimately call in from a
    /// background `.utility` queue at nearly the same moment (confirmed live via crash report
    /// 2026-10-05: concurrent `Dictionary` mutation from two threads corrupted its storage and
    /// crashed with `doesNotRecognizeSelector` inside the subscript setter — a plain Swift
    /// `Dictionary` has no built-in thread safety). This lock protects only this dictionary's own
    /// read-check-write, not `setDesktopImageURL` itself, so it doesn't reintroduce the ordering bug
    /// the "no self-dispatch" comment already describes.
    private var lastPlaceholderImageURLs: [String: URL] = [:]
    private let lastPlaceholderImageURLsLock = NSLock()

    /// Alternates the video-frame placeholder between two fixed filenames (`staticWP_A.tiff`/
    /// `staticWP_B.tiff`) instead of always overwriting the exact same one — some of what samples
    /// this file for the menu bar's tint (see the `adjustMenuBarTint` machinery below) can treat an
    /// unchanged URL as "nothing to reload" even after its bytes were atomically rewritten. Only
    /// ever two files exist at a time either way, so this doesn't reintroduce the per-launch file
    /// leak the original fixed-filename choice was deliberately avoiding (see the comment where
    /// it's used).
    private var usePlaceholderFilenameA = true

    func setPlacehoderWallpaper(with wallpaper: WEWallpaper) {
        switch wallpaper.project.type {
        case "video":
            // `.appending(path:)`, not `.appending(component:)` — matches every other place this
            // exact directory+file join happens in this file (and the rest of the app).
            // `.appending(component:)` treats the whole string as one literal path component,
            // percent-escaping any `/` in it — a package whose `project.file` points into a
            // subfolder (real for some Wallpaper Engine packages, which don't all keep their media
            // flat) would produce a URL for a single file literally named e.g. "video%2Fscene.mp4",
            // which doesn't exist, silently failing to generate the desktop placeholder.
            let asset = AVURLAsset(url: wallpaper.wallpaperDirectory.appending(path: wallpaper.project.file))
            let imageGenerator = AVAssetImageGenerator(asset: asset)
            imageGenerator.appliesPreferredTrackTransform = true
            // Nothing downstream (Dock's menu-bar tint sampling, System Settings' wallpaper
            // thumbnail) needs more than this — uncapped, a 4K source produces a multi-ten-MB
            // uncompressed TIFF on every single wallpaper switch for zero visible benefit.
            imageGenerator.maximumSize = CGSize(width: 1920, height: 1080)

            // Blocks the calling thread until `setDesktopImageURL` below has actually been called —
            // every caller of this case already runs on a background queue (see this method's own
            // doc comment), so blocking here is safe, and `didCurrentWallpaperChange`'s video branch
            // needs this write to land and fully finish *before* it calls `AerialsInjector.inject()`
            // (see that call site's own comment for why the ordering matters: whichever of the two
            // writes to WallpaperAgent's Store plist happens last is the one that sticks).
            let semaphore = DispatchSemaphore(value: 0)
            let time = CMTimeMake(value: 1, timescale: 1) // 第一帧的时间
            imageGenerator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, cgImage, _, _, error in
                if let error = error {
                    WWLog.app.error("Failed to generate placeholder thumbnail frame: \(error)")
                    semaphore.signal()
                } else if let cgImage = cgImage {
                    // Build the TIFF data directly from the CGImage via NSBitmapImageRep, not by
                    // wrapping it in a zero-sized NSImage first and asking for .tiffRepresentation
                    // — that indirection was producing a corrupted (grayscale, partially mirrored)
                    // render, visible as the "hero" preview and "Your Photos" entry in System
                    // Settings' Wallpaper pane. AerialsInjector's own thumbnail generation uses
                    // this same direct NSBitmapImageRep path and has never shown this problem.
                    let rep = NSBitmapImageRep(cgImage: cgImage)
                    // LZW is lossless (unlike the corrupted-render regression this whole method's
                    // NSBitmapImageRep path was already written to avoid — see the comment above),
                    // just compressed — cuts the written file size substantially with no quality
                    // loss on top of the `maximumSize` cap above.
                    if let data = rep.representation(using: .tiff, properties: [.compressionMethod: NSBitmapImageRep.TIFFCompression.lzw.rawValue]) {
                        do {
                            // Alternates between two fixed filenames rather than always the same
                            // one — see `usePlaceholderFilenameA`'s own doc comment for why. Still
                            // bounded to exactly two files, never growing further: Swift's
                            // `.hashValue` is randomized per process launch, not stable, so hashing
                            // into the name here would leak a new file (and a new macOS "recently
                            // used wallpaper" entry) on every single app launch instead of reusing
                            // (at most) two.
                            self.usePlaceholderFilenameA.toggle()
                            let filename = self.usePlaceholderFilenameA ? "staticWP_A.tiff" : "staticWP_B.tiff"
                            let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: filename)
                            try data.write(to: url, options: .atomic)
                            // `generateCGImagesAsynchronously`'s completion handler runs on an
                            // arbitrary AVFoundation-internal queue, not necessarily main —
                            // `NSScreen.screens` and `setDesktopImageURL` are AppKit/Dock-IPC calls
                            // with no such guarantee. Unlike the "image" branch's deliberately
                            // synchronous `setDesktopImageURL` (see its own comment — that one stays
                            // put specifically to avoid racing a *different* call site's own async
                            // dispatch), this isn't about ordering against another caller; it's
                            // purely about not touching main-thread-affinity APIs from whatever
                            // background thread AVFoundation happens to call back on.
                            DispatchQueue.main.async {
                                for screen in NSScreen.screens {
                                    do {
                                        try NSWorkspace.shared.setDesktopImageURL(url, for: screen)
                                    } catch {
                                        WWLog.app.error("Failed to set placeholder desktop image for screen: \(error)")
                                    }
                                }
                                semaphore.signal()
                            }
                        } catch {
                            WWLog.app.error("Failed to write placeholder thumbnail to disk: \(error)")
                            semaphore.signal()
                        }
                    } else {
                        semaphore.signal()
                    }
                } else {
                    semaphore.signal()
                }
            }
            // See the semaphore's own doc comment just above: callers that need this write to have
            // actually landed before doing anything else (`didCurrentWallpaperChange`'s video
            // branch) rely on this method not returning until it has.
            semaphore.wait()
        case "image":
            // Already a directly-settable desktop picture — no frame-grab, no TIFF re-encode,
            // no intermediate cache file needed (unlike video, which has to be decoded into a
            // still first). `setDesktopImageURL` itself is a slow, synchronous IPC call to the
            // Dock/WallpaperAgent (confirmed live: blocked the main thread for 1-2s per switch) —
            // deliberately NOT dispatched to a background queue *here*, though: every call site
            // is responsible for its own dispatch (see `didCurrentWallpaperChange`), so this stays
            // a plain synchronous call and callers control exactly when it runs relative to
            // anything else that might also touch WallpaperAgent (e.g. AerialsInjector.remove()'s
            // restart) — self-dispatching here previously raced against that from a different call
            // site, since two independent `.async` calls to the same concurrent queue have no
            // ordering guarantee relative to each other.
            //
            // Every connected screen can carry its OWN wallpaper assignment (`wallpaperViewModel
            // .wallpapers`, keyed by stable screen ID — see its own doc comment), but `wallpaper`
            // here is a single `WEWallpaper` (whichever screen's change actually triggered this
            // call). `setDesktopImageURL` is the only place in the app that ever sets the OS-level
            // desktop picture — Wallwright's own rendering windows are what the user actually sees
            // day to day, but this backdrop is still what shows through in Mission Control, Stage
            // Manager, screen sharing, or anywhere else macOS reads the real Desktop choice
            // directly — so looping every screen and unconditionally pushing this one `wallpaper`'s
            // image onto all of them used to silently stomp whatever image any OTHER screen had
            // been individually assigned. Looking each screen's own current assignment up instead
            // (falling back to `wallpaper` only when that screen has no assignment of its own, e.g.
            // it was only just connected) keeps this in sync with the per-display config instead of
            // flattening it to whichever screen happened to change most recently. A screen whose own
            // assignment is a video is deliberately left untouched here rather than forced to a
            // static image — that type is `AerialsInjector`'s territory (see this function's
            // "video" branch above), and this app never registers more than one aerial at a time.
            for screen in NSScreen.screens {
                let screenId = WallpaperViewModel.screenId(for: screen)
                let screenWallpaper = AppDelegate.shared.wallpaperViewModel.wallpapers[screenId] ?? wallpaper
                guard screenWallpaper.project.type == "image" else { continue }
                let url = screenWallpaper.wallpaperDirectory.appending(path: screenWallpaper.project.file)
                lastPlaceholderImageURLsLock.lock()
                let alreadySet = url == lastPlaceholderImageURLs[screenId]
                lastPlaceholderImageURLsLock.unlock()
                guard !alreadySet else { continue }
                do {
                    try NSWorkspace.shared.setDesktopImageURL(url, for: screen)
                    lastPlaceholderImageURLsLock.lock()
                    lastPlaceholderImageURLs[screenId] = url
                    lastPlaceholderImageURLsLock.unlock()
                } catch {
                    WWLog.app.error("Failed to set static-image desktop wallpaper for screen: \(error)")
                }
            }
            // Reverted: registering this image as the system's "Idle" (screensaver) choice too,
            // via a `killall WallpaperAgent` restart on every real wallpaper switch. Confirmed live
            // (2026-08-07) that restart is disruptive enough on its own to read as a visible
            // freeze/hang when switching wallpapers, and the actual payoff (whether an idle-
            // triggered screensaver would even render the image correctly through
            // `WallpaperImageExtension.appex`) was never confirmed either way. Not a good trade —
            // manual lock already shows this wallpaper correctly by reading the Desktop choice.
        default:
            return
        }
    }
}

/// Non-interactive window that stays behind all other windows.
class WallpaperWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

enum SettingsToolbarIdentifiers {
    static let performance = NSToolbarItem.Identifier(rawValue: "performance")
    static let general = NSToolbarItem.Identifier(rawValue: "general")
    static let hotkeys = NSToolbarItem.Identifier(rawValue: "hotkeys")
    static let about = NSToolbarItem.Identifier(rawValue: "about")
}
