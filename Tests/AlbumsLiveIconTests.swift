import Foundation
import XCTest
@testable import Albums

final class AlbumsLiveIconTests: XCTestCase {
    private func speed(_ seconds: Double = 4, clockwise: Bool = true,
                       playing: Bool = true, active: Bool = true, reduced: Bool = false) -> Double {
        AlbumsSpinClock.rate(secondsPerTurn: seconds, clockwise: clockwise,
                             playing: playing, active: active, reduceMotion: reduced)
    }

    func testQuarterTurnsAndLoopSeam() {
        var clock = AlbumsSpinClock()
        clock.setRate(speed(), at: 100)
        XCTAssertEqual(clock.turns(at: 100), 0)
        XCTAssertEqual(clock.turns(at: 101), 0.25)
        XCTAssertEqual(clock.turns(at: 102), 0.5)
        XCTAssertEqual(clock.turns(at: 103), 0.75)
        XCTAssertEqual(clock.turns(at: 104), 0)
        for fps in [60, 120] {
            let step = 1 / Double(fps)
            let before = clock.turns(at: 104 - step)
            let after = clock.turns(at: 104 + step)
            XCTAssertEqual(1 - before, step / 4, accuracy: 1e-10)
            XCTAssertEqual(after, step / 4, accuracy: 1e-10)
        }
    }

    func testPauseResumeAndBackgroundPreserveAngle() {
        var clock = AlbumsSpinClock()
        clock.setRate(speed(), at: 3)
        clock.setRate(speed(active: false), at: 4)
        XCTAssertEqual(clock.turns(at: 804), 0.25)
        clock.setRate(speed(), at: 804)
        XCTAssertEqual(clock.turns(at: 804), 0.25)
        XCTAssertEqual(clock.turns(at: 805), 0.5)
        clock.setRate(speed(playing: false), at: 805)
        XCTAssertEqual(clock.turns(at: 99999), 0.5)
    }

    func testRateChangesAndNegativeTurns() {
        var clock = AlbumsSpinClock()
        clock.setRate(speed(), at: 7)
        clock.setRate(speed(2, clockwise: false), at: 8)
        XCTAssertEqual(clock.turns(at: 8), 0.25)
        XCTAssertEqual(clock.turns(at: 8.5), 0)
        XCTAssertEqual(clock.turns(at: 9), 0.75)
        clock.setRate(speed(8), at: 9)
        XCTAssertEqual(clock.turns(at: 10), 0.875)
    }

    func testRepeatedHostUpdatesDoNotRestartAnimation() {
        var clock = AlbumsSpinClock()
        clock.setRate(speed(), at: 10)
        for i in 0..<1000 {
            clock.setRate(speed(), at: 10 + Double(i) / 1000)
        }
        XCTAssertEqual(clock.origin, 10)
        XCTAssertEqual(clock.turns(at: 11), 0.25)
    }

    func testMotionSettingsAndInvalidInput() {
        XCTAssertEqual(speed(reduced: true), 0)
        XCTAssertEqual(speed(active: false), 0)
        XCTAssertEqual(speed(playing: false), 0)
        for seconds in [0, -1, .nan, .infinity] as [Double] {
            XCTAssertEqual(speed(seconds), 0.25)
        }
        XCTAssertEqual(speed(0.00001), 4)
        XCTAssertEqual(speed(1e9), 1.0 / 3600, accuracy: 1e-12)
    }

    func testMasterGeometryAndColorStops() {
        typealias G = AlbumsLavenderGeometry
        XCTAssertEqual(G.colors.count, 24)
        XCTAssertEqual(G.stops.count, 3)
        for (i, palette) in G.colors.enumerated() {
            let stops = G.stops[i/8]
            XCTAssertEqual(stops.count, palette.count)
            XCTAssertTrue(palette.allSatisfy { $0 <= 0xFFFFFF })
            for j in 1..<stops.count { XCTAssertGreaterThan(stops[j], stops[j-1]) }
        }
        XCTAssertEqual(G.capsule.midX, 0, accuracy: 1e-8)
        XCTAssertEqual(-G.capsule.minY, 490, accuracy: 1e-8)
        XCTAssertEqual(-G.capsule.maxY, 28.65, accuracy: 1e-8)
        XCTAssertEqual(G.colors[0][4], 0xEBDDFD)
        XCTAssertEqual(G.colors[4][4], 0x902ACA)
        XCTAssertLessThan(-G.capsule.minY, G.side / 2)
    }
}

#if canImport(UIKit)
import UIKit

extension AlbumsLiveIconTests {
    // This exercises the actual UIKit renderer when run in the iOS test target.
    @MainActor func testRenderedMasterAndSmallIcon() async throws {
        for size in [132, 660] {
            let image = try XCTUnwrap(AlbumsLavenderRenderer.render(pixels: size))
            XCTAssertEqual(image.width, size)
            XCTAssertEqual(image.height, size)
            let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let flags = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            let ctx = try XCTUnwrap(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                             bytesPerRow: size * 4, space: space, bitmapInfo: flags))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(size), height: CGFloat(size)))
            let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
            let center = 4 * (size * (size / 2) + size / 2)
            XCTAssertEqual(bytes[3], 0)
            for i in 0..<4 { XCTAssertEqual(bytes[center + i], 255) }
            let left = center - 4 * (size * 3 / 10)
            XCTAssertEqual(bytes[left + 3], 255)
            XCTAssertEqual(Double(bytes[left]), 175, accuracy: 4)
            XCTAssertEqual(Double(bytes[left + 1]), 130, accuracy: 4)
            XCTAssertEqual(Double(bytes[left + 2]), 251, accuracy: 4)
            withExtendedLifetime(ctx) {}
        }
    }
}
#endif
