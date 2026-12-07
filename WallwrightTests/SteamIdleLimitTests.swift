//
//  SteamIdleLimitTests.swift
//  WallwrightTests
//

import XCTest
@testable import Wallwright

/// Stand-in scripts play steamcmd, with a limit of 1 second instead of 2 minutes. A download
/// may run as long as it needs while it prints or writes, and is ended once it does neither.
final class SteamIdleLimitTests: XCTestCase {
    private var folder: URL!
    private var workArea: URL { folder.appending(path: "workshop") }
    private var started: URL { folder.appending(path: "pids") }
    private let limit: TimeInterval = 1

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "SteamIdleLimitTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workArea.appending(path: "downloads"), withIntermediateDirectories: true)
    }

    override func tearDown() {
        let text = (try? String(contentsOf: started, encoding: .utf8)) ?? ""
        for pid in text.split(separator: "\n").compactMap({ pid_t($0) }) { kill(pid, SIGKILL) }
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    /// A steamcmd that runs `work`, then reports a finished item the way the real one does.
    private func standIn(_ work: String, finishes: Bool = true) throws -> String {
        let content = workArea.appending(path: "content/431960/1")
        let finish = finishes ? """
            mkdir -p '\(content.path)'
            echo '{"file":"v.mp4","preview":"p.jpg","title":"Slow","type":"video"}' > '\(content.path)/project.json'
            echo 'Success. Downloaded item 1 to "\(content.path)" (5 bytes)'
            """ : ""
        let script = folder.appending(path: "steamcmd-\(UUID().uuidString).sh")
        try """
        #!/bin/bash
        echo $$ >> '\(started.path)'
        cd '\(workArea.path)/downloads'
        echo 'Logging in'
        \(work)
        \(finish)

        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script.path
    }

    private func download(_ executable: String) async throws -> SteamWorkshopResult {
        try await SteamWorkshopService.download(
            itemId: "1", username: "nobody", executable: executable, workArea: workArea, idleLimit: limit)
    }

    private func assertStoppedAsStuck(_ executable: String, saying: String? = nil, file: StaticString = #filePath, line: UInt = #line) async -> TimeInterval {
        let began = Date()
        do {
            _ = try await download(executable)
            XCTFail("The download finished", file: file, line: line)
        } catch SteamWorkshopError.timedOut(let tail) {
            if let saying { XCTAssertTrue(tail.contains(saying), tail, file: file, line: line) }
        } catch {
            XCTFail("\(error)", file: file, line: line)
        }
        return Date().timeIntervalSince(began)
    }

    func testADownloadThatKeepsWritingQuietlyRunsPastTheLimit() async throws {
        let began = Date()
        let result = try await download(try standIn(
            "for i in $(seq 1 10); do head -c 100000 /dev/zero >> chunk; /bin/sleep 0.3; done"))
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 2.5)
        XCTAssertEqual(result.project.title, "Slow")
    }

    func testFillingInAFileSetAsideAtFullSizeCountsAsProgress() async throws {
        let began = Date()
        let result = try await download(try standIn("""
            head -c 1000000 /dev/zero > chunk
            for i in $(seq 1 10); do printf x | dd of=chunk bs=1 seek=$((i * 1000)) conv=notrunc 2>/dev/null; /bin/sleep 0.3; done
            """))
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 2.5)
        XCTAssertEqual(result.project.title, "Slow")
    }

    func testADownloadThatKeepsPrintingRunsPastTheLimit() async throws {
        let began = Date()
        let result = try await download(try standIn(
            "for i in $(seq 1 10); do echo \"Downloading $i\"; /bin/sleep 0.3; done"))
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 2.5)
        XCTAssertEqual(result.project.title, "Slow")
    }

    func testAPasswordPromptWaitingForeverIsStopped() async throws {
        let script = try standIn("printf 'password: '\nexec /bin/sleep 60", finishes: false)
        let took = await assertStoppedAsStuck(script, saying: "password")
        XCTAssertLessThan(took, 4)
        try await Task.sleep(for: .milliseconds(300))
        let pid = pid_t((try String(contentsOf: started, encoding: .utf8)).split(separator: "\n")[0])!
        XCTAssertNotEqual(kill(pid, 0), 0, "steamcmd was left running")
    }

    func testGoingQuietPartWayIsStopped() async throws {
        let script = try standIn(
            "for i in $(seq 1 5); do head -c 1000 /dev/zero >> chunk; /bin/sleep 0.3; done\nexec /bin/sleep 60",
            finishes: false)
        let took = await assertStoppedAsStuck(script, saying: "Logging in")
        XCTAssertGreaterThan(took, 2.2)
        XCTAssertLessThan(took, 5)
    }

    func testTheMessageSaysHowLongNothingHappened() {
        let message = SteamWorkshopError.timedOut("password:").localizedDescription
        XCTAssertTrue(message.contains("no progress for 2 minutes"), message)
        XCTAssertTrue(message.hasSuffix("password:"), message)
        XCTAssertEqual(SteamWorkshopService.idleLimit, 120)
    }

    func testTheWorkAreaIsSteamcmdsWorkshopFolder() {
        XCTAssertTrue(SteamWorkshopService.workshopFolder.path.hasSuffix(
            "Library/Application Support/Steam/steamapps/workshop"))
        XCTAssertEqual(SteamWorkshopLeftovers.directory.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL,
                       SteamWorkshopService.workshopFolder.standardizedFileURL)
    }
}
