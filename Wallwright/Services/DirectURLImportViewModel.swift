//
//  DirectURLImportViewModel.swift
//  Wallwright
//
//  Holds the Direct URL import popup's state outside the view itself, owned persistently on
//  ContentViewModel (same reasoning as YouTubeImportViewModel/SteamWorkshopImportViewModel) so
//  dismissing the popup mid-download doesn't lose progress — reopening it just re-shows whatever's
//  actually happening.
//

import Foundation

@MainActor
final class DirectURLImportViewModel: ObservableObject {
    @Published var urlString = ""
    @Published var isDownloading = false
    /// nil while the server didn't report a content length — the sheet shows an indeterminate
    /// spinner instead of a percentage that would otherwise just sit at 0%.
    @Published var downloadProgress: Double?
    @Published var downloadedFileURL: URL?
    @Published var errorMessage: String?
    private var downloadTask: Task<Void, Never>?

    func reset() {
        urlString = ""
        isDownloading = false
        downloadProgress = nil
        downloadedFileURL = nil
        errorMessage = nil
    }

    func startDownload() {
        // Same fix as `YouTubeImportViewModel.startDownload`'s identical guard: a fast double
        // trigger must not start two downloads.
        guard !isDownloading else { return }
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            errorMessage = DirectURLImportError.invalidURL.errorDescription
            return
        }
        errorMessage = nil
        isDownloading = true
        downloadProgress = 0
        downloadTask = Task {
            do {
                let file = try await DirectURLImporter.download(from: url) { progress in
                    Task { @MainActor in self.downloadProgress = progress }
                }
                // Stopped after the file had arrived.
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
                    return
                }
                downloadedFileURL = file
            } catch {
                // After a stop this state may belong to a new download.
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
            isDownloading = false
        }
    }

    /// Keeps the address, so it can be tried again.
    func stopDownload() {
        guard isDownloading else { return }
        downloadTask?.cancel()
        downloadTask = nil
        isDownloading = false
        downloadProgress = nil
    }
}
