import Foundation
import XCTest
@testable import Albums

final class GridInteractionTests: XCTestCase {
    func testPinchLocksToOnePhotoThroughMultipleDensityChanges() throws {
        var zoom = try XCTUnwrap(GridPinch(count: 8663, columns: 9, pitch: 46,
                                         point: CGPoint(x: 8, y: 46023), hit: 8300, rightToLeft: false))
        XCTAssertEqual(zoom.move(scale: 2), 5)
        XCTAssertEqual(zoom.move(scale: 3), 3)
        XCTAssertEqual(zoom.move(scale: 5), 2)
        XCTAssertEqual(zoom.move(scale: 1), 9)
        XCTAssertEqual(zoom.index, 8300)
    }

    func testHysteresisAndInvalidPinchSamples() throws {
        var zoom = try XCTUnwrap(GridPinch(count: 8663, columns: 3, pitch: 138,
                                         point: CGPoint(x: 12, y: 345), hit: nil, rightToLeft: false))
        XCTAssertEqual(zoom.rowFraction, 0.5)
        XCTAssertEqual(zoom.move(scale: 1.24), 3)
        XCTAssertEqual(zoom.move(scale: 1.30), 2)
        XCTAssertEqual(zoom.move(scale: 1.21), 2)
        XCTAssertEqual(zoom.move(scale: .nan), 2)
        XCTAssertEqual(zoom.move(scale: 1.12), 3)
        XCTAssertEqual(zoom.move(scale: 0.2), 9)
        XCTAssertEqual(zoom.move(scale: 4), 2)
    }

    func testGapHitTestingAndClamping() {
        let anchor = GridPinch(count: 8663, columns: 3, pitch: 128,
                               point: CGPoint(x: 1, y: 127), hit: nil, rightToLeft: true)
        XCTAssertEqual(anchor?.index, 2)
        XCTAssertNil(GridPinch(count: 0, columns: 3, pitch: 128, point: .zero, hit: nil, rightToLeft: false))
        let end = GridPinch(count: 8663, columns: 3, pitch: 128,
                            point: CGPoint(x: 500, y: 1_000_000), hit: nil, rightToLeft: false)
        XCTAssertEqual(end?.index, 8662)
        XCTAssertEqual(end?.rowFraction, 1)
    }

    func testAutoScrollHasNeutralZoneAndAcceleratesAtBothEdges() {
        XCTAssertEqual(SweepScroll.velocity(y: 350, height: 700), 0)
        XCTAssertEqual(SweepScroll.velocity(y: 30, height: 700), -SweepScroll.velocity(y: 670, height: 700))
        XCTAssertLessThan(SweepScroll.velocity(y: 630, height: 700), SweepScroll.velocity(y: 685, height: 700))
        XCTAssertEqual(SweepScroll.velocity(y: -200, height: 700), -920)
    }

    func testScrollTravelIsRefreshRateIndependentAndBounded() {
        func simulate(_ hz: Int) -> CGFloat {
            (0..<hz).reduce(CGFloat.zero) { offset, _ in
                SweepScroll.offset(from: offset, velocity: 850, seconds: 1 / Double(hz), contentHeight: 9000, height: 650)
            }
        }
        XCTAssertEqual(simulate(60), simulate(120), accuracy: 0.001)
        XCTAssertLessThan(SweepScroll.offset(from: 0, velocity: 900, seconds: 2,
                                             contentHeight: 9000, height: 650), 40)
        XCTAssertEqual(SweepScroll.offset(from: 90, velocity: 900, seconds: 0.1,
                                          contentHeight: 800, height: 700), 100)
        XCTAssertEqual(SweepScroll.offset(from: 0, velocity: -900, seconds: 0.1,
                                          contentHeight: 400, height: 700), 0)
    }

    func testSweepTouchesInGapsAndPartialLastRow() {
        let point = CGPoint(x: 111, y: 221)
        XCTAssertEqual(SweepScroll.nearest(point: point, columns: 4, stride: 110, count: 8663, rightToLeft: false), 9)
        XCTAssertEqual(SweepScroll.nearest(point: point, columns: 4, stride: 110, count: 8663, rightToLeft: true), 10)
        XCTAssertEqual(SweepScroll.nearest(point: point, columns: 4, stride: 110, count: 9, rightToLeft: false), 8)
        XCTAssertNil(SweepScroll.nearest(point: point, columns: 4, stride: 110, count: 0, rightToLeft: false))
    }
}
