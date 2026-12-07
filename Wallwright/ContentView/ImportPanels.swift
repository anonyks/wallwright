//
//  ImportPanels.swift
//  Wallwright
//
//  Created by Haren on 2023/8/4.
//

import Cocoa
import UniformTypeIdentifiers

struct WPImportError: LocalizedError {
    var errorDescription: String?
    var failureReason: String?
    var helpAnchor: String?
    var recoverySuggestion: String?
    
    static let permissionDenied         = WPImportError(errorDescription: "Permission Denied",
                                                failureReason: "This app doesn't have the permission to access to the folder(s) you selected",
                                                helpAnchor: "File Permission",
                                                recoverySuggestion: "Try enable it in 'System Settings' - 'Privacy & Security'")
    
    static let doesNotContainWallpaper  = WPImportError(errorDescription: "No Wallpaper(s) Inside",
                                                       failureReason: "Maybe you selected the wrong folder which doesn't contain any wallpapers",
                                                       helpAnchor: "Contents in Folder(s)",
                                                       recoverySuggestion: "Check the folder(s) you selected and try again")
    
    static let unknown                  = WPImportError(errorDescription: "Unknown Error",
                                                        failureReason: "",
                                                        helpAnchor: "",
                                                        recoverySuggestion: "")

    /// For wallpapers that were found but couldn't be imported. Each failure is a line naming the
    /// wallpaper and why (`PackageImporter.failureLine`).
    static func notImported(_ failures: [String]) -> WPImportError {
        let shown = failures.prefix(5).joined(separator: "\n")
        let more = failures.count > 5 ? "\nand \(failures.count - 5) more" : ""
        return WPImportError(
            errorDescription: failures.count == 1 ? "Couldn't Import a Wallpaper" : "Couldn't Import \(failures.count) Wallpapers",
            failureReason: shown + more,
            helpAnchor: "",
            recoverySuggestion: "")
    }
}

extension AppDelegate {
    @objc func openImportFromFolderPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.folder, .zip, .movie]
            + VideoImporter.importableExtensions.compactMap { UTType(filenameExtension: $0) }
            + ImageImporter.importableExtensions.compactMap { UTType(filenameExtension: $0) }
        // Reachable from the menu bar with the library closed, and attaching a sheet shows the
        // window without going through the methods that rebuild its interface.
        self.mainWindowController.installContentIfNeeded()
        panel.beginSheetModal(for: self.mainWindowController.window) { [weak self] response in
            if response != .OK { return }
            guard !panel.urls.isEmpty else { return }
            let urls = panel.urls

            // Off-main — `beginSheetModal`'s completion handler already runs on the main thread,
            // so the `DispatchQueue.main.async` this used to have below was a main-to-main no-op,
            // not an actual offload: the directory scan (including a recursive listing for
            // wallpaper folders), the wallpaper-folder copy loop, AND the zip extraction loop were
            // all running synchronously on the main thread from the moment the panel closed.
            // Confirmed the same real freeze risk as the drag-and-drop zip path (see
            // `ContentViewModel.performDrop`'s identical fix) — several folders or a zip archive
            // can make this take real, visible time. `Task.detached`, not `DispatchQueue.global`,
            // now that the wallpaper-folder loop below awaits `PackageImporter.commitImport`.
            Task.detached(priority: .userInitiated) {
                let fm = FileManager.default

                var wallpaperURLs: [URL] = []
                var zipURLs: [URL] = []
                var videoURLs: [URL] = []
                var imageURLs: [URL] = []

                for url in urls {
                    var isDir: ObjCBool = false
                    let exists = fm.fileExists(atPath: url.path, isDirectory: &isDir)

                    if url.pathExtension.lowercased() == "zip" {
                        zipURLs.append(url)
                    } else if exists && !isDir.boolValue && VideoImporter.importableExtensions.contains(url.pathExtension.lowercased()) {
                        videoURLs.append(url)
                    } else if exists && !isDir.boolValue && ImageImporter.importableExtensions.contains(url.pathExtension.lowercased()) {
                        imageURLs.append(url)
                    } else if fm.fileExists(atPath: url.appending(path: "project.json").path) {
                        wallpaperURLs.append(url)
                    } else {
                        // Scan immediate children for wallpaper folders
                        guard let children = try? fm.contentsOfDirectory(
                            at: url, includingPropertiesForKeys: [.isDirectoryKey],
                            options: .skipsHiddenFiles
                        ) else { continue }
                        for child in children {
                            var isChildDir: ObjCBool = false
                            if fm.fileExists(atPath: child.path, isDirectory: &isChildDir),
                               isChildDir.boolValue,
                               fm.fileExists(atPath: child.appending(path: "project.json").path) {
                                wallpaperURLs.append(child)
                            }
                        }
                    }
                }

                guard !wallpaperURLs.isEmpty || !zipURLs.isEmpty || !videoURLs.isEmpty || !imageURLs.isEmpty else {
                    DispatchQueue.main.async {
                        self?.contentViewModel.alertImportModal(which: .doesNotContainWallpaper)
                    }
                    return
                }

                // Was a raw `FileManager.copyItem` straight to `uniqueWallpaperDestination` —
                // unlike every other package import path, this skipped `PackageImporter` entirely:
                // no `VideoTranscoder.ensureCompatible` check (a folder with a VP9/AV1/MKV video —
                // fine on Windows, none of it decodable by AVFoundation — imported "successfully"
                // into an unplayable black wallpaper), and no metadata probing (`packageSizeBytes`
                // staying nil forever meant every future sort/impact-badge render fell back to a
                // live recursive directory walk for it). `preparePending` already handles the
                // unsupported-type check and the title/directory-name fallback this used to do
                // inline, and `commitImport` posts its own library-changed notification per item.
                var failures: [String] = []
                for url in wallpaperURLs {
                    do {
                        try await PackageImporter.commitImport(try await PackageImporter.preparePending(at: url))
                    } catch {
                        failures.append(PackageImporter.failureLine(url.lastPathComponent, error))
                    }
                }
                for url in zipURLs {
                    failures += await ZipImporter.importZip(at: url).failures
                }
                if !failures.isEmpty {
                    let reported = failures
                    Task { @MainActor in
                        self?.contentViewModel.alertImportModal(which: .notImported(reported))
                    }
                }
                if !videoURLs.isEmpty {
                    Task { @MainActor in
                        await self?.contentViewModel.enqueueImports(videoURLs)
                    }
                }
                if !imageURLs.isEmpty {
                    Task { @MainActor in
                        await self?.contentViewModel.enqueueImageImports(imageURLs)
                    }
                }
            }
        }
    }
    
}
