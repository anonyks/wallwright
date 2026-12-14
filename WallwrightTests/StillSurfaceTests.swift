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
