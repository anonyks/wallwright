//
//  VideoLoopTests.swift
//  WallwrightTests
//

import AVFoundation
import XCTest
@testable import Wallwright

final class VideoLoopTests: XCTestCase {
    private let tenSeconds = CMTime(seconds: 10, preferredTimescale: 600)

    private func range(_ start: Double?, _ end: Double?, _ duration: CMTime? = nil) -> CMTimeRange {
        VideoLoop.range(trimStart: start, trimEnd: end, duration: duration ?? tenSeconds)
    }

    /// An invalid range is how the looper is told to repeat the whole file.
    func testWithoutARealTrimTheWholeFilePlays() {
        XCTAssertFalse(range(nil, nil).isValid)
        XCTAssertFalse(range(0, 10).isValid)
        XCTAssertFalse(range(nil, 0).isValid)
    }

    func testATrimIsKeptAndClampedToTheFile() {
        XCTAssertEqual(range(2, 5).start.seconds, 2)
        XCTAssertEqual(range(2, 5).end.seconds, 5)
        XCTAssertEqual(range(4, nil).end.seconds, 10)
        XCTAssertEqual(range(2, 99).end.seconds, 10)
        XCTAssertEqual(range(nil, 6).start.seconds, 0)
    }

    /// The looper raises an exception on an empty range, which would take the app down.
    func testATrimThatLeavesNothingToPlayIsIgnored() {
        for (start, end) in [(8.0, 3.0), (5.0, 5.0), (12.0, 14.0), (5.0, 5.05)] {
            XCTAssertFalse(range(start, end).isValid, "\(start)-\(end)")
        }
        XCTAssertFalse(range(1, 2, .zero).isValid)
        XCTAssertFalse(range(1, 2, .indefinite).isValid)
    }
}
