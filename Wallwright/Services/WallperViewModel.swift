//
//  WallperViewModel.swift
//  Wallwright
//
//  Unlike MotionBgs/MoeWalls (which fetch one listing page at a time from the server), Wallper's
//  whole catalog comes from one sitemap fetch — see WallperService's header comment. So this loads
//  the full index once, then category/search/pagination are all just cheap in-memory filtering
//  over `allItems`, no repeat network calls.
//

import Foundation

@MainActor
final class WallperViewModel: ObservableObject {
    enum DownloadState: Equatable {
        /// Its progress changes inside the object, without changing this state.
        case downloading(DownloadProgress)
        case importing
        case completed
        case failed(String)
    }

    @Published var allItems: [WallperItem] = []
    @Published var isLoadingIndex = false
    @Published var errorMessage: String?
    @Published var downloadState: [String: DownloadState] = [:]
    private var downloadTasks: [String: Task<Void, Never>] = [:]

    @Published var category: WallperCategory = .all
    /// The live text in the search field, updated on every keystroke.
    @Published var searchQuery = ""
    /// What's actually applied to `matchingItems` below, only ever set by `search()`/`clearSearch()`.
    /// Kept separate from `searchQuery` so typing doesn't filter the grid until Enter is pressed,
    /// matching every other browse source (MoeWalls, DesktopHut, AlphaCoders, MotionBgs, UhdPaper),
    /// all of which only search on submit. This one used to filter `matchingItems` straight off the
    /// live `searchQuery`, and its own `.onChange` called `search()` on every keystroke too, so it
    /// alone filtered as you typed while every other source required pressing Enter first.
    @Published private(set) var committedSearchQuery = ""
    @Published private(set) var hiddenItemIDs: Set<String>

    /// How many of the filtered results are currently revealed, "Load More" just raises this,
    /// no network call needed since `allItems` already has everything.
    @Published private var visibleCount = 60
    private static let pageSize = 60

    private let service = WallperService()
    private static let hiddenIDsKey = "WallperHiddenItemIDs"

    init() {
        let saved = UserDefaults.standard.array(forKey: Self.hiddenIDsKey) as? [String] ?? []
        hiddenItemIDs = Set(saved)
    }

    private var matchingItems: [WallperItem] {
        let query = committedSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allItems.filter { item in
            guard hiddenItemIDs.contains(item.id) == false else { return false }
            guard category == .all || item.category == category.rawValue else { return false }
            guard !query.isEmpty else { return true }
            return item.title.lowercased().contains(query)
        }
    }

    var visibleItems: [WallperItem] { Array(matchingItems.prefix(visibleCount)) }
    var hasMore: Bool { matchingItems.count > visibleCount }

    func loadInitialIfNeeded() {
        guard allItems.isEmpty, !isLoadingIndex else { return }
        Task { await loadIndex() }
    }

    func loadIndex() async {
        isLoadingIndex = true
        errorMessage = nil
        do {
            allItems = try await service.fetchIndex()
            markAlreadyDownloaded()
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoadingIndex = false
    }

    func setCategory(_ category: WallperCategory) {
        guard category != self.category else { return }
        self.category = category
        visibleCount = Self.pageSize
    }

    func search() {
        committedSearchQuery = searchQuery
        visibleCount = Self.pageSize
    }

    func clearSearch() {
        guard !searchQuery.isEmpty || !committedSearchQuery.isEmpty else { return }
        committedSearchQuery = ""
        searchQuery = ""
        visibleCount = Self.pageSize
    }

    func loadMore() {
        visibleCount += Self.pageSize
    }

    /// Not `private` — see `MotionBgsViewModel.markAlreadyDownloaded()`'s doc comment for why
    /// `ContentViewModel` needs to call this on every library change, not just load/search.
    func markAlreadyDownloaded() {
        // Reads the already-in-memory library instead of re-scanning disk — see
        // `MotionBgsViewModel.markAlreadyDownloaded()`'s identical fix and doc comment.
        let index = WallperService.existingLibraryIndex(wallpapers: AppDelegate.shared.contentViewModel.wallpapers)
        for item in allItems {
            let matches = index.sourceIds.contains(item.id) || index.titles.contains(item.title.lowercased())
            if matches {
                if downloadState[item.id] == nil { downloadState[item.id] = .completed }
            } else if downloadState[item.id] == .completed {
                downloadState[item.id] = nil
            }
        }
    }

    func hide(_ item: WallperItem) {
        hiddenItemIDs.insert(item.id)
        UserDefaults.standard.set(Array(hiddenItemIDs), forKey: Self.hiddenIDsKey)
    }

    func unhideAll() {
        hiddenItemIDs.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.hiddenIDsKey)
    }

    func download(item: WallperItem) {
        // Only checking `!= .completed` let a double-click (or a second click before the button's
        // own state has visibly updated) pass straight through while a download/import was already
        // in flight for the same item — two concurrent `Task`s downloading and importing the same
        // source into two separate destinations, racing each other's progress reporting.
        switch downloadState[item.id] {
        case .downloading, .importing: return
        default: break
        }
        let tracker = DownloadProgress()
        downloadState[item.id] = .downloading(tracker)
        downloadTasks[item.id] = Task {
            do {
                let localURL = try await service.downloadVideo(for: item) { progress in
                    Task { @MainActor in tracker.update(progress) }
                }
                // Stopped after the file had arrived.
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: localURL.deletingLastPathComponent())
                    return
                }
                downloadState[item.id] = .importing
                let success = await withCheckedContinuation { continuation in
                    VideoImporter.importVideoFile(
                        at: localURL,
                        title: item.title,
                        tags: [item.category],
                        sourceProvider: "wallper",
                        sourceId: item.id
                    ) { success in
                        continuation.resume(returning: success)
                    }
                }
                try? FileManager.default.removeItem(at: localURL.deletingLastPathComponent())
                downloadState[item.id] = success ? .completed : .failed("Import failed")
            } catch {
                // A stopped download's state is already cleared, and may belong to a new one.
                guard !Task.isCancelled else { return }
                downloadState[item.id] = .failed(error.localizedDescription)
            }
        }
    }

    /// The card's stop button. Once importing has begun there's nothing left to stop.
    func stopDownload(item: WallperItem) {
        guard case .downloading? = downloadState[item.id] else { return }
        downloadTasks.removeValue(forKey: item.id)?.cancel()
        downloadState[item.id] = nil
    }
}
