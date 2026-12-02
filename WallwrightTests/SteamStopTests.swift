//
//  SteamStopTests.swift
//  WallwrightTests
//

import XCTest
@testable import Wallwright

/// Stand-in scripts play steamcmd. Like the real one, a script runs the program doing the work
/// as its child.
@MainActor
final class SteamStopTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "SteamStopTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        for pid in workerPids() { kill(pid, SIGKILL) }
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private var started: URL { folder.appending(path: "pids") }

    /// A steamcmd that reports, then works for `seconds`, noting the worker's process ID. A
    /// `chatty` one goes on reporting until it's ended.
    private func standIn(seconds: Int = 60, ignoresQuit: Bool = false, chatty: Bool = false) throws -> String {
        let script = folder.appending(path: "steamcmd-\(UUID().uuidString).sh")
        let ignore = ignoresQuit ? "trap '' TERM; " : ""
        let work = chatty ? "while true; do echo Downloading; /bin/sleep 0.02; done" : "echo Downloading; exec /bin/sleep \(seconds)"
        try """
        #!/bin/bash
        /bin/bash -c "\(ignore)echo \\$\\$ >> '\(started.path)'; \(work)"
        status=$?
        exit $status

        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script.path
    }

    private func workerPids() -> [pid_t] {
        let text = (try? String(contentsOf: started, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { pid_t($0) }
    }

    private func isRunning(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    private func wait(for what: String, seconds: Double = 15, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Blocks on purpose, which an async function may not do directly.
    private nonisolated func holdMainThread(for seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    private func download(_ executable: String, onLine: @escaping (String) -> Void = { _ in }) -> Task<SteamWorkshopResult, Error> {
        Task {
            try await SteamWorkshopService.download(itemId: "1", username: "nobody", executable: executable, onProgress: onLine)
        }
    }

    private func assertStopped(_ task: Task<SteamWorkshopResult, Error>, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await task.value
            XCTFail("The download finished", file: file, line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)", file: file, line: line)
        }
    }

    func testStoppingEndsTheProgramDoingTheWork() async throws {
        let task = download(try standIn())
        try await wait(for: "the download to start") { workerPids().count == 1 }
        let began = Date()

        task.cancel()

        await assertStopped(task)
        XCTAssertLessThan(Date().timeIntervalSince(began), 4)
        try await wait(for: "the worker to end") { !isRunning(workerPids()[0]) }
    }

    func testAProgramThatIgnoresTheRequestIsMadeToQuitWithoutFreezingTheApp() async throws {
        let task = download(try standIn(ignoresQuit: true, chatty: true))
        try await wait(for: "the download to start") { workerPids().count == 1 }
        try await Task.sleep(for: .milliseconds(200))

        // Progress lines already waiting for the main thread when the stop happens are the case
        // that could hang it, so hold it up for a moment on each side of the stop.
        holdMainThread(for: 0.3)
        task.cancel()
        holdMainThread(for: 0.5)
        // The main thread must stay free while the program is waited on.
        var longestGap: TimeInterval = 0
        var last = Date()
        while isRunning(workerPids()[0]), longestGap < 20 {
            try await Task.sleep(for: .milliseconds(20))
            longestGap = max(longestGap, Date().timeIntervalSince(last))
            last = Date()
        }

        await assertStopped(task)
        XCTAssertLessThan(longestGap, 1)
    }

    func testAWaitingDownloadStoppedBeforeItsTurnNeverStarts() async throws {
        let first = download(try standIn())
        try await wait(for: "the first to start") { workerPids().count == 1 }
        let waiting = download(try standIn())
        try await Task.sleep(for: .milliseconds(100))

        waiting.cancel()
        first.cancel()

        await assertStopped(first)
        await assertStopped(waiting)
        XCTAssertEqual(workerPids().count, 1)
    }

    func testTheNextDownloadGetsItsTurnAfterAStop() async throws {
        let first = download(try standIn())
        try await wait(for: "the first to start") { workerPids().count == 1 }
        let next = download(try standIn(seconds: 0))

        first.cancel()

        await assertStopped(first)
        // The stand-in downloads nothing, which is reported as a failure: it did run.
        do {
            _ = try await next.value
            XCTFail("Nothing was downloaded")
        } catch {
            XCTAssertTrue(error is SteamWorkshopError, "\(error)")
        }
        XCTAssertEqual(workerPids().count, 2)
    }

    func testNoProgressArrivesAfterAStop() async throws {
        var lines = 0
        for _ in 0..<40 {
            var isStopped = false
            let task = download(try standIn()) { _ in
                XCTAssertFalse(isStopped, "A line arrived after the stop")
                lines += 1
            }
            try await Task.sleep(for: .milliseconds(Int.random(in: 0...20)))
            task.cancel()
            isStopped = true
            await assertStopped(task)
        }
    }

    func testStoppingTheImportPanelKeepsTheLink() async throws {
        let model = SteamWorkshopImportViewModel(executable: try standIn())
        model.urlString = "1234"
        model.startDownload(username: "nobody")
        try await wait(for: "the download to start") { workerPids().count == 1 }

        model.stopDownload()

        XCTAssertFalse(model.isDownloading)
        try await wait(for: "the worker to end") { !isRunning(workerPids()[0]) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(model.urlString, "1234")
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.downloadResult)
        XCTAssertEqual(model.downloadStatusLine, "")
    }

    func testACardCanBeStoppedAndStartedAgain() async throws {
        let model = SteamWorkshopImportViewModel(executable: try standIn())
        let result = SteamWorkshopSearchResult(id: "1234", title: "Stop Test", thumbnailURL: folder)
        model.downloadForReview(result, username: "nobody")
        try await wait(for: "the download to start") { workerPids().count == 1 }

        model.stopCardDownload(id: result.id)
        XCTAssertNil(model.cardDownloadState[result.id])

        model.downloadForReview(result, username: "nobody")
        try await wait(for: "the second to start") { workerPids().count == 2 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(model.cardDownloadState[result.id], .downloading("Downloading"))

        model.stopCardDownload(id: result.id)
        try await wait(for: "both workers to end") { workerPids().allSatisfy { !isRunning($0) } }
        XCTAssertNil(model.cardDownloadState[result.id])
    }
}
