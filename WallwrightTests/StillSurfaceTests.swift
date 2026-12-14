//
//  StillSurfaceTests.swift
//  WallwrightTests
//

import CoreVideo
import IOSurface
import XCTest
@testable import Wallwright

/// A still wallpaper is shown from one IOSurface instead of a `CGImage`, so the picture is held
/// once. These check what is converted and what is left alone; how the two look on screen was
/// compared offscreen with `CARenderer` when this was written (see `StillSurface`).
final class StillSurfaceTests: XCTestCase {
    private func image(
        space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!, bits: Int = 8,
        alpha: CGImageAlphaInfo = .noneSkipFirst, width: Int = 40, height: Int = 30
    ) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: 0, space: space,
            bitmapInfo: alpha.rawValue | (bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0))!
        let parts = space.numberOfComponents
        for y in 0..<height {
            for x in 0..<width {
                let r = CGFloat(x) / CGFloat(width), g = CGFloat(y) / CGFloat(height)
                let colour = parts == 1 ? [r, 1] : [r, g, 1 - r, 1]
                context.setFillColor(CGColor(colorSpace: space, components: colour)!)
                context.fill(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        return context.makeImage()!
    }

    /// The picture's own pixels, as BGRA bytes in its own colour space.
    private func bytes(of image: CGImage) -> [UInt8] {
        let row = image.width * 4
        var data = [UInt8](repeating: 0, count: row * image.height)
        let context = CGContext(
            data: &data, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: row,
            space: image.colorSpace!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return data
    }

    func testAnOpaqueRGBPictureBecomesASurfaceWithTheSamePixels() throws {
        let picture = image()
        let surface = try XCTUnwrap(StillSurface.make(from: picture))
        XCTAssertEqual(IOSurfaceGetWidth(surface), 40)
        XCTAssertEqual(IOSurfaceGetHeight(surface), 30)
        XCTAssertEqual(IOSurfaceGetPixelFormat(surface), kCVPixelFormatType_32BGRA)

        IOSurfaceLock(surface, .readOnly, nil)
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let base = IOSurfaceGetBaseAddress(surface), stride = IOSurfaceGetBytesPerRow(surface)
        let expected = bytes(of: picture)
        for y in 0..<30 {
            let got = Array(UnsafeBufferPointer(start: base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self), count: 40 * 4))
            XCTAssertEqual(got, Array(expected[(y * 40 * 4)..<((y + 1) * 40 * 4)]), "row \(y)")
        }
    }

    func testEveryPixelIsFullyOpaque() throws {
        let surface = try XCTUnwrap(StillSurface.make(from: image(alpha: .noneSkipLast)))
        IOSurfaceLock(surface, .readOnly, nil)
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self), stride = IOSurfaceGetBytesPerRow(surface)
        for y in 0..<30 { for x in 0..<40 { XCTAssertEqual(base[y * stride + x * 4 + 3], 255) } }
    }

    func testTheSurfaceIsTaggedWithThePicturesOwnColourSpace() throws {
        for name in [CGColorSpace.sRGB, CGColorSpace.displayP3, CGColorSpace.adobeRGB1998] {
            let space = CGColorSpace(name: name)!
            let surface = try XCTUnwrap(StillSurface.make(from: image(space: space)), name as String)
            let tag = IOSurfaceCopyValue(surface, kIOSurfaceColorSpace)
            XCTAssertNotNil(tag, "\(name) untagged")
            let back = tag.flatMap { CGColorSpace(propertyListPlist: $0) }
            XCTAssertEqual(back?.name as String?, name as String)
        }
    }

    func testWhatIsNotPlainOpaque8BitRGBStaysAPicture() {
        let cases: [(String, CGImage)] = [
            ("grey", image(space: CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!, alpha: .none)),
            ("16-bit", image(bits: 16, alpha: .noneSkipLast)),
            ("see-through", image(alpha: .premultipliedFirst)),
            ("see-through last", image(alpha: .premultipliedLast)),
        ]
        for (name, picture) in cases {
            XCTAssertNil(StillSurface.make(from: picture), name)
            XCTAssertTrue(StillSurface.contents(for: picture) is CGImage, name)
        }
    }

    func testContentsIsTheSurfaceWhenThereIsOne() {
        XCTAssertTrue(CFGetTypeID(StillSurface.contents(for: image()) as CFTypeRef) == IOSurfaceGetTypeID())
    }

    func testAnImageTooBigForASurfaceStaysAPicture() {
        // Not built at that size: only the limits are checked, through a one-row stand-in.
        let wide = image(width: 16385, height: 1)
        XCTAssertNil(StillSurface.make(from: wide))
    }
}

/// A still wallpaper's lock screen and screen saver: the extension is selected for "Idle" only,
/// and it is left in place when one picture is swapped for another.
final class LockScreenStillTests: XCTestCase {
    private let provider = "com.wallwright.Wallwright.LockScreenExtension"

    private func slot(_ providerID: String?) -> [String: Any] {
        ["Content": ["Choices": providerID.map { [["Provider": $0]] } ?? []] as [String: Any]]
    }

    private func providers(_ dict: [String: Any], _ path: [String]) -> [String]? {
        var node: Any = dict
        for key in path { guard let next = (node as? [String: Any])?[key] else { return nil }; node = next }
        let choices = ((node as? [String: Any])?["Content"] as? [String: Any])?["Choices"] as? [[String: Any]]
        return choices?.compactMap { $0["Provider"] as? String }
    }

    func testIdleStaysOursWhenGoingToAStillAndGoesForAVideoOrQuit() {
        var store: [String: Any] = [
            "SystemDefault": ["Desktop": slot(provider), "Idle": slot(provider)],
            "AllSpacesAndDisplays": ["Idle": slot(provider), "Type": "idle"],
            "Displays": ["A": ["Desktop": slot(provider), "Idle": slot(provider)]],
        ]
        XCTAssertTrue(LockScreenExtensionBridge.clearOwnSlots(in: &store, providerID: provider, keeping: ["Idle"]))
        XCTAssertEqual(providers(store, ["SystemDefault", "Desktop"]), [])
        XCTAssertEqual(providers(store, ["Displays", "A", "Desktop"]), [])
        XCTAssertEqual(providers(store, ["AllSpacesAndDisplays", "Idle"]), [provider])
        // Nothing more to clear the second time.
        XCTAssertFalse(LockScreenExtensionBridge.clearOwnSlots(in: &store, providerID: provider, keeping: ["Idle"]))
        XCTAssertTrue(LockScreenExtensionBridge.clearOwnSlots(in: &store, providerID: provider))
        XCTAssertEqual(providers(store, ["AllSpacesAndDisplays", "Idle"]), [])
    }

    func testADesktopLeftLinkedAndEmptyGetsThePicture() throws {
        let empty: [String: Any] = ["Type": "linked", "Linked": slot(nil)]
        let kept: [String: Any] = ["Type": "individual", "Desktop": slot("com.apple.wallpaper.choice.image"), "Idle": slot(nil)]
        var store: [String: Any] = [
            "SystemDefault": kept,
            "Displays": ["A": kept],
            "Spaces": ["S1": ["Default": empty, "Displays": ["A": empty]], "S2": ["Default": kept, "Displays": ["A": kept]]],
        ]
        XCTAssertTrue(LockScreenExtensionBridge.hasEmptyLinkedSlot(in: store))
        let picture = URL(fileURLWithPath: "/tmp/a b/still.jpg")
        XCTAssertTrue(LockScreenExtensionBridge.fillEmptyLinkedSlots(in: &store, picture: picture))
        XCTAssertFalse(LockScreenExtensionBridge.hasEmptyLinkedSlot(in: store))
        XCTAssertFalse(LockScreenExtensionBridge.fillEmptyLinkedSlots(in: &store, picture: picture), "nothing more to fill")
        XCTAssertEqual(providers(store, ["Spaces", "S1", "Default", "Desktop"]), ["com.apple.wallpaper.choice.image"])
        XCTAssertEqual(providers(store, ["Spaces", "S1", "Displays", "A", "Desktop"]), ["com.apple.wallpaper.choice.image"])
        XCTAssertEqual(providers(store, ["Spaces", "S1", "Default", "Idle"]), [])
        let choice = try XCTUnwrap(((store["Spaces"] as? [String: Any])?["S1"] as? [String: Any])?["Default"] as? [String: Any])
        let configuration = ((((choice["Desktop"] as? [String: Any])?["Content"] as? [String: Any])?["Choices"] as? [[String: Any]])?.first?["Configuration"]) as? Data
        let decoded = try PropertyListSerialization.propertyList(from: try XCTUnwrap(configuration), options: [], format: nil) as? [String: Any]
        XCTAssertEqual(decoded?["type"] as? String, "imageFile")
        XCTAssertEqual((decoded?["url"] as? [String: Any])?["relative"] as? String, "file:///tmp/a%20b/still.jpg")
        // A desktop that already had a picture is left as it was.
        XCTAssertEqual(providers(store, ["Spaces", "S2", "Default", "Desktop"]), ["com.apple.wallpaper.choice.image"])
    }

    private func png(width: Int, height: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("still-\(UUID().uuidString).png")
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    func testAStillCoversTheScreenWithoutScalingUpAndNotAPictureGivesNothing() throws {
        let big = try png(width: 4000, height: 2000)
        let small = try png(width: 800, height: 400)
        let notAPicture = FileManager.default.temporaryDirectory.appendingPathComponent("not-a-picture-\(UUID().uuidString)")
        try Data("hello".utf8).write(to: notAPicture)
        defer { for url in [big, small, notAPicture] { try? FileManager.default.removeItem(at: url) } }
        let screen = CGSize(width: 2000, height: 1000)
        let shrunk = try XCTUnwrap(LockScreenExtensionBridge.decodedStill(at: big, covering: screen))
        XCTAssertEqual(shrunk.width, 2000)
        XCTAssertEqual(try XCTUnwrap(LockScreenExtensionBridge.decodedStill(at: small, covering: screen)).width, 800)
        XCTAssertNil(LockScreenExtensionBridge.decodedStill(at: notAPicture, covering: screen))
    }

    /// A TIFF with one flat colour per frame, standing in for a Dynamic Desktop picture.
    private func frames(_ colours: [CGColor], width: Int = 400, height: Int = 200) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("frames-\(UUID().uuidString).tiff")
        let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.tiff" as CFString, colours.count, nil)!
        for colour in colours {
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)!
            context.setFillColor(colour)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func firstPixel(_ image: CGImage) -> [Int] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return pixel.prefix(3).map(Int.init)
    }

    func testTheFrameAskedForIsTheOneDecoded() throws {
        let url = try frames([CGColor(red: 1, green: 0, blue: 0, alpha: 1), CGColor(red: 0, green: 1, blue: 0, alpha: 1), CGColor(red: 0, green: 0, blue: 1, alpha: 1)])
        defer { try? FileManager.default.removeItem(at: url) }
        let bounds = CGSize(width: 400, height: 200)
        // Dominant channel, not exact values: a colour profile shifts them a little.
        let red = firstPixel(try XCTUnwrap(LockScreenExtensionBridge.decodedStill(at: url, covering: bounds, frame: 0)))
        XCTAssertGreaterThan(red[0], 200)
        XCTAssertLessThan(red[2], 60)
        let blue = firstPixel(try XCTUnwrap(LockScreenExtensionBridge.decodedStill(at: url, covering: bounds, frame: 2)))
        XCTAssertGreaterThan(blue[2], 200)
        XCTAssertLessThan(blue[0], 60)
        XCTAssertNil(LockScreenExtensionBridge.decodedStill(at: url, covering: bounds, frame: 3))
        XCTAssertNil(LockScreenExtensionBridge.decodedStill(at: url, covering: bounds, frame: -1))
    }

    func testEachFrameGetsItsOwnStillAndOnlyOldOnesGoAway() throws {
        let url = try frames([CGColor(red: 1, green: 0, blue: 0, alpha: 1), CGColor(red: 0, green: 1, blue: 0, alpha: 1)])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("stills-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: directory) }

        let plain = try XCTUnwrap(LockScreenExtensionBridge.lockStill(for: url, in: directory))
        XCTAssertFalse(plain.lastPathComponent.contains("-f0"), "a plain picture keeps its plain name")
        let first = try XCTUnwrap(LockScreenExtensionBridge.lockStill(for: url, in: directory, frame: 0))
        XCTAssertTrue(first.lastPathComponent.contains("-f00-"), first.lastPathComponent)
        XCTAssertEqual(LockScreenExtensionBridge.lockStill(for: url, in: directory, frame: 0), first, "reused")

        let second = try XCTUnwrap(LockScreenExtensionBridge.lockStill(for: url, in: directory, frame: 1))
        XCTAssertTrue(second.lastPathComponent.contains("-f01-"), second.lastPathComponent)
        XCTAssertNotEqual(first, second)
        // The earlier frame's still stays for now: the desktop picture can still be set to it.
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        // Once it is old, the next one made takes it away.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-13 * 3600)], ofItemAtPath: first.path)
        _ = LockScreenExtensionBridge.lockStill(for: url, in: directory, frame: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        let decoded = try XCTUnwrap(CGImageSourceCreateWithURL(second as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        let pixel = firstPixel(decoded)
        XCTAssertGreaterThan(pixel[1], 200)
        XCTAssertLessThan(pixel[0], 60)
    }
}
