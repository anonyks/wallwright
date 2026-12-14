//
//  ThumbnailDownsampler.swift
//  Wallwright
//
//  Confirmed live (2026-08-09) via `vmmap` on a freshly-launched, otherwise-idle process: four
//  IOSurfaces at 7652x4073 and 8000x3196 (tagged 'CMPhoto RGB' by ImageIO), ~455MB combined out of
//  an 852MB physical footprint. Root cause: both import pipelines generated/loaded thumbnails at
//  full source resolution with zero downsampling — ImageImporter set `project.preview` to the
//  original full-size file itself, and VideoImporter saved `preview.jpg` from the raw
//  AVAssetImageGenerator frame (whatever the source video's native resolution is). Every grid
//  cell, hover preview, and review sheet — none of which ever displays larger than a few hundred
//  points — was decoding that full-size file from scratch on every appearance.
//
//  `CGImageSourceCreateThumbnailAtIndex` with `kCGImageSourceCreateThumbnailFromImageAlways` does
//  an efficient decode-at-target-size directly from the source, never materializing the full-size
//  bitmap in memory at all — the tool this file's static-image helpers are built on. Video's own
//  thumbnail generation (`VideoImporter`) uses the equivalent `AVAssetImageGenerator.maximumSize`
//  instead, for the same reason: decode at the target size directly, not full-size-then-resize.
//

import AppKit
import CoreVideo
import ImageIO
import IOSurface

enum ThumbnailDownsampler {
    /// Comfortably larger than any place a generated thumbnail is actually displayed (grid cells,
    /// the 420pt-wide import review sheet, hover previews) while avoiding ever holding or writing
    /// a full 4K/8K decode just to show one.
    ///
    /// 640, not the original 1024 — the grid's largest card size (explorerIconSize's "Large"
    /// option, 280pt) tops out around 560-640px on a 2x Retina display even accounting for the
    /// adaptive grid's own column stretch, so 1024 was decoding real, held-in-memory bitmaps at
    /// roughly double the pixels any card can actually show. At 4 bytes/pixel that's the
    /// difference between a ~4.2MB and a ~1.6MB thumbnail — with dozens of thumbnails realistically
    /// resident at once during a browsing session (NSCache's totalCostLimit is advisory, not an
    /// immediate hard cap — see ThumbnailImage.swift), that multiplies into a real difference in
    /// peak memory, not just a per-image rounding error.
    static let maxDimension: CGFloat = 640

    /// For rendering a static image wallpaper on an actual screen — not a thumbnail, so this
    /// intentionally decodes much larger than `maxDimension`, capped to the screen's own native
    /// pixel resolution rather than an arbitrary small size. A Retina MacBook screen tops out
    /// around 3-4K native pixels, so decoding an 8K+ source wallpaper at its full resolution burns
    /// real memory and CPU on detail the screen physically cannot display.
    static func decodedForScreen(at url: URL, screen: NSScreen) -> CGImage? {
        let scale = screen.backingScaleFactor
        let maxPixels = max(screen.frame.width, screen.frame.height) * scale
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Efficient decode-at-size straight from a source file — never fully decodes the original
    /// into memory. Also returns the real, undownsampled pixel dimensions (read from metadata, not
    /// a second full decode) for callers that need to persist the source's true resolution.
    static func downsampledThumbnail(at url: URL, maxDimension: CGFloat = maxDimension) -> (image: NSImage, pixelsWide: Int, pixelsHigh: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }

        let realSize = imagePixelSize(source)

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cgThumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }

        // A real size, not `.zero` — `NSImage(cgImage:size:)` stores whatever size it's given
        // verbatim rather than deriving one from the backing `CGImage` (confirmed by the very real
        // bug this already caused elsewhere: see `NSImage.jpegData`'s own doc comment on why it
        // avoids `tiffRepresentation`, which draws into a context sized off this degenerate `.zero`).
        // `ThumbnailImage`'s cache-cost accounting reads this exact `.size` to decide how much of
        // `thumbnailImageCache`'s 64MB budget each entry counts against — with `.zero`, every single
        // thumbnail was recorded at cost 0, silently defeating that budget entirely (`NSCache`'s
        // `countLimit` was the only thing still bounding it in practice).
        let image = NSImage(cgImage: cgThumbnail, size: NSSize(width: cgThumbnail.width, height: cgThumbnail.height))
        let pixelsWide = realSize?.width ?? cgThumbnail.width
        let pixelsHigh = realSize?.height ?? cgThumbnail.height
        return (image, pixelsWide, pixelsHigh)
    }

    /// The longer side in pixels, from metadata only. Nil if the file isn't a readable image.
    static func longestSide(at url: URL) -> Int? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let size = imagePixelSize(source) else { return nil }
        return max(size.width, size.height)
    }

    /// Reads pixel dimensions from the source's own metadata — no pixel data is decoded.
    private static func imagePixelSize(_ source: CGImageSource) -> (width: Int, height: Int)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (width, height)
    }

    /// Same efficient decode-at-size as `downsampledThumbnail(at:)`, for bytes already in memory
    /// (e.g. a browse-tab source image just downloaded via `URLSession`) rather than a file on
    /// disk — used by `RetryingAsyncImage`'s manual-fetch path, which previously decoded the raw
    /// downloaded bytes at full resolution via `NSImage(data:)`. Confirmed live (2026-08-09): a
    /// remote source's hero image at 7652x4073 showed up as the exact same ~119MB IOSurface across
    /// separate app launches, pointing at one specific recurring image rather than local library
    /// content.
    static func downsampledImage(from data: Data, maxDimension: CGFloat = maxDimension) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cgThumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        // Real size, not `.zero` — same fix and reasoning as `downsampledThumbnail(at:)` above.
        return NSImage(cgImage: cgThumbnail, size: NSSize(width: cgThumbnail.width, height: cgThumbnail.height))
    }
}

extension NSImage {
    /// 0.85 rather than the implicit 1.0 default `NSBitmapImageRep.representation` otherwise
    /// uses — visually indistinguishable at thumbnail size, meaningfully smaller `preview.jpg`
    /// files on disk (less to read back on every future grid render, too).
    var jpegData: Data? {
        // Via the backing `CGImage` directly (`NSBitmapImageRep(cgImage:)`), not
        // `tiffRepresentation` — confirmed live elsewhere in this app (see
        // `AppDelegate.setPlacehoderWallpaper`'s own doc comment) that going through
        // `tiffRepresentation` on an image constructed with `size: .zero` (which every caller of
        // this property does — see `ThumbnailDownsampler`'s own `NSImage(cgImage:, size: .zero)`
        // calls) produces a corrupted, grayscale, partially-mirrored render: `tiffRepresentation`
        // draws into a context sized off the NSImage's own `size`, which is degenerate at `.zero`.
        // `cgImage(forProposedRect:)` instead returns the already-decoded backing image directly,
        // with no size-dependent redraw step to go wrong.
        guard let cgImage = cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return NSBitmapImageRep(cgImage: cgImage).representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }
}

/// A decoded still picture held as one IOSurface, so it exists once in memory. A `CGImage` set as
/// layer contents is kept by the layer and copied again by Core Animation for the window server
/// (55.6MB for one 4K still, measured 2026-12-12); a surface is read in place.
///
/// It is tagged with the picture's colour space (untagged was off by up to 117 of 255). Only opaque
/// 8-bit RGB that is not HDR or extended range is converted; `make` gives nil for anything else,
/// which stays a `CGImage`. Compared offscreen with `CARenderer`: at most 1 of 255 off on real images.
enum StillSurface {
    /// What to show for `image`: its surface if it has one, else the image.
    static func contents(for image: CGImage) -> Any {
        make(from: image) ?? image
    }

    static func make(from image: CGImage) -> IOSurface? {
        guard let space = image.colorSpace, space.model == .rgb,
              !space.isHDR(), !CGColorSpaceUsesExtendedRange(space),
              image.bitsPerComponent == 8, image.bitsPerPixel <= 32,
              !image.bitmapInfo.contains(.floatComponents),
              [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        else { return nil }
        let width = image.width, height = image.height
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }

        let properties: [CFString: Any] = [
            kIOSurfaceWidth: width,
            kIOSurfaceHeight: height,
            kIOSurfaceBytesPerElement: 4,
            kIOSurfaceBytesPerRow: IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * 4),
            kIOSurfacePixelFormat: kCVPixelFormatType_32BGRA,
        ]
        guard let surface = IOSurfaceCreate(properties as CFDictionary),
              IOSurfaceLock(surface, [], nil) == kIOReturnSuccess
        else { return nil }
        defer { IOSurfaceUnlock(surface, [], nil) }
        // Same colour space as the picture and the same size, so the pixels are copied across
        // as they are, not converted. Opaque, so every alpha byte is written as full.
        guard let context = CGContext(
            data: IOSurfaceGetBaseAddress(surface), width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: IOSurfaceGetBytesPerRow(surface), space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let plist = space.copyPropertyList()
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        IOSurfaceSetValue(surface, kIOSurfaceColorSpace, plist)
        return surface
    }
}
