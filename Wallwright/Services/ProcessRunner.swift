//
//  ProcessRunner.swift
//  Wallwright
//
//  Shared binary resolution for external tools (yt-dlp, ffmpeg/ffprobe, steamcmd), previously
//  copy-pasted identically into YtDlpService, VideoTranscoder, and SteamWorkshopService.
//

import Foundation

enum ProcessRunner {
    /// How long a program gets to quit when asked, before it's made to.
    private static let quitGracePeriod: TimeInterval = 5

    /// Starts `process` and waits for it to exit. Cancelling the calling task ends it along with
    /// whatever it started, and throws `CancellationError` once all of those are gone. A task
    /// cancelled beforehand never starts it.
    static func runUntilExit(_ process: Process) async throws {
        let syncQueue = DispatchQueue(label: "ProcessRunner.run-sync")
        var isStarted = false
        var isStopped = false
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // Set before the start, so that even an immediate exit is reported.
                process.terminationHandler = { _ in continuation.resume() }
                do {
                    try syncQueue.sync {
                        guard !isStopped else { throw CancellationError() }
                        try process.run()
                        isStarted = true
                    }
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            syncQueue.sync {
                isStopped = true
                if isStarted { end(process) }
            }
        }
        guard Task.isCancelled else { return }
        if syncQueue.sync(execute: { isStarted }) { await waitForGroup(of: process) }
        throw CancellationError()
    }

    /// Asks `process` and whatever it started to quit. A `Process` gets a process group of its
    /// own, which its children share (yt-dlp runs ffmpeg as one).
    private static func end(_ process: Process) {
        let group = process.processIdentifier
        guard group > 0, group != getpgrp(), killpg(group, SIGTERM) == 0 else { return process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + quitGracePeriod) {
            if killpg(group, 0) == 0 { killpg(group, SIGKILL) }
        }
    }

    /// The program that was started can exit before its children, and files they're still
    /// writing can only be removed after.
    private static func waitForGroup(of process: Process) async {
        let group = process.processIdentifier
        guard group > 0, group != getpgrp() else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                let deadline = Date().addingTimeInterval(quitGracePeriod + 2)
                while killpg(group, 0) == 0, Date() < deadline { usleep(20_000) }
                continuation.resume()
            }
        }
    }

    /// Checked in order before falling back to a PATH lookup — a GUI-launched app's process
    /// environment often doesn't include Homebrew's (or MacPorts', or Nix's) bin directory on PATH
    /// the way an interactive Terminal session does, so the common install locations are tried
    /// directly first.
    static func resolveBinary(named name: String) -> String? {
        let candidates = [
            "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "/usr/bin/\(name)",
            "/opt/local/bin/\(name)",
            NSString(string: "~/.nix-profile/bin/\(name)").expandingTildeInPath,
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        let which = Process()
        which.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        which.arguments = [name]
        let pipe = Pipe()
        which.standardOutput = pipe
        which.standardError = Pipe()
        guard (try? which.run()) != nil else { return nil }
        which.waitUntilExit()
        guard which.terminationStatus == 0,
              let path = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty
        else { return nil }
        return path
    }
}
