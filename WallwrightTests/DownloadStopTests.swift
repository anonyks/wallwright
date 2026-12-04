//
//  DownloadStopTests.swift
//  WallwrightTests
//

import Network
import XCTest
@testable import Wallwright

/// A web server on this machine. A path containing "slow" sends part of the file and then stays
/// silent, any other path sends all of it.
private final class LocalServer {
    static let partLength = 512 * 1024

    private let listener: NWListener
    private let queue = DispatchQueue(label: "LocalServer")
    private var connections: [NWConnection] = []
    private var slowRequests = 0
    private var hangUps = 0

    var slowRequestCount: Int { queue.sync { slowRequests } }
    var hangUpCount: Int { queue.sync { hangUps } }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { throw URLError(.cannotConnectToHost) }
    }

    func url(_ name: String) throws -> URL {
        try XCTUnwrap(URL(string: "http://127.0.0.1:\(XCTUnwrap(listener.port).rawValue)/\(name)"))
    }

    func stop() {
        listener.cancel()
        queue.sync { connections.forEach { $0.cancel() } }
    }

    private func serve(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let data else { return }
            let isSlow = String(decoding: data, as: UTF8.self).contains("slow")
            let length = isSlow ? Self.partLength * 8 : Self.partLength
            var response = Data("HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nContent-Length: \(length)\r\nConnection: close\r\n\r\n".utf8)
            response.append(Data(count: Self.partLength))
            connection.send(content: response, completion: .contentProcessed { _ in })
            guard isSlow else { return }
            self.slowRequests += 1
            self.noteHangUp(of: connection)
        }
    }

    private func noteHangUp(of connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] _, _, isComplete, error in
            if isComplete || error != nil { self?.hangUps += 1 }
        }
    }
}

@MainActor
final class DownloadStopTests: XCTestCase {
    private var server: LocalServer!

    override func setUpWithError() throws {
        server = try LocalServer()
    }

    override func tearDown() {
        server.stop()
        server = nil
        super.tearDown()
    }

    private func scratchFolders() -> Set<String> {
        let all = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
        return Set(all.filter { $0.hasPrefix("wallwright-directurl-") })
    }

    private func wait(for what: String, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Starts a download that reports once data is arriving.
    private func startDownload(_ url: URL, onFirstProgress: XCTestExpectation) -> Task<URL, Error> {
        onFirstProgress.assertForOverFulfill = false
        return Task {
            try await DirectURLImporter.download(from: url) { _ in onFirstProgress.fulfill() }
        }
    }

    private func assertStopped(_ download: Task<URL, Error>, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await download.value
            XCTFail("The download finished", file: file, line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)", file: file, line: line)
        }
    }

    func testStoppingMidwayEndsTheTransferAndLeavesNothing() async throws {
        let before = scratchFolders()
        let started = expectation(description: "data arriving")
        let download = startDownload(try server.url("slow.mp4"), onFirstProgress: started)
        await fulfillment(of: [started], timeout: 10)

        download.cancel()

        await assertStopped(download)
        try await wait(for: "the connection to close") { server.hangUpCount == 1 }
        XCTAssertEqual(scratchFolders(), before)
    }

    func testStoppedBeforeItStartsNeverRuns() async throws {
        let url = try server.url("slow.mp4")
        let download = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await DirectURLImporter.download(from: url) { _ in }
        }
        await assertStopped(download)
    }

    func testStoppingAtAnyMomentAlwaysEndsAndLeavesNothing() async throws {
        let before = scratchFolders()
        let url = try server.url("whole.mp4")
        for attempt in 0..<150 {
            let download = Task { try await DirectURLImporter.download(from: url) { _ in } }
            try await Task.sleep(for: .microseconds((attempt % 50) * 150))
            download.cancel()
            let ended = expectation(description: "attempt \(attempt) ended")
            Task {
                // Either it was stopped in time, or it had already finished.
                do {
                    let file = try await download.value
                    try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
                } catch {
                    XCTAssertTrue(error is CancellationError, "\(error)")
                }
                ended.fulfill()
            }
            await fulfillment(of: [ended], timeout: 10)
        }
        XCTAssertEqual(scratchFolders(), before)
    }

    func testOtherDownloadsCarryOn() async throws {
        let started = expectation(description: "data arriving")
        let slow = startDownload(try server.url("slow.mp4"), onFirstProgress: started)
        await fulfillment(of: [started], timeout: 10)
        let url = try server.url("whole.mp4")
        let other = Task { try await DirectURLImporter.download(from: url) { _ in } }

        slow.cancel()

        let file = try await other.value
        XCTAssertEqual(try Data(contentsOf: file).count, LocalServer.partLength)
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        await assertStopped(slow)
    }

    func testACardCanBeStoppedAndStartedAgain() async throws {
        let url = try server.url("slow.mp4")
        let item = WallperItem(id: "stop-test", title: "Stop Test", category: "other",
                               thumbnailURL: url, videoURL: url, pageURL: url)
        let model = WallperViewModel()
        model.download(item: item)
        // A fixed pause wasn't always enough on CI, and a request the server never received
        // never shows as hung up.
        try await wait(for: "the first request") { server.slowRequestCount == 1 }

        model.stopDownload(item: item)
        XCTAssertNil(model.downloadState[item.id])

        model.download(item: item)
        let second = model.downloadState[item.id]
        // Long enough for the stopped one to wind down, which must not touch the new one.
        try await Task.sleep(for: .milliseconds(500))
        guard case .downloading? = second else { return XCTFail("Didn't start again") }
        XCTAssertEqual(model.downloadState[item.id], second)
        try await wait(for: "the second request") { server.slowRequestCount == 2 }

        model.stopDownload(item: item)
        try await wait(for: "both connections to close") { server.hangUpCount == 2 }
        XCTAssertNil(model.downloadState[item.id])
    }

    func testStoppingADirectLinkKeepsTheAddressAndShowsNoError() async throws {
        let model = DirectURLImportViewModel()
        model.urlString = try server.url("slow.mp4").absoluteString
        model.startDownload()
        try await wait(for: "the request") { server.slowRequestCount == 1 }

        model.stopDownload()

        try await wait(for: "the connection to close") { server.hangUpCount == 1 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(model.isDownloading)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.downloadedFileURL)
        XCTAssertFalse(model.urlString.isEmpty)
    }
}
