//
//  LockScreenLoopTests.swift
//  WallwrightTests
//

import AVFoundation
import XCTest
@testable import Wallwright

final class LockScreenLoopTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "LockScreenLoopTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    /// `frames` small gray pictures, `fps` a second, the first one `delay` seconds into the file.
    private func video(frames: Int, fps: Int32, delay: Double = 0) async throws -> URL {
        let url = folder.appending(path: "\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(url: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.jpeg, AVVideoWidthKey: 64, AVVideoHeightKey: 36,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 36, kCVPixelFormatType_32BGRA, nil, &buffer)
        let picture = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(picture, [])
        memset(CVPixelBufferGetBaseAddress(picture), 128, CVPixelBufferGetDataSize(picture))
        CVPixelBufferUnlockBaseAddress(picture, [])
        let start = CMTime(seconds: delay, preferredTimescale: 600)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(adaptor.append(picture, withPresentationTime: start + CMTime(value: CMTimeValue(frame), timescale: fps)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: start + CMTime(value: CMTimeValue(frames), timescale: fps))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        return url
    }

    private func segments(of item: AVPlayerItem) throws -> [AVCompositionTrackSegment] {
        let composition = try XCTUnwrap(item.asset as? AVComposition)
        return try XCTUnwrap(composition.tracks(withMediaType: .video).first).segments
    }

    func testAShortVideoIsLinedUpUntilTheMinimumLength() {
        XCTAssertEqual(LockScreenLoop.copies(of: 3), 40)
        XCTAssertEqual(LockScreenLoop.copies(of: 0.64), 188)
        XCTAssertEqual(LockScreenLoop.copies(of: 119), 2)
        XCTAssertEqual(LockScreenLoop.copies(of: 120), 1)
        XCTAssertEqual(LockScreenLoop.copies(of: 900), 1)
    }

    func testAnImpossiblyShortOrUnknownLengthStaysWithinBounds() {
        XCTAssertEqual(LockScreenLoop.copies(of: 0.001), LockScreenLoop.maximumCopies)
        XCTAssertEqual(LockScreenLoop.copies(of: .leastNonzeroMagnitude), LockScreenLoop.maximumCopies)
        XCTAssertEqual(LockScreenLoop.copies(of: 0), 1)
        XCTAssertEqual(LockScreenLoop.copies(of: -1), 1)
        XCTAssertEqual(LockScreenLoop.copies(of: .nan), 1)
        XCTAssertEqual(LockScreenLoop.copies(of: .infinity), 1)
    }

    func testFramesAreAskedForTwiceAsOftenWhenEveryOneIsWanted() {
        XCTAssertEqual(LockScreenLoop.askRate(showing: 25, of: 25), 50)
        XCTAssertEqual(LockScreenLoop.askRate(showing: 30, of: 30), 60)
        XCTAssertEqual(LockScreenLoop.askRate(showing: 60, of: 60), 120)
        // Capped at 30 on battery: asking more often would show more than the cap.
        XCTAssertEqual(LockScreenLoop.askRate(showing: 30, of: 60), 30)
    }

    func testAShortVideoPlaysAsCopiesBackToBack() async throws {
        let item = LockScreenLoop.item(url: try await video(frames: 20, fps: 10))

        let copies = try segments(of: item)
        XCTAssertEqual(copies.count, 60)
        XCTAssertEqual(item.asset.duration.seconds, 120, accuracy: 0.01)
        XCTAssertFalse(copies.contains { $0.isEmpty })
    }

    func testAGapBeforeTheFirstPictureIsNotRepeated() async throws {
        let item = LockScreenLoop.item(url: try await video(frames: 20, fps: 10, delay: 0.5))

        let copies = try segments(of: item)
        XCTAssertFalse(copies.contains { $0.isEmpty })
        XCTAssertEqual(copies[0].timeMapping.source.start.seconds, 0.5, accuracy: 0.01)
        XCTAssertEqual(copies[0].timeMapping.source.duration.seconds, 2, accuracy: 0.01)
        XCTAssertEqual(item.asset.duration.seconds, 120, accuracy: 0.01)
    }

    func testALongSilentVideoPlaysAsTheFileItIs() async throws {
        let url = try await video(frames: 130, fps: 1)

        XCTAssertEqual((LockScreenLoop.item(url: url).asset as? AVURLAsset)?.url, url)
    }

    func testAFileThatIsNotAVideoIsHandedOverAsItIs() throws {
        let url = folder.appending(path: "not-a-video.mov")
        try Data("no".utf8).write(to: url)

        XCTAssertEqual((LockScreenLoop.item(url: url).asset as? AVURLAsset)?.url, url)
    }
}
