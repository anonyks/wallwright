//
//  DesktopHutViewModel.swift
//  Wallwright
//

import Foundation

@MainActor
final class DesktopHutViewModel: ObservableObject {
    enum DownloadState: Equatable {
        /// Its progress changes inside the object, without changing this state.
        case downloading(DownloadProgress)
        case importing
        case completed
        case failed(String)
    }

    @Published var category: DesktopHutCategory = .trending
    @Published var items: [DesktopHutItem] = []
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var downloadState: [String: DownloadState] = [:]
    private var downloadTasks: [String: Task<Void, Never>] = [:]

    @Published var searchQuery = ""
    @Published private(set) var isSearchActive = false
    @Published private(set) var hiddenItemIDs: Set<String>

    /// `items` with anything the user hid filtered out — what the grid should actually display.
    var visibleItems: [DesktopHutItem] { items.filter { !hiddenItemIDs.contains($0.id) } }

    private var currentPage = 1
    /// Guards against a stale response overwriting a newer one — see MotionBgsViewModel's
    /// identical property doc comment for the exact mechanism and trigger.
    private var loadGeneration = 0
    private let service = DesktopHutService()
    private static let hiddenIDsKey = "DesktopHutHiddenItemIDs"

    init() {
        let saved = UserDefaults.standard.array(forKey: Self.hiddenIDsKey) as? [String] ?? []
        hiddenItemIDs = Set(saved)
    }

    func loadCategory(_ category: DesktopHutCategory) {
        guard category != self.category || items.isEmpty || isSearchActive else { return }
        self.category = category
        isSearchActive = false
        searchQuery = ""
        currentPage = 1
        items = []
        Task { await load() }
    }

    func loadInitialIfNeeded() {
        guard items.isEmpty, !isLoading else { return }
        Task { await load() }
    }

    /// Runs a search — triggered on submit, not per-keystroke, so browsing doesn't hammer the site
    /// with a request per character typed.
    func search() {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        // Submitting an empty query used to silently no-op, leaving stale search results on
        // screen with no way back to normal browsing short of clicking the X button. Erasing the
        // text and pressing Enter should behave the same as clearing it.
        guard !query.isEmpty else {
            clearSearch()
            return
        }
        isSearchActive = true
        currentPage = 1
        items = []
        Task { await load() }
    }

    func clearSearch() {
        guard isSearchActive else { return }
        isSearchActive = false
        searchQuery = ""
        currentPage = 1
        items = []
        Task { await load() }
    }

    func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        errorMessage = nil
        do {
            let fetched = try await fetchCurrentPage()
            guard generation == loadGeneration else { return }
            items = fetched
            markAlreadyDownloaded()
            isLoading = false
        } catch {
            guard generation == loadGeneration else { return }
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    func loadNextPage() {
        guard !isLoading else { return }
        currentPage += 1
        loadGeneration += 1
        let generation = loadGeneration
        Task {
            isLoading = true
            do {
                let nextItems = try await fetchCurrentPage()
                guard generation == loadGeneration else { return }
                let existingIDs = Set(items.map(\.id))
                let newItems = nextItems.filter { !existingIDs.contains($0.id) }
                if newItems.isEmpty {
                    currentPage -= 1
                } else {
                    items.append(contentsOf: newItems)
                }
                markAlreadyDownloaded()
                isLoading = false
            } catch {
                guard generation == loadGeneration else { return }
                // Silently stop paginating on failure (e.g. past the last page) rather than
                // surfacing an error for what's often just "no more pages".
                currentPage -= 1
                isLoading = false
            }
        }
    }

    private func fetchCurrentPage() async throws -> [DesktopHutItem] {
        if isSearchActive {
            return try await service.searchItems(query: searchQuery, page: currentPage)
        }
        return try await service.fetchItems(category: category, page: currentPage)
    }

    /// Marks items already present in the library as `.completed` so the grid shows "Added"
    /// instead of "Download" for them, and `download(item:)` is never invoked for a duplicate.
    /// Not `private` — see `MotionBgsViewModel.markAlreadyDownloaded()`'s doc comment for why
    /// `ContentViewModel` needs to call this on every library change, not just load/search.
    func markAlreadyDownloaded() {
        // Reads the already-in-memory library instead of re-scanning disk — see
        // `MotionBgsViewModel.markAlreadyDownloaded()`'s identical fix and doc comment.
        let index = DesktopHutService.existingLibraryIndex(wallpapers: AppDelegate.shared.contentViewModel.wallpapers)
        for item in items {
            let matches = index.sourceIds.contains(item.id) || index.titles.contains(item.title.lowercased())
            if matches {
                if downloadState[item.id] == nil { downloadState[item.id] = .completed }
            } else if downloadState[item.id] == .completed {
                downloadState[item.id] = nil
            }
        }
    }

    /// Hides an item from the grid going forward — persisted locally, purely a display filter.
    func hide(_ item: DesktopHutItem) {
        hiddenItemIDs.insert(item.id)
        UserDefaults.standard.set(Array(hiddenItemIDs), forKey: Self.hiddenIDsKey)
    }

    func unhideAll() {
        hiddenItemIDs.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.hiddenIDsKey)
    }

    func download(item: DesktopHutItem) {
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
                let (localURL, tags) = try await service.downloadVideo(for: item) { progress in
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
                        tags: tags,
                        sourceProvider: "desktophut",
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
    func stopDownload(item: DesktopHutItem) {
        guard case .downloading? = downloadState[item.id] else { return }
        downloadTasks.removeValue(forKey: item.id)?.cancel()
        downloadState[item.id] = nil
    }
}
