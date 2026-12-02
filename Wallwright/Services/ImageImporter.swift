//
//  ImageImporter.swift
//  Wallwright
//
//  Import pipeline for static image wallpapers — deliberately NOT a generalization of
//  VideoImporter's flow. Video import does real work (transcode via VideoTranscoder, an
//  AVAssetImageGenerator frame grab for the thumbnail, AVAsset metadata probing) that has no
//  image equivalent at all; an image import is just "read the file, copy it in." Mirrors
//  VideoImporter's public shape (prepareImport/commitImport, a Pending* struct) so the two read
//  the same way side by side, without forcing either through one generic path.
//

import AppKit

/// An image import that's been prepared (thumbnail = the image itself, default title derived)
/// but not yet written into the wallpapers directory — same review-before-commit shape as
/// `PendingVideoImport`.
struct PendingImageImport: Identifiable {
    let id = UUID()
    let sourceURL: URL
    var title: String
    var tags: [String] = []
    let thumbnail: NSImage
    /// Real pixel dimensions, read directly from the file (not the image's "point size", which
    /// can differ for @2x-tagged assets) — stored into `WEProject.videoWidth`/`videoHeight` on
    /// commit, the same fields video uses (see that field's doc comment for why they're shared).
    let width: Int?
    let height: Int?
    /// See `WEProject.isDynamicDesktop`.
    let isDynamicDesktop: Bool
}

enum ImageImportPreparationError: LocalizedError {
    case notARegularFile
    case unreadableImage

    var errorDescription: String? {
        switch self {
        case .notARegularFile: return "That doesn't look like a readable image file"
        case .unreadableImage: return "Couldn't read this image — it may be corrupt or use an unsupported format"
        }
    }
}

enum ImageImporter {
    /// Formats `NSImage`/`NSBitmapImageRep` can load directly — no conversion step needed, unlike
    /// video's `importableExtensions` (which exists specifically because *not* every video
    /// container is natively decodable).
    static let importableExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "tiff", "bmp"]

    /// Generates a default title from the filename and reads real pixel dimensions — nothing is
    /// copied into the wallpapers directory yet (see `commitImport`).
    ///
    /// Previously decoded the source file in full twice over — once via `NSBitmapImageRep(data:)`
    /// just to read `pixelsWide`/`pixelsHigh`, again via `NSImage(contentsOf:)` for the review
    /// sheet's thumbnail — for what's only ever displayed at 420pt wide. Confirmed live
    /// (2026-08-09) via `vmmap`: a handful of real source photos (7652x4073, 8000x3196) showed up
    /// as ~100MB+ full-resolution IOSurfaces each. `ThumbnailDownsampler` reads real dimensions
    /// from metadata (no decode) and produces the thumbnail via `CGImageSourceCreateThumbnailAtIndex`
    /// (an efficient decode-at-size, never materializing the full-size bitmap at all).
    static func prepareImport(at url: URL) throws -> PendingImageImport {
        guard let wrapper = try? FileWrapper(url: url), wrapper.isRegularFile else {
            throw ImageImportPreparationError.notARegularFile
        }
        guard let (thumbnail, pixelsWide, pixelsHigh) = ThumbnailDownsampler.downsampledThumbnail(at: url) else {
            throw ImageImportPreparationError.unreadableImage
        }

        return PendingImageImport(
            sourceURL: url,
            title: url.deletingPathExtension().lastPathComponent,
            thumbnail: thumbnail,
            width: pixelsWide,
            height: pixelsHigh,
            isDynamicDesktop: DynamicDesktopHEIC.isDynamicDesktop(at: url)
        )
    }

    /// One-shot import for source-downloaded images — skips the manual review sheet since the
    /// title/tags are already known, same convenience `VideoImporter.importVideoFile` provides
    /// for videos downloaded from a browsable source.
    static func importImageFile(
        at url: URL,
        title: String? = nil,
        tags: [String]? = nil,
        sourceProvider: String? = nil,
        sourceId: String? = nil
    ) -> Bool {
        guard var pending = try? prepareImport(at: url) else { return false }
        if let title, !title.isEmpty { pending.title = title }
        if let tags { pending.tags = tags }
        return commitImport(pending, sourceProvider: sourceProvider, sourceId: sourceId)
    }

    private static let previewRepairLock = NSLock()

    /// Older image imports use the wallpaper file itself as their preview, so showing a
    /// thumbnail decodes the whole thing (0.13 to 0.3s for two library files of 33MB and 106MB,
    /// 2026-11-30). Gives such a package a small preview of its own. The image isn't touched and
    /// nothing is overwritten. Returns the updated project, or nil if nothing was changed.
    /// Call off the main thread.
    static func replaceFullSizePreview(of project: WEProject, in directory: URL) -> WEProject? {
        let sourceURL = directory.appending(path: project.preview)
        guard project.type.lowercased() == "image", !project.preview.isEmpty,
              project.preview.caseInsensitiveCompare(project.file) == .orderedSame,
              // A small original is a fine preview as it is.
              let longestSide = ThumbnailDownsampler.longestSide(at: sourceURL),
              CGFloat(longestSide) > ThumbnailDownsampler.maxDimension * 2
        else { return nil }

        // Two library scans can overlap.
        previewRepairLock.lock()
        defer { previewRepairLock.unlock() }

        let fileManager = FileManager.default
        let projectURL = directory.appending(path: "project.json")
        // Read now, not trusted from the caller: another scan may have done this already.
        guard let data = try? Data(contentsOf: projectURL),
              let before = try? JSONDecoder().decode(WEProject.self, from: data),
              before.preview == project.preview,
              let name = ["preview.jpg", "thumbnail.jpg"].first(where: {
                  !fileManager.fileExists(atPath: directory.appending(path: $0).path)
              }),
              let thumbnail = autoreleasepool(invoking: {
                  ThumbnailDownsampler.downsampledThumbnail(at: sourceURL)?.image.jpegData
              })
        else { return nil }

        // Read again: decoding takes a moment, and an edit made meanwhile must survive.
        guard let latest = try? Data(contentsOf: projectURL),
              var updated = try? JSONDecoder().decode(WEProject.self, from: latest),
              updated.preview == project.preview, updated.file == before.file
        else { return nil }
        updated.preview = name

        let thumbnailURL = directory.appending(path: name)
        do {
            try thumbnail.write(to: thumbnailURL, options: .atomic)
            try JSONEncoder().encode(updated).write(to: projectURL, options: .atomic)
        } catch {
            WWLog.importing.error("ImageImporter: couldn't replace a full size preview: \(error)")
            try? fileManager.removeItem(at: thumbnailURL)
            return nil
        }
        return updated
    }

    /// Writes a reviewed `PendingImageImport` into the wallpapers directory — the full-size image
    /// itself (needed as-is for actually setting the desktop wallpaper, via `project.file`) plus a
    /// real downsampled `preview.jpg` (via `project.preview`), the same shape video's import already
    /// used. Previously `project.preview` pointed straight back at the full-size original — every
    /// grid cell, hover preview, and edit-sheet thumbnail was decoding the whole source image just
    /// to show it a few hundred points wide; see `ThumbnailDownsampler`'s header for the measured
    /// impact.
    static func commitImport(
        _ pending: PendingImageImport,
        sourceProvider: String? = nil,
        sourceId: String? = nil
    ) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: pending.sourceURL.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return false }
        guard let previewData = pending.thumbnail.jpegData else { return false }

        // "preview.jpg" is an extremely common filename for a downloaded preview/thumbnail image
        // in the wild — if the source file is literally named that (case-insensitively, matching
        // APFS's default case-insensitive behavior), it would land at the exact same path this
        // function writes the downsampled thumbnail to below, and the thumbnail write would
        // silently overwrite — permanently destroying — the user's actual full-resolution import
        // with a 420px JPEG. Renaming only in that specific collision case avoids the loss without
        // changing every other import's filename.
        let sourceFilename = pending.sourceURL.lastPathComponent
        let filename = sourceFilename.lowercased() == "preview.jpg"
            ? "image." + pending.sourceURL.pathExtension
            : sourceFilename
        let title = pending.title.isEmpty ? pending.sourceURL.deletingPathExtension().lastPathComponent : pending.title

        var projectData = WEProject(file: filename, preview: "preview.jpg", title: title, type: "image")
        projectData.tags = pending.tags.isEmpty ? nil : pending.tags
        projectData.sourceProvider = sourceProvider
        projectData.sourceId = sourceId
        projectData.dateAdded = ISO8601DateFormatter().string(from: Date())
        projectData.videoWidth = pending.width
        projectData.videoHeight = pending.height
        projectData.isDynamicDesktop = pending.isDynamicDesktop ? true : nil

        let imageAttributes = try? FileManager.default.attributesOfItem(atPath: pending.sourceURL.path)
        projectData.packageSizeBytes = ((imageAttributes?[.size] as? Int64) ?? 0) + Int64(previewData.count)

        // `FileManager.copyItem` + direct `Data.write`, not `FileWrapper` — see
        // `VideoImporter.importVideoFile`'s identical fix and doc comment for why (measured RSS
        // spike matching the source file's full size, and no APFS `clonefile` fast path).
        let destination = FileManager.default.uniqueWallpaperDestination(forTitle: title)
        do {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: pending.sourceURL, to: destination.appending(path: filename))
            try previewData.write(to: destination.appending(path: "preview.jpg"), options: .atomic)
            try JSONEncoder().encode(projectData).write(to: destination.appending(path: "project.json"), options: .atomic)
            VideoImporter.notifyLibraryChanged()
            return true
        } catch {
            // Same cleanup-on-partial-write-failure as VideoImporter.commitImport — see its
            // comment for why.
            WWLog.importing.error("ImageImporter: write failed: \(error)")
            try? FileManager.default.removeItem(at: destination)
            return false
        }
    }
}
