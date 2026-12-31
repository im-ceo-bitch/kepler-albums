import Foundation
import XCTest
@testable import Albums

final class ViewerMotionTests: XCTestCase {
    func testContactPointDoesNotSlipVerticallyDuringPull() {
        for y in [-330.0, -20, 0, 155, 325] {
            let point = CGPoint(x: 140, y: y)
            for distance in stride(from: 0, through: 510, by: 25) {
                let motion = ViewerMotion(delta: CGPoint(x: 0, y: distance), speed: 0,
                                          height: 896, reducedMotion: false, anchor: point)
                XCTAssertEqual(point.y * motion.scale + motion.translation.y, y + Double(distance), accuracy: 0.001)
                XCTAssertEqual(point.x * motion.scale + motion.translation.x, point.x, accuracy: 0.001)
                XCTAssertTrue((0.8...1).contains(motion.scale))
            }
        }
    }

    func testReleaseVelocityBoundsAndIntention() {
        func release(_ speed: CGFloat, _ reduced: Bool = false) -> ViewerMotion {
            ViewerMotion(delta: CGPoint(x: 0, y: 110), speed: speed, height: 896, reducedMotion: reduced)
        }
        XCTAssertFalse(release(0).shouldClose)
        XCTAssertTrue(release(600).shouldClose)
        XCTAssertLessThan(release(900).finishDuration, release(0).finishDuration)
        XCTAssertEqual(release(4000).finishDuration, release(1600).finishDuration)
        XCTAssertFalse(release(-800).shouldClose)
        XCTAssertEqual(release(-800).returnVelocity, 7)
        for v in stride(from: -2000, to: 2000, by: 37) {
            XCTAssertEqual(release(CGFloat(v)).shouldClose, release(CGFloat(v), true).shouldClose)
        }
    }

    func testInvalidGeometryNeverDismissesOrReachesTransform() {
        XCTAssertFalse(ViewerMotion.accepts(CGPoint(x: CGFloat.nan, y: 40)))
        for h in [CGFloat.infinity, -1, 0, .nan] {
            let result = ViewerMotion(delta: CGPoint(x: 0, y: 900), speed: 800, height: h, reducedMotion: false)
            XCTAssertFalse(result.shouldClose)
            XCTAssertEqual(result.translation, .zero)
            XCTAssertEqual(result.backgroundAlpha, 1)
        }
    }

    func testPanoramaKeepsShortDimensionCentered() {
        let extent = CGSize(width: 1500, height: 150)
        let screen = CGSize(width: 400, height: 600)
        for (x, offset) in [(12, 0), (760, 560), (1499, 1100)] {
            let origin = ViewerMotion.viewportOrigin(center: CGPoint(x: x, y: 17), extent: extent, viewport: screen)
            XCTAssertEqual(origin, CGPoint(x: offset, y: -225))
        }
    }

    func testTransitionCropsWithoutDistortingLandscapeOrPortrait() {
        for size in [CGSize(width: 4, height: 3), CGSize(width: 3, height: 4), CGSize(width: 20, height: 1)] {
            let tile = CGRect(x: 5, y: 10, width: 100, height: 100)
            let zoom = CGRect(x: -48, y: -140, width: 840, height: 1792)
            let start = ViewerMotion.aspectFill(size, in: tile)
            let end = ViewerMotion.aspectFill(size, in: zoom)
            XCTAssertTrue(start.contains(tile))
            XCTAssertTrue(end.contains(zoom))
            XCTAssertEqual((start.width + end.width) / (start.height + end.height),
                           size.width / size.height, accuracy: 0.001)
            XCTAssertEqual(start.midX, tile.midX, accuracy: 0.001)
            XCTAssertEqual(end.midY, zoom.midY, accuracy: 0.001)
        }
        XCTAssertEqual(ViewerMotion.aspectFill(.zero, in: .zero), .zero)
    }

    func testNeighborPreviewsAreBoundedAndDoNotWrap() {
        XCTAssertEqual(ViewerMotion.neighbors(index: 0, count: 1, forward: true), [])
        XCTAssertEqual(ViewerMotion.neighbors(index: -1, count: 12, forward: true), [])
        XCTAssertEqual(ViewerMotion.neighbors(index: 0, count: 8663, forward: false), [1])
        XCTAssertEqual(ViewerMotion.neighbors(index: 8662, count: 8663, forward: true), [8661])
        XCTAssertEqual(ViewerMotion.neighbors(index: 8, count: 8663, forward: false), [7, 9])
        XCTAssertEqual(ViewerMotion.neighbors(index: 8, count: 8663, forward: true), [9, 7])
    }
}
