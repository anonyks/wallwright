//
//  ContentViewModel.swift
//  Wallwright
//
//  Created by Haren on 2023/8/15.
//

import AVKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

class ContentViewModel: ObservableObject, DropDelegate {
    /// Refreshes `wallpapers` (the disk-backed cache — see its doc comment) whenever anything
    /// actually changes the wallpapers directory, instead of the grid re-scanning disk and
    /// re-decoding every project.json on every unrelated UI change (hover, search keystroke,
    /// icon-size slider, ...). See `VideoImporter.wallpaperLibraryDidChangeNotification`.
    private var cancellables = Set<AnyCancellable>()

    init() {
        NotificationCenter.default.publisher(for: VideoImporter.wallpaperLibraryDidChangeNotification)
            .receive(on: DispatchQueue.main)
            // Some call sites post this once per file in a loop (e.g. ImportPanels.swift's zip
            // import, one notification per selected zip) — without this, importing several files
            // at once triggers a full disk rescan (re-decoding every project.json) once per file
            // instead of once for the whole batch. Short enough that a single normal import still
            // feels instant; same debounce pattern already used for the Clock settings slider below.
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)

        // `searchText` itself stays undebounced — the TextField binds directly to it, so typing
        // feels instant. `debouncedSearchText` (what `searchedWallpapers` actually filters on) only
        // updates 300ms after typing settles — confirmed live (2026-08-31) that without this, every
        // single keystroke re-filtered the whole library (`wallpapers.filter` over every field of
        // every wallpaper) and re-rendered the entire grid, visibly stuttering while typing.
        $searchText
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] text in self?.debouncedSearchText = text }
            .store(in: &cancellables)

        // Re-evaluates every browse source's own "Added" marking whenever the library itself
        // changes — an import OR a delete. Without this, each source only ever checked once, at
        // whatever moment its own results first loaded: deleting a wallpaper afterward left its
        // browse-grid card stuck showing "Added" until that source's results were reloaded from
        // scratch (confirmed live 2026-10-16 across every source, Steam Workshop included). Hooked
        // directly to `$wallpapers` rather than `VideoImporter.wallpaperLibraryDidChangeNotification`
        // — this is the actual source of truth each source's own index is built from, so it can't
        // go stale relative to whatever triggered the change.
        //
        // Dispatched via `DispatchQueue.main.async`, NOT called inline — `$wallpapers.sink(...)`
        // delivers `@Published`'s CURRENT value synchronously the instant you subscribe (standard
        // Combine behavior, independent of `refresh()` below), so this fired immediately, inline,
        // as part of `ContentViewModel.init()` itself. That crashed hard on every launch: each
        // `markAlreadyDownloaded()` reads `AppDelegate.shared.contentViewModel.wallpapers`, and
        // `AppDelegate.shared` was still mid-construction at that exact point — `ContentViewModel()`
        // is created from inside `AppDelegate.init()`, itself still running inside the `dispatch_once`
        // that produces `AppDelegate.shared` in the first place. Re-entering that same `dispatch_once`
        // recursively isn't a deadlock, it's an immediate "BUG IN CLIENT OF LIBDISPATCH: trying to
        // lock recursively" crash (confirmed live via two real crash reports, 2026-10-16). Deferring
        // to the next run loop turn guarantees `AppDelegate.init()` has already returned — and
        // `AppDelegate.shared` is safe to touch — before this ever runs, on the very first firing and
        // every later one alike.
        $wallpapers
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.refreshBrowseSourceAddedMarks() }
            }
            .store(in: &cancellables)

        refresh()
    }

    private func refreshBrowseSourceAddedMarks() {
        motionBgsViewModel.markAlreadyDownloaded()
        alphaCodersViewModel.markAlreadyDownloaded()
        moeWallsViewModel.markAlreadyDownloaded()
        uhdPaperViewModel.markAlreadyDownloaded()
        desktopHutViewModel.markAlreadyDownloaded()
        wallperViewModel.markAlreadyDownloaded()
        steamWorkshopImportViewModel.markAlreadyDownloaded()
    }

    @AppStorage("SortingBy") var sortingBy: WEWallpaperSortingMethod = .name {
        didSet { recomputeAutoRefreshWallpapers() }
    }
    @AppStorage("SortingSequence") var sortingSequence: WEWallpaperSortingSequence = .increase {
        didSet { recomputeAutoRefreshWallpapers() }
    }

    /// Tags currently checked in the Filter sidebar — populated dynamically from whatever tags
    /// exist across the installed library, not a fixed set. Empty means no filter (show everything).
    @Published var selectedTagFilters: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "SelectedTagFilters") ?? []) {
        didSet {
            UserDefaults.standard.set(Array(selectedTagFilters), forKey: "SelectedTagFilters")
            recomputeAutoRefreshWallpapers()
        }
    }

    /// When true, only wallpapers with `project.hasAudio == true` show in the grid.
    @Published var audioOnlyFilter: Bool = UserDefaults.standard.bool(forKey: "AudioOnlyFilter") {
        didSet {
            UserDefaults.standard.set(audioOnlyFilter, forKey: "AudioOnlyFilter")
            recomputeAutoRefreshWallpapers()
        }
    }

    /// When true, only wallpapers with `project.type == "image"` show in the grid — the static
    /// counterpart to `audioOnlyFilter`, same idea, opposite media kind.
    @Published var staticOnlyFilter: Bool = UserDefaults.standard.bool(forKey: "StaticOnlyFilter") {
        didSet {
            UserDefaults.standard.set(staticOnlyFilter, forKey: "StaticOnlyFilter")
            recomputeAutoRefreshWallpapers()
        }
    }

    /// The one color band picked in the Filter sidebar, or nil for any color.
    @Published var colorFilter: ColorBand? = UserDefaults.standard.string(forKey: "ColorFilter").flatMap(ColorBand.init) {
        didSet {
            UserDefaults.standard.set(colorFilter?.rawValue, forKey: "ColorFilter")
            recomputeAutoRefreshWallpapers()
        }
    }

    /// Each wallpaper's color bands, keyed by `WEWallpaper.id`. Only worked out once the Filter
    /// sidebar or a saved color filter needs them — see `updateColorBands`.
    @Published private(set) var colorBands: [String: Set<ColorBand>] = [:] {
        didSet { recomputeAutoRefreshWallpapers() }
    }
    private var colorBandCache: [String: (modified: Date?, bands: Set<ColorBand>)] = [:]
    private var wantsColorBands = false
    private static let colorBandQueue = DispatchQueue(label: "Wallwright.ColorBands", qos: .utility)

    /// Classifies, off the main thread, any preview that's new or has changed since last time.
    func updateColorBands() {
        wantsColorBands = true
        let wallpapers = self.wallpapers
        let cache = colorBandCache
        Self.colorBandQueue.async { [weak self] in
            var next: [String: (modified: Date?, bands: Set<ColorBand>)] = [:]
            for wallpaper in wallpapers {
                let url = wallpaper.wallpaperDirectory.appending(path: wallpaper.project.preview)
                let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
                if let cached = cache[wallpaper.id], cached.modified == modified {
                    next[wallpaper.id] = cached
                } else {
                    next[wallpaper.id] = (modified, ColorBand.bands(ofImageAt: url) ?? [])
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.colorBandCache = next
                let bands = next.mapValues(\.bands)
                if bands != self.colorBands { self.colorBands = bands }
            }
        }
    }

    /// The bands worth offering: those some wallpaper has, plus the selected one so it can
    /// always be turned off.
    var availableColorBands: [ColorBand] {
        let present = colorBands.values.reduce(into: Set<ColorBand>()) { $0.formUnion($1) }
        return ColorBand.allCases.filter { present.contains($0) || $0 == colorFilter }
    }

    @Published var topTabBarSelection: Int = 0

    @AppStorage("FilterReveal") var isFilterReveal = false
    @AppStorage("SelectedIndex") var selectedIndex = 0
    
    @AppStorage("ExplorerIconSize") var explorerIconSize: Double = 200
    
    @Published var isDisplaySettingsReveal = false
    @Published var isClockSettingsReveal = false
    @Published var isPlaylistSettingsReveal = false
    /// Which wallpaper `EditWallpaperSheet` is showing — reuses `hoveredWallpaper` (already the
    /// "which item is this destructive/edit action about" slot used by the Remove confirmation
    /// below) rather than adding a second near-identical property.
    @Published var isEditWallpaperReveal = false
    @Published var isYouTubeImportReveal = false
    /// Set right before dismissing the YouTube sheet, consumed in `ContentView`'s `onDismiss` for
    /// that sheet — enqueuing straight after `isYouTubeImportReveal = false` (rather than waiting
    /// for the dismiss to actually finish) races SwiftUI's own sheet-dismiss animation on macOS:
    /// presenting the review sheet while the YouTube one is still animating out silently no-ops,
    /// so `pendingImports` ends up populated but nothing ever appears on screen to commit it.
    @Published var pendingYouTubeDownload: URL?
    @Published var isSteamWorkshopImportReveal = false
    /// Same hand-off pattern as `pendingYouTubeDownload` — set right before dismissing the Steam
    /// sheet, consumed in `ContentView`'s `onDismiss` for that sheet, to sidestep the same
    /// sequential-sheet-presentation race.
    @Published var pendingSteamWorkshopDownload: SteamWorkshopResult?
    @Published var isDirectURLImportReveal = false
    /// Same hand-off pattern as `pendingYouTubeDownload`.
    @Published var pendingDirectURLDownload: URL?
    @Published var importAlertPresented = false

    /// ⌘K quick-switcher — jump to any source/action or fuzzy-find a library wallpaper without
    /// leaving the keyboard. Pure UI over data already in memory (`wallpapers`, the fixed nav
    /// list), no I/O of its own.
    @Published var isCommandPaletteReveal = false {
        didSet {
            guard oldValue, !isCommandPaletteReveal else { return }
            // Later: closing the search can close the window it's drawn in.
            DispatchQueue.main.async {
                guard !AppDelegate.shared.contentViewModel.isCommandPaletteReveal else { return }
                AppDelegate.shared.quickSwitcher.searchDidClose()
            }
        }
    }

    /// A brief, optimistic "Applied" confirmation after picking a wallpaper — the grid's own accent
    /// ring already confirms this, but only if that card happens to still be on screen. Fires at
    /// the moment the user's pick is registered (not from inside the actual apply pipeline), so
    /// this stays pure UI feedback with zero risk to wallpaper-setting behavior itself.
    @Published var toastMessage: String?
    private var toastDismissTask: Task<Void, Never>?

    /// Animation is applied at the call site (`ContentView`), not baked in here — a view model has
    /// no `\.accessibilityReduceMotion` to check, and the call site already owns that decision for
    /// every other transition in this app.
    func showToast(_ message: String) {
        toastDismissTask?.cancel()
        toastMessage = message
        toastDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }

    @Published var imageScaleIndex: Int = -1
    
    /// Loaded from disk explicitly via `refresh()` — scanning the wallpapers directory and
    /// decoding every project.json is real I/O that shouldn't happen just because e.g. hover
    /// state changed. `refresh()` is called once at startup and again whenever
    /// `VideoImporter.wallpaperLibraryDidChangeNotification` fires (posted by every code path
    /// that actually adds/removes/edits a wallpaper on disk).
    @Published var wallpapers = [WEWallpaper]() {
        // Recomputes `availableTags` only when `wallpapers` itself actually changes, not on every
        // access — see that property's own doc comment for why a plain computed property there was
        // real, wasted churn.
        didSet {
            availableTags = Set(wallpapers.compactMap(\.project.tags).flatMap { $0 }).sorted()
            if wantsColorBands || colorFilter != nil { updateColorBands() }
            recomputeAutoRefreshWallpapers()
        }
    }


    @Published var hoveredWallpaper: WEWallpaper?
    
    @Published var isRemoveConfirming = false

    @Published var selectedWallpapers = Set<URL>()
    @Published var isBatchRemoveConfirming = false

    @Published var searchText = ""
    /// What `searchedWallpapers` actually filters on — see `init`'s debounce pipeline.
    @Published private var debouncedSearchText = "" {
        didSet { recomputeAutoRefreshWallpapers() }
    }

    /// The last text typed into any *browse source's* search bar (AlphaCoders, MoeWalls, etc — not
    /// the library search above) — carried over so switching from one source to another pre-fills
    /// its search bar with the same text instead of starting blank. Deliberately just the typed
    /// text, not a live/shared search: each source still only actually searches when its own
    /// `search()` runs, so switching tabs never fires a request on your behalf, it just saves you
    /// retyping the same query if you want to run it again on the new source.
    @Published var lastBrowseSearchText = ""

    
    var importAlertError: WPImportError? = nil

    /// Owned here rather than as a `@StateObject` inside `MotionBgsView` — that view is
    /// conditionally removed from the hierarchy by the top-tab `switch`, so a `@StateObject`
    /// there gets torn down and recreated every time you leave and come back to the MotionBgs
    /// tab, orphaning any in-flight download's UI state (the download itself keeps running in
    /// the background, but the next attempt at the same item then collides with it on write).
    /// `ContentViewModel` lives for the whole app session, so this survives tab switches.
    let motionBgsViewModel = MotionBgsViewModel()

    /// Same reasoning as `motionBgsViewModel` above.
    let moeWallsViewModel = MoeWallsViewModel()

    /// Same reasoning as `motionBgsViewModel` above — owned here, not as local `@State` on the
    /// import sheet views, so dismissing the popup mid-download (now possible; see
    /// `isYouTubeImportReveal`/`isSteamWorkshopImportReveal`'s presentation in ContentView) doesn't
    /// destroy the in-flight progress. Reopening the popup just re-shows whatever's still running.
    let youTubeImportViewModel = YouTubeImportViewModel()
    let steamWorkshopImportViewModel = SteamWorkshopImportViewModel()
    let directURLImportViewModel = DirectURLImportViewModel()
    let wallperViewModel = WallperViewModel()
    let desktopHutViewModel = DesktopHutViewModel()
    let uhdPaperViewModel = UhdPaperViewModel()
    let alphaCodersViewModel = AlphaCodersViewModel()

    /// The `topTabBarSelection` tag of whichever source currently has an active download, if any —
    /// lets each Sources button jump straight back to it instead of re-showing its picker. `nil`
    /// when nothing is downloading anywhere. Checked in this fixed priority order purely so the
    /// result is deterministic if more than one source happens to be downloading at once.
    var activeDownloadSourceTag: Int? {
        if alphaCodersViewModel.downloadState.values.contains(where: Self.isActiveDownload) { return 6 }
        if uhdPaperViewModel.downloadState.values.contains(where: Self.isActiveDownload) { return 5 }
        if desktopHutViewModel.downloadState.values.contains(where: Self.isActiveDownload) { return 4 }
        if wallperViewModel.downloadState.values.contains(where: Self.isActiveDownload) { return 3 }
        if moeWallsViewModel.downloadState.values.contains(where: Self.isActiveDownload) { return 2 }
        if motionBgsViewModel.downloadState.values.contains(where: Self.isActiveDownload) { return 1 }
        return nil
    }

    private static func isActiveDownload(_ state: AlphaCodersViewModel.DownloadState) -> Bool {
        switch state {
        case .downloading, .importing: return true
        case .completed, .failed: return false
        }
    }

    private static func isActiveDownload(_ state: UhdPaperViewModel.DownloadState) -> Bool {
        switch state {
        case .downloading, .importing: return true
        case .completed, .failed: return false
        }
    }

    private static func isActiveDownload(_ state: DesktopHutViewModel.DownloadState) -> Bool {
        switch state {
        case .downloading, .importing: return true
        case .completed, .failed: return false
        }
    }

    private static func isActiveDownload(_ state: WallperViewModel.DownloadState) -> Bool {
        switch state {
        case .downloading, .importing: return true
        case .completed, .failed: return false
        }
    }

    private static func isActiveDownload(_ state: MoeWallsViewModel.DownloadState) -> Bool {
        switch state {
        case .downloading, .importing: return true
        case .completed, .failed: return false
        }
    }

    private static func isActiveDownload(_ state: MotionBgsViewModel.DownloadState) -> Bool {
        switch state {
        case .downloading, .importing: return true
        case .completed, .failed: return false
        }
    }

    /// Manual video imports (Open Wallpaper panel, drag-and-drop) awaiting review — the sheet
    /// shows `pendingImports.first`, letting the user fix the filename-derived title and add tags
    /// before anything is actually written into the wallpapers directory. Queued rather than
    /// imported one at a time so multi-file selections/drops still get reviewed individually.
    @Published var pendingImports: [PendingVideoImport] = []

    /// Set while `prepareImport` is converting a video that wasn't natively playable — lets the
    /// UI show real feedback instead of appearing to hang for however long that conversion takes.
    @Published var isImporting = false

    func enqueueImports(_ urls: [URL]) async {
        isImporting = true
        defer { isImporting = false }
        for url in urls {
            do {
                let pending = try await VideoImporter.prepareImport(at: url)
                pendingImports.append(pending)
            } catch {
                // Surfaced per-file rather than silently dropped — a silently-dropped import
                // (thumbnail generation failing on an incompatible codec with no error shown)
                // was exactly the bug behind the earlier YouTube-import "nothing happens" issue.
                alertImportModal(which: WPImportError(
                    errorDescription: "Couldn't Import \(url.lastPathComponent)",
                    failureReason: error.localizedDescription,
                    helpAnchor: "",
                    recoverySuggestion: ""
                ))
            }
        }
    }

    /// `VideoTranscoder`/`DirectURLImporter` write their output into a per-import scratch
    /// directory under `NSTemporaryDirectory()` — neither `commitImport` (which only *reads* that
    /// file to copy it into the wallpapers directory) nor the skip path ever cleaned it up
    /// afterward, so every transcoded/downloaded import left its scratch copy sitting in `/tmp`
    /// indefinitely (confirmed live: a natively-compatible import's `sourceURL` just points at the
    /// user's own original file, which this must NOT touch — hence the temp-directory prefix
    /// check, not an unconditional delete). Removes the whole per-import scratch folder, not just
    /// the one file, since each import gets its own uniquely-named directory.
    ///
    /// Not private: the YouTube/Direct URL import sheets download into this same scratch-directory
    /// pattern (see `DirectURLImporter`/`YtDlpService`) before a `PendingImport` even exists, so
    /// their Cancel buttons need to reach this directly too — same leak, just one step earlier.
    func cleanupScratchSource(_ url: URL) {
        guard url.path.hasPrefix(FileManager.default.temporaryDirectory.path) else { return }
        let scratchDir = url.deletingLastPathComponent()
        // Every current producer of these URLs (VideoTranscoder/DirectURLImporter/YtDlpService)
        // places its output one level inside its own per-operation UUID directory, never directly
        // in bare `/tmp` — but this is a general-purpose utility other callers reach into directly
        // (see doc comment above), and getting this wrong doesn't just leak, it deletes every other
        // app's temp files system-wide. Refusing to ever target the temp directory root itself
        // costs nothing for any legitimate caller and removes that failure mode entirely.
        guard scratchDir.standardizedFileURL.path != FileManager.default.temporaryDirectory.standardizedFileURL.path else { return }
        try? FileManager.default.removeItem(at: scratchDir)
    }

    func commitCurrentImport(title: String, tags: [String]) {
        guard !pendingImports.isEmpty else { return }
        var pending = pendingImports.removeFirst()
        pending.title = title
        pending.tags = tags
        // Commit reads `pending.sourceURL` (to copy it into the wallpapers directory) — clean up
        // only after that read is done, whether it succeeded or not, never before.
        let committed = VideoImporter.commitImport(pending)
        cleanupScratchSource(pending.sourceURL)
        if !committed {
            alertImportModal(which: .unknown)
        }
    }

    /// Steam Workshop downloads (and any other pre-formed package import) awaiting review — mirrors
    /// `pendingImports` but for `PendingPackageImport`, since those commit via `PackageImporter`
    /// (a folder copy + project.json rewrite) rather than `VideoImporter`'s bare-file wrap.
    @Published var pendingPackageImports: [PendingPackageImport] = [] {
        // Remembered so that a Steam download still waiting here when the app quits is offered
        // again at the next launch, not removed (see `SteamWorkshopLeftovers`).
        didSet { SteamWorkshopLeftovers.rememberAwaitingReview(pendingPackageImports) }
    }

    /// At launch: Steam downloads that were waiting for review when the app last quit. Added all
    /// at once, so the remembered list stays whole until they're back. One that can no longer be
    /// imported is left out, and removed at the next launch.
    @MainActor
    func offerForReviewAgain(_ folders: [URL]) async {
        var restored: [PendingPackageImport] = []
        for folder in folders {
            do {
                let pending = try await PackageImporter.preparePending(
                    at: folder, sourceId: folder.lastPathComponent, sourceProvider: "steamworkshop")
                restored.append(pending)
            } catch {
                WWLog.importing.error("Steam Workshop download \(folder.lastPathComponent, privacy: .public) can't be offered again: \(error.localizedDescription, privacy: .public)")
            }
        }
        guard !restored.isEmpty else {
            if !folders.isEmpty { SteamWorkshopLeftovers.rememberAwaitingReview(pendingPackageImports) }
            return
        }
        pendingPackageImports += restored
        WWLog.importing.notice("Offered \(restored.count) Steam Workshop downloads for review again")
    }

    func enqueuePackageImport(directory: URL, project: WEProject, sourceId: String?) async {
        do {
            let pending = try await PackageImporter.preparePending(project: project, directory: directory, sourceId: sourceId, sourceProvider: "steamworkshop")
            pendingPackageImports.append(pending)
        } catch {
            alertImportModal(which: WPImportError(
                errorDescription: "Couldn't Import \(project.title)",
                failureReason: error.localizedDescription,
                helpAnchor: "",
                recoverySuggestion: ""
            ))
        }
    }

    /// Package folders dropped straight onto the library window (e.g. an already-unpacked
    /// Wallpaper Engine/Steam Workshop folder from Finder) — routes through the same
    /// `PackageImporter` pipeline as Steam Workshop downloads instead of a raw filesystem copy, so
    /// dropped packages get the same codec-compatibility transcode, metadata probing, and title
    /// sanitization every other package import already gets. `sourceProvider: nil` — unlike a Steam
    /// Workshop download, this didn't come from any tracked source, so it's not attributed to one.
    func enqueuePackageImport(directory: URL) async {
        do {
            let pending = try await PackageImporter.preparePending(at: directory)
            pendingPackageImports.append(pending)
        } catch {
            alertImportModal(which: WPImportError(
                errorDescription: "Couldn't Import \(directory.lastPathComponent)",
                failureReason: error.localizedDescription,
                helpAnchor: "",
                recoverySuggestion: ""
            ))
        }
    }

    /// `selectedSceneArtIndex`: which of `pending.sceneArtCandidates` the review sheet's picker
    /// had selected, when there was more than one to choose between — ignored (and harmless at its
    /// default) for every non-scene import, and for a scene with 0 or 1 candidates.
    @MainActor
    func commitCurrentPackageImport(title: String, tags: [String], selectedSceneArtIndex: Int = 0) async {
        guard !pendingPackageImports.isEmpty else { return }
        var pending = pendingPackageImports.removeFirst()
        pending.title = title
        pending.tags = tags
        pending.selectedSceneArtIndex = selectedSceneArtIndex
        // A Steam Workshop download (steamcmd's cache, `~/Library/Application Support/Steam/
        // steamapps/workshop/content/431960/<id>/`) is removed once imported: the library has its
        // own full copy, and keeping both doubled every item on disk (confirmed live 2026-10-10).
        // It used to be removed when the import failed too, so trying again meant downloading it
        // all again.
        do {
            try await PackageImporter.importAndRelease(pending)
        } catch {
            alertImportModal(which: .notImported([PackageImporter.failureLine(pending.title, error)]))
        }
    }

    func skipCurrentPackageImport() {
        guard !pendingPackageImports.isEmpty else { return }
        let pending = pendingPackageImports.removeFirst()
        // Same reasoning and the same "steamworkshop" scoping as `commitCurrentPackageImport`'s own
        // cleanup above (see `PackageImporter.releaseDownload`): skipping a Steam Workshop download means the user explicitly declined it,
        // so there's no reason left to keep its full download in steamcmd's own cache (previously
        // the single largest storage leak in the app, since every Workshop item is a full video
        // wallpaper and this path did nothing). This was unconditional before 2026-10-10, which was
        // a real, separate bug: skipping a manually dragged-in folder deleted the user's own
        // original file from wherever they dragged it from (Desktop, Downloads, anywhere) — found
        // while fixing the Steam-cache cleanup above, not something that was ever safe.
        PackageImporter.releaseDownload(of: pending)
    }

    func skipCurrentImport() {
        guard !pendingImports.isEmpty else { return }
        cleanupScratchSource(pendingImports.removeFirst().sourceURL)
    }

    /// Manual image imports (Open Wallpaper panel, drag-and-drop) awaiting review — mirrors
    /// `pendingImports`/`enqueueImports`/`commitCurrentImport`/`skipCurrentImport` exactly, just
    /// backed by `ImageImporter`/`PendingImageImport` instead of `VideoImporter`.
    @Published var pendingImageImports: [PendingImageImport] = []

    func enqueueImageImports(_ urls: [URL]) async {
        for url in urls {
            do {
                // Off the main actor — `prepareImport`'s decode is already efficient (see
                // ThumbnailDownsampler's own doc comment, confirmed via `vmmap`: decode-at-size,
                // never a full-resolution bitmap), but it's still real synchronous CPU work, and
                // this function runs on `@MainActor` with no `await` before this call — so
                // whatever time it does take blocks the main thread regardless of how memory-
                // efficient the decode itself is. Same fix as `RetryingAsyncImage`'s remote
                // thumbnail decode elsewhere this session.
                let pending = try await Task.detached(priority: .userInitiated) {
                    try ImageImporter.prepareImport(at: url)
                }.value
                pendingImageImports.append(pending)
            } catch {
                alertImportModal(which: WPImportError(
                    errorDescription: "Couldn't Import \(url.lastPathComponent)",
                    failureReason: error.localizedDescription,
                    helpAnchor: "",
                    recoverySuggestion: ""
                ))
            }
        }
    }

    func commitCurrentImageImport(title: String, tags: [String]) {
        guard !pendingImageImports.isEmpty else { return }
        var pending = pendingImageImports.removeFirst()
        pending.title = title
        pending.tags = tags
        let committed = ImageImporter.commitImport(pending)
        cleanupScratchSource(pending.sourceURL)
        if !committed {
            alertImportModal(which: .unknown)
        }
    }

    func skipCurrentImageImport() {
        guard !pendingImageImports.isEmpty else { return }
        cleanupScratchSource(pendingImageImports.removeFirst().sourceURL)
    }

    private var urls: [URL] {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: FileManager.default.wallpapersDirectory,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        ) else {
            return []
        }
        return contents
    }
    
    private var searchedWallpapers: [WEWallpaper] {
        wallpapers.filter { wallpaper in
            let project = wallpaper.project
            let searchText = debouncedSearchText.lowercased()

            guard !searchText.isEmpty else { return true }
            
            guard !project.title.lowercased().contains(searchText) else { return true }
            
            guard !project.type.lowercased().contains(searchText) else { return true }
            
            if let description = project.description?.lowercased() {
                guard !description.contains(searchText) else { return true }
            }
            
            if let tags = project.tags {
                // `contains(where:)`, not `allSatisfy` — this must match if ANY tag contains the
                // search text. `allSatisfy` required EVERY tag to match (failing a search like
                // "cyberpunk" against `["cyberpunk", "city", "rain"]`, since "city"/"rain" don't
                // contain it), and is vacuously `true` for an empty tag array, which made every
                // untagged wallpaper match every search query regardless of relevance.
                guard !tags.contains(where: { $0.lowercased().contains(searchText) })
                else { return true }
            }
            
            if let workshopid = project.workshopid {
                guard !workshopid.rawValue.contains(searchText) else { return true }
            }
            
            guard !wallpaper.wallpaperDirectory.lastPathComponent
                .lowercased()
                .contains(searchText) else { return true }
            
            return false
        }
    }
    
    /// Every unique tag currently used by an installed wallpaper, sorted for stable display order.
    /// Kept in sync by `wallpapers`'s own `didSet` above rather than recomputed on every access —
    /// `FilterResults` reads this twice per render (an empty check, then a `ForEach`), and a
    /// `@ObservedObject` re-renders its observer on ANY `@Published` change on the whole object,
    /// not just ones the view actually reads — a plain computed property here re-ran this
    /// Set-and-sort on every search keystroke, sort change, or filter toggle, none of which change
    /// what tags exist.
    private(set) var availableTags: [String] = []

    private var filteredWallpapers: [WEWallpaper] {
        searchedWallpapers.filter { wallpaper in
            if audioOnlyFilter, wallpaper.project.hasAudio != true { return false }
            if staticOnlyFilter, wallpaper.project.type.lowercased() != "image" { return false }
            // Not classified yet (only briefly, at launch or just after an import): leave it in.
            if let colorFilter, let bands = colorBands[wallpaper.id], !bands.contains(colorFilter) { return false }
            guard !selectedTagFilters.isEmpty else { return true }
            guard let tags = wallpaper.project.tags else { return false }
            return !Set(tags).isDisjoint(with: selectedTagFilters)
        }
    }
    
    /// Sorting by file size or estimated impact used to call `wallpaperSize`/
    /// `WallpaperImpactEstimator.estimate` fresh from inside the `sorted(by:)` comparator itself —
    /// meaning every one of a sort's O(n log n) comparisons recomputed both sides from scratch, up
    /// to several hundred calls for a modest-sized library. `wallpaperSize` falls back to a live
    /// recursive directory walk for any wallpaper imported before `packageSizeBytes` existed (see
    /// `refresh()`'s backfill below) — confirmed live (2026-08-04) this is exactly what made
    /// switching back to the Installed tab (which re-evaluates this computed property from
    /// scratch every time, since the tab switch tears down and recreates the whole view) take
    /// 3-5 seconds with "Estimated Impact" as the active sort. Precomputing each wallpaper's
    /// expensive value exactly once before sorting — the standard decorate/sort/undecorate
    /// pattern — turns that into O(n) calls regardless of comparator cost.
    private var sortedWallpapers: [WEWallpaper] {
        // Pinned wallpapers float to the top regardless of the chosen sort, same convention as
        // pinned chats/notes/tabs elsewhere. `sorted(by:)` is stable (Swift 5+), so this only
        // reorders pinned-vs-unpinned; everything within each group keeps whatever order the
        // switch below already gave it.
        return sortedByChosenCriteria.sorted { $0.isPinned && !$1.isPinned }
    }

    private var sortedByChosenCriteria: [WEWallpaper] {
        let items = filteredWallpapers
        // Every case here used to compare via `if a <= b, increase { return false }` / `if a >= b,
        // decrease { return false }` — not a valid strict-weak-ordering predicate, and one that
        // happens to invert both directions: traced through by hand (e.g. "Apple"/"Zebra" under
        // `.increase`), `.increase` — labeled "Ascending" in ExplorerTopBar's own tooltip —
        // actually sorted Z-to-A, largest-first, and newest-first, while `.decrease` ("Descending")
        // produced the reverse. Every sort option in the app was backwards. Replaced with plain
        // `<`/`>` comparisons — a real strict-weak ordering, and impossible to accidentally invert
        // the same way. `.name` also switches to `localizedStandardCompare`, matching Finder's
        // natural sort (was raw Unicode-ordinal `<=`, which put "Wallpaper 10" before "Wallpaper 2"
        // and every uppercase letter before every lowercase one).
        switch sortingBy {
        case .name:
            return items.sorted {
                let order = $0.project.title.localizedStandardCompare($1.project.title)
                return sortingSequence == .increase ? order == .orderedAscending : order == .orderedDescending
            }
        case .fileSize:
            // `uniquingKeysWith:`, not `uniqueKeysWithValues:` — `wallpaperDirectory` should be
            // unique per `refresh()`'s single-pass directory scan, but a raw-URL key is cheap
            // insurance against a hard crash if that assumption ever breaks; either value is fine
            // to keep since a true duplicate means the same wallpaper anyway.
            let sizes = Dictionary(items.map { ($0.wallpaperDirectory, $0.wallpaperSize) }, uniquingKeysWith: { first, _ in first })
            return items.sorted {
                let lhs = sizes[$0.wallpaperDirectory] ?? 0
                let rhs = sizes[$1.wallpaperDirectory] ?? 0
                return sortingSequence == .increase ? lhs < rhs : lhs > rhs
            }
        case .estimatedImpact:
            let impacts = Dictionary(items.map {
                ($0.wallpaperDirectory, WallpaperImpactEstimator.estimate(for: $0).rawValue)
            }, uniquingKeysWith: { first, _ in first })
            return items.sorted {
                let lhs = impacts[$0.wallpaperDirectory] ?? 0
                let rhs = impacts[$1.wallpaperDirectory] ?? 0
                return sortingSequence == .increase ? lhs < rhs : lhs > rhs
            }
        case .recentlyAdded:
            // Same decorate/sort/undecorate reasoning as `.fileSize`/`.estimatedImpact` above —
            // `WEWallpaper.dateAdded` allocates a fresh `ISO8601DateFormatter` per access (itself a
            // real cost — `ISO8601DateFormatter` construction carries genuine ICU locale/calendar
            // setup) and falls back to a synchronous `resourceValues` filesystem call for wallpapers
            // imported before the field existed. Comparing it directly inside the comparator re-paid
            // both costs on every one of a sort's O(n log n) comparisons instead of once per item.
            let dates = Dictionary(items.map { ($0.wallpaperDirectory, $0.dateAdded ?? .distantPast) }, uniquingKeysWith: { first, _ in first })
            return items.sorted {
                let lhs = dates[$0.wallpaperDirectory] ?? .distantPast
                let rhs = dates[$1.wallpaperDirectory] ?? .distantPast
                return sortingSequence == .increase ? lhs < rhs : lhs > rhs
            }
        }
    }
    
    /// Provide wallpapers information for UI, filtered by FilterResults — no pagination.
    /// `WallpaperExplorer`'s grid is a plain `LazyVGrid`, which only instantiates views for cells
    /// actually on screen, so slicing the list into numbered pages bought nothing but a numbered-
    /// page-button UI that isn't how any native macOS library browser (Photos, Music, Finder)
    /// presents a local collection — continuous scrolling through the full filtered/sorted list.
    ///
    /// A cached stored value, not a plain computed property — `WallpaperExplorer`/`ExplorerItem`
    /// read this via `@ObservedObject viewModel: ContentViewModel`, which re-renders on ANY
    /// `@Published` change on the whole object (same reasoning as `ExplorerItem`'s own doc comment
    /// on why it dropped `@ObservedObject` for `WallpaperViewModel`). This object has several
    /// `@Published` fields that mutate far more often than the library's actual contents do —
    /// `searchText` every keystroke, `toastMessage` twice per wallpaper pick, `selectedWallpapers`,
    /// `hoveredWallpaper`, and the various sheet-reveal flags — none of which should re-run the
    /// filter/sort pipeline over the whole library. Recomputed only by the `didSet` on each real
    /// input (`wallpapers`, `debouncedSearchText`, the tag/audio/static filters, `sortingBy`/
    /// `sortingSequence`), same pattern already established for `availableTags` above.
    public private(set) var autoRefreshWallpapers: [WEWallpaper] = []

    private func recomputeAutoRefreshWallpapers() {
        autoRefreshWallpapers = sortedWallpapers
    }

    /// Total wallpapers matching the current search/filters — independent of pagination, so it
    /// doesn't flicker between page sizes while the underlying matched set stays the same.
    var visibleWallpaperCount: Int { filteredWallpapers.count }
    
    func toggleSelection(for wallpaper: WEWallpaper) {
        let url = wallpaper.wallpaperDirectory
        if selectedWallpapers.contains(url) {
            selectedWallpapers.remove(url)
        } else {
            selectedWallpapers.insert(url)
        }
    }

    func clearSelection() {
        selectedWallpapers.removeAll()
    }

    func isSelected(_ wallpaper: WEWallpaper) -> Bool {
        selectedWallpapers.contains(wallpaper.wallpaperDirectory)
    }

    func selectedWallpaperItems() -> [WEWallpaper] {
        autoRefreshWallpapers.filter { selectedWallpapers.contains($0.wallpaperDirectory) }
    }

    func alertImportModal(which error: WPImportError) {
        self.importAlertError = error
        self.importAlertPresented = true
    }
    
    func dropUpdated(info: DropInfo) -> DropProposal? {
        let proposal = DropProposal(operation: .copy)
        return proposal
    }

    func performDrop(info: DropInfo) -> Bool {
        let itemProviders = info.itemProviders(for: [UTType.fileURL])
        guard !itemProviders.isEmpty else {
            alertImportModal(which: .unknown)
            return false
        }
        // Was `.first` — silently dropping every file past the first one in a multi-file Finder
        // drag, with zero feedback that anything was skipped. Confirmed live: dragging 5 videos
        // onto the grid imported exactly 1. `NSItemProvider.loadItem` is completion-handler based
        // with no guaranteed callback thread, so each one is wrapped into async/await here and the
        // whole batch gathered before any of it runs, rather than trying to fire N independent
        // completion handlers that each individually touch `self`.
        Task { @MainActor [weak self] in
            await self?.handleDroppedItemProviders(itemProviders)
        }
        return true
    }

    private static func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: url)
            }
        }
    }

    /// The batch half of `performDrop` — gathers every dropped item provider's URL first, then
    /// routes each by type. Directories and zips are still imported one at a time (each is its own
    /// self-contained package), but video/image files are collected into one array apiece and
    /// handed to `enqueueImports`/`enqueueImageImports` as a single batch, the same review-queue
    /// path a multi-select Finder "Open With" already uses.
    private func handleDroppedItemProviders(_ itemProviders: [NSItemProvider]) async {
        var urls: [URL] = []
        for provider in itemProviders {
            guard let url = await Self.loadFileURL(from: provider) else { continue }
            urls.append(url)
        }
        guard !urls.isEmpty else {
            alertImportModal(which: .unknown)
            return
        }

        var videoURLs: [URL] = []
        var imageURLs: [URL] = []

        for url in urls {
            guard let wallpaper = try? FileWrapper(url: url) else {
                alertImportModal(which: .unknown)
                continue
            }

            if wallpaper.isDirectory {
                guard wallpaper.fileWrappers?["project.json"] != nil else {
                    alertImportModal(which: .doesNotContainWallpaper)
                    continue
                }
                // Was a raw `FileManager.copyItem` straight to `uniqueWallpaperDestination` — unlike
                // every other package import (Steam Workshop, MoeWalls/MotionBgs/Wallper packages),
                // that bypassed `PackageImporter` entirely: no `VideoTranscoder.ensureCompatible`
                // check (a dropped folder with a VP9/AV1/MKV video — fine on Windows, none of it
                // decodable by AVFoundation — imported "successfully" into an unplayable black
                // wallpaper), no metadata probing, and it named the directory from the source
                // folder's own name (often a generic numeric Workshop ID) instead of reading and
                // sanitizing `project.json`'s actual title. Routing through the same
                // `enqueuePackageImport` pending-review queue Steam Workshop downloads already use
                // fixes all three at once.
                await enqueuePackageImport(directory: url)
            } else if wallpaper.isRegularFile, url.pathExtension.lowercased() == "zip" {
                // Off-main — `ZipImporter.importZip` shells out to `ditto` and blocks on
                // `waitUntilExit()`, which can take a long time for a large archive. Running that
                // on the main thread froze the whole app (unresponsive window, no way to cancel)
                // for as long as extraction took.
                let result = await Task.detached(priority: .userInitiated) { await ZipImporter.importZip(at: url) }.value
                if !result.failures.isEmpty {
                    alertImportModal(which: .notImported(result.failures))
                } else if result.imported == 0 {
                    alertImportModal(which: .doesNotContainWallpaper)
                }
            } else if wallpaper.isRegularFile, VideoImporter.importableExtensions.contains(url.pathExtension.lowercased()) {
                videoURLs.append(url)
            } else if wallpaper.isRegularFile, ImageImporter.importableExtensions.contains(url.pathExtension.lowercased()) {
                imageURLs.append(url)
            }
        }

        if !videoURLs.isEmpty {
            await enqueueImports(videoURLs)
        }
        if !imageURLs.isEmpty {
            await enqueueImageImports(imageURLs)
        }
    }
    
    /// Re-scans the wallpapers directory and re-decodes every project.json — the one place that
    /// actually touches disk. Call this (or let `VideoImporter.wallpaperLibraryDidChangeNotification`
    /// trigger it) after anything that adds/removes/edits a wallpaper; everything else
    /// (search/filter/sort) reads the cached `wallpapers` array and stays cheap.
    ///
    /// The actual scan/decode runs off-main — confirmed live (2026-08-31) this was blocking the
    /// main thread on every delete/trash/edit (everyday library actions, not just app launch),
    /// since it re-reads and re-decodes `project.json` for the WHOLE library synchronously, plus a
    /// recursive directory-size walk and a disk write for any wallpaper still missing
    /// `packageSizeBytes`. Every call site already treats this as fire-and-forget (nothing reads
    /// `wallpapers` in the same call stack right after calling this), so hopping to a background
    /// queue and back is safe.
    /// Updates a single entry in `wallpapers` in place from an already-known-correct in-memory
    /// value — used by title/tag edits (`WallpaperPreview`, `EditWallpaperSheet`) instead of a
    /// full `refresh()`. Those edits update `wallpaper.project` directly (no disk round-trip
    /// needed to know the new value), then separately dispatch the actual `project.json` write to
    /// a background queue for durability. Calling `refresh()` there raced that write: its
    /// background directory scan could reach this exact file before the edit's own write landed,
    /// reading back the pre-edit content and silently reverting the just-made edit — confirmed via
    /// code trace (2026-09-02), not yet hit live, but a real, reachable race, not hypothetical.
    /// This avoids the disk read entirely, so there's nothing left to race.
    public func updateWallpaperInPlace(_ wallpaper: WEWallpaper) {
        guard let index = wallpapers.firstIndex(where: { $0.wallpaperDirectory.isSameWallpaperDirectory(as: wallpaper.wallpaperDirectory) }) else { return }
        wallpapers[index] = wallpaper
    }

    /// Toggles the right-click "Pin"/"Unpin" option.
    public func togglePinned(_ wallpaper: WEWallpaper) {
        var updated = wallpaper
        updated.project.isPinned = !wallpaper.isPinned
        saveEdit(updated)
    }

    /// Gives one wallpaper its own Video Fit. Nil goes back to the General setting.
    func setVideoFit(_ fit: GSVideoFit?, for wallpaper: WEWallpaper) {
        guard wallpaper.project.videoFitOverride != fit else { return }
        var updated = wallpaper
        updated.project.videoFit = fit?.rawValue
        saveEdit(updated)
    }

    /// Serial, so two quick edits reach the disk in the order they were made.
    private static let projectWriteQueue = DispatchQueue(label: "com.wallwright.ProjectWrite", qos: .utility)

    /// Same pattern as `EditWallpaperSheet`'s `updateProject`: update in memory with no disk
    /// round-trip, then persist `project.json` in the background.
    private func saveEdit(_ updated: WEWallpaper) {
        updateWallpaperInPlace(updated)
        // The per-screen assignments are separate copies that aren't rescanned from disk.
        // Without updating them, the pipe's "pin" command kept reading the same stale copy and
        // writing the same flipped value (confirmed live 2026-10-03).
        AppDelegate.shared.wallpaperViewModel.replaceCopies(of: updated)
        let destination = updated.wallpaperDirectory.appending(path: "project.json")
        let project = updated.project
        Self.projectWriteQueue.async {
            guard let data = try? JSONEncoder().encode(project) else { return }
            try? data.write(to: destination, options: .atomic)
        }
    }

    public func refresh() {
        let urls = self.urls
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var repaired: [WEWallpaper] = []
            let scanned = urls.compactMap { url -> WEWallpaper? in
                guard let data = try? Data(contentsOf: url.appending(path: "project.json")),
                      var project = try? JSONDecoder().decode(WEProject.self, from: data)
                else {
                    return WEWallpaper(using: .invalid, where: url)
                }
                // Only video/image are supported for rendering — a folder of some other type that
                // ended up here some other way than the app's own import paths (all of which
                // already reject unsupported types) would otherwise show up in the grid with a
                // normal-looking thumbnail and then render blank the moment it's selected.
                // Excluding it here instead of importing it broken.
                guard project.isSupportedType else { return nil }
                // Wallpapers imported before `packageSizeBytes` existed fall back, every time
                // `wallpaperSize` is read, to a live recursive directory walk — cheap once, but
                // confirmed live (2026-08-04) that repeating it inside a sort comparator (fixed
                // separately in `sortedWallpapers`) made switching tabs take several seconds.
                // Backfilling it here, the one place this class already touches disk on every
                // library load, means it only ever needs to happen once per wallpaper, same
                // pattern as `VideoImporter.backfillMetadataIfNeeded`.
                if project.packageSizeBytes == nil,
                   let sizeBytes = try? url.directoryTotalAllocatedSize(includingSubfolders: true) {
                    project.packageSizeBytes = Int64(sizeBytes)
                    if let updatedData = try? JSONEncoder().encode(project) {
                        try? updatedData.write(to: url.appending(path: "project.json"), options: .atomic)
                    }
                }
                if let updated = ImageImporter.replaceFullSizePreview(of: project, in: url) {
                    project = updated
                    repaired.append(WEWallpaper(using: updated, where: url))
                }
                return WEWallpaper(using: project, where: url)
            }
            DispatchQueue.main.async {
                self?.wallpapers = scanned
                // Screens and Recent Wallpapers keep their own copies, which a later edit
                // would otherwise save with the old preview.
                for wallpaper in repaired {
                    AppDelegate.shared.wallpaperViewModel.replaceCopies(of: wallpaper)
                }
            }
        }
    }
    
    /// Provide a filter reset to default function, usually being used to show all wallpapers without filtered
    public func reset() {
        self.selectedTagFilters = []
        self.audioOnlyFilter = false
        self.staticOnlyFilter = false
        self.colorFilter = nil
    }
}
