//
//  YouTubeImportViewModel.swift
//  Wallwright
//
//  Holds the YouTube import sheet's state outside the view itself — it used to live as `@State`
//  directly on YouTubeImportSheet, which meant closing the sheet destroyed it, and the underlying
//  download (a plain `Task`, not a `.task`-bound one) kept running invisibly with no way to see
//  progress again. Owned persistently on ContentViewModel (like motionBgsViewModel) so dismissing
//  the popup and reopening it just re-shows whatever's actually happening.
//

import Foundation

@MainActor
final class YouTubeImportViewModel: ObservableObject {
    @Published var urlString = ""
    @Published var isFetchingInfo = false
    @Published var videoInfo: YtDlpVideoInfo?
    @Published var includeAudio = true
    @Published var trimEnabled = false
    @Published var trimStart: Double = 0
    @Published var trimEnd: Double = 0
    @Published var isDownloading = false
    @Published var downloadProgress: Double = 0
    @Published var isTranscoding = false
    @Published var downloadResult: YtDlpDownloadResult?
    @Published var errorMessage: String?
    private var downloadTask: Task<Void, Never>?
    /// Which download progress is listened to: reports already on their way from a stopped one
    /// are not.
    private var currentDownload: UUID?
    /// Stands in for yt-dlp in tests.
    private let executable: String?

    init(executable: String? = nil) {
        self.executable = executable
    }

    func reset() {
        urlString = ""
        isFetchingInfo = false
        videoInfo = nil
        includeAudio = true
        trimEnabled = false
        trimStart = 0
        trimEnd = 0
        isDownloading = false
        downloadProgress = 0
        isTranscoding = false
        downloadResult = nil
        errorMessage = nil
    }

    func fetchInfo() async {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        errorMessage = nil
        videoInfo = nil
        isFetchingInfo = true
        defer { isFetchingInfo = false }
        do {
            let info = try await YtDlpService.fetchInfo(url: trimmed)
            videoInfo = info
            trimStart = 0
            trimEnd = info.duration
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func startDownload() {
        // A fast double trigger (double-click, Return held down) must not start two downloads.
        guard !isDownloading else { return }
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        errorMessage = nil
        isDownloading = true
        downloadProgress = 0
        isTranscoding = false
        let id = UUID()
        currentDownload = id
        let includeAudio = includeAudio
        let start = trimEnabled ? trimStart : nil
        let end = trimEnabled ? trimEnd : nil
        downloadTask = Task {
            do {
                let result = try await YtDlpService.download(
                    url: trimmed, includeAudio: includeAudio, start: start, end: end, executable: executable,
                    onProgress: { progress in
                        guard self.currentDownload == id else { return }
                        self.downloadProgress = progress
                    },
                    onTranscodingStart: {
                        guard self.currentDownload == id else { return }
                        self.isTranscoding = true
                    }
                )
                // Stopped after the file was ready.
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: result.fileURL.deletingLastPathComponent())
                    return
                }
                downloadResult = result
            } catch {
                // After a stop this state may belong to a new download.
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
            isDownloading = false
            isTranscoding = false
        }
    }

    /// Keeps the address and the chosen options, so it can be tried again.
    func stopDownload() {
        guard isDownloading else { return }
        downloadTask?.cancel()
        downloadTask = nil
        currentDownload = nil
        isDownloading = false
        isTranscoding = false
        downloadProgress = 0
    }
}
