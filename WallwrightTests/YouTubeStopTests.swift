//
//  YouTubeStopTests.swift
//  WallwrightTests
//

import XCTest
@testable import Wallwright

/// Stand-in scripts play yt-dlp and ffmpeg. Like yt-dlp, which runs ffmpeg, a script runs the
/// program doing the work as its child.
@MainActor
final class YouTubeStopTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "YouTubeStopTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        for pid in workerPids() { kill(pid, SIGKILL) }
        for directory in downloadFolders() { try? FileManager.default.removeItem(atPath: directory) }
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private var pidFile: URL { folder.appending(path: "pids") }
    private var folderFile: URL { folder.appending(path: "folders") }

    private func script(_ body: String) throws -> String {
        let url = folder.appending(path: "stand-in-\(UUID().uuidString).sh")
        try "#!/bin/bash\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    /// A yt-dlp that starts a part file where it was told to download, then works on.
    private func downloader(ignoresQuit: Bool = false) throws -> String {
        let ignore = ignoresQuit ? "trap '' TERM; " : ""
        return try script("""
        while [ $# -gt 0 ]; do if [ "$1" = "-o" ]; then out=$(dirname "$2"); fi; shift; done
        echo "$out" >> '\(folderFile.path)'
        /bin/bash -c "\(ignore)touch '$out/video.mp4.part'; echo \\$\\$ >> '\(pidFile.path)'; echo '[download]  10.0% of 1MiB'; exec /bin/sleep 60"
        status=$?
        exit $status
        """)
    }

    /// An ffmpeg that starts writing its output, the last argument, then works on.
    private func converter() throws -> String {
        try script("""
        for last; do :; done
        /bin/bash -c "touch '$last'; echo \\$\\$ >> '\(pidFile.path)'; exec /bin/sleep 60"
        status=$?
        exit $status
        """)
    }

    private func lines(of file: URL) -> [String] {
        ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func workerPids() -> [pid_t] { lines(of: pidFile).compactMap { pid_t($0) } }
    private func downloadFolders() -> [String] { lines(of: folderFile) }
    private func isRunning(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }
    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    private func wait(for what: String, seconds: Double = 15, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func download(_ executable: String) -> Task<YtDlpDownloadResult, Error> {
        Task {
            try await YtDlpService.download(
                url: "https://example.invalid/video", includeAudio: false, start: nil, end: nil,
                executable: executable, onProgress: { _ in })
        }
    }

    private func assertStopped<T>(_ task: Task<T, Error>, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await task.value
            XCTFail("It finished", file: file, line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)", file: file, line: line)
        }
    }

    func testStoppingEndsTheDownloadAndRemovesWhatItWrote() async throws {
        let task = download(try downloader())
        try await wait(for: "the download to start") { workerPids().count == 1 }
        let began = Date()

        task.cancel()

        await assertStopped(task)
        XCTAssertLessThan(Date().timeIntervalSince(began), 4)
        XCTAssertFalse(isRunning(workerPids()[0]))
        XCTAssertFalse(exists(downloadFolders()[0]))
    }

    func testAStoppedDownloadIsNotTriedAgain() async throws {
        let task = download(try downloader())
        try await wait(for: "the download to start") { workerPids().count == 1 }

        task.cancel()
        await assertStopped(task)

        XCTAssertEqual(downloadFolders().count, 1)
    }

    func testAFailedDownloadIsStillTriedAgain() async throws {
        let failing = try script("echo run >> '\(folder.appending(path: "runs").path)'; exit 1")
        do {
            _ = try await download(failing).value
            XCTFail("It failed both times")
        } catch {
            XCTAssertTrue(error is YtDlpError, "\(error)")
        }
        XCTAssertEqual(lines(of: folder.appending(path: "runs")).count, 2)
    }

    func testAProgramThatIgnoresTheRequestIsMadeToQuitBeforeItsFilesAreRemoved() async throws {
        let task = download(try downloader(ignoresQuit: true))
        try await wait(for: "the download to start") { workerPids().count == 1 }

        task.cancel()

        await assertStopped(task)
        XCTAssertFalse(isRunning(workerPids()[0]))
        XCTAssertFalse(exists(downloadFolders()[0]))
    }

    func testStoppingAConversionEndsItAndRemovesTheHalfMadeFile() async throws {
        let ffmpeg = try converter()
        let source = folder.appending(path: "video.webm")
        let task = Task {
            try await VideoTranscoder.convert(
                source, reencode: true, outputDirectory: nil, deleteSourceOnSuccess: true, executable: ffmpeg)
        }
        let output = folder.appending(path: "video-h264.mp4").path
        try await wait(for: "the conversion to start") { workerPids().count == 1 }
        XCTAssertTrue(exists(output))

        task.cancel()

        await assertStopped(task)
        XCTAssertFalse(isRunning(workerPids()[0]))
        XCTAssertFalse(exists(output))
    }

    func testAConversionStoppedBeforeItStartsNeverRuns() async throws {
        let ffmpeg = try converter()
        let source = folder.appending(path: "video.webm")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await VideoTranscoder.convert(
                source, reencode: true, outputDirectory: nil, deleteSourceOnSuccess: true, executable: ffmpeg)
        }

        await assertStopped(task)

        XCTAssertEqual(workerPids(), [])
    }

    func testStoppingTheImportPanelKeepsTheAddressAndOptions() async throws {
        let model = YouTubeImportViewModel(executable: try downloader())
        model.urlString = "https://example.invalid/video"
        model.includeAudio = false
        model.startDownload()
        try await wait(for: "progress to show") { model.downloadProgress > 0 }

        model.stopDownload()

        XCTAssertFalse(model.isDownloading)
        XCTAssertEqual(model.downloadProgress, 0)
        try await wait(for: "the worker to end") { !isRunning(workerPids()[0]) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(model.urlString, "https://example.invalid/video")
        XCTAssertFalse(model.includeAudio)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.downloadResult)
    }

    func testANewDownloadAfterAStopIsLeftRunning() async throws {
        let model = YouTubeImportViewModel(executable: try downloader())
        model.urlString = "https://example.invalid/video"
        model.startDownload()
        try await wait(for: "the download to start") { workerPids().count == 1 }

        model.stopDownload()
        model.startDownload()

        try await wait(for: "the second to start") { workerPids().count == 2 }
        try await wait(for: "the first to end") { !isRunning(workerPids()[0]) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(model.isDownloading)
        XCTAssertNil(model.errorMessage)

        model.stopDownload()
        try await wait(for: "the second to end") { !isRunning(workerPids()[1]) }
    }
}
