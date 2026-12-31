import Foundation
import XCTest
@testable import Albums

final class FlowerMotionTests: XCTestCase {
    func testBriefTabAccentSettlesAtRestEvenAfterFrameDrop() {
        XCTAssertEqual(FlowerMotion.frame(elapsed: -0.1), 0)
        XCTAssertEqual(FlowerMotion.frame(elapsed: 0.2), 12)
        XCTAssertEqual(FlowerMotion.frame(elapsed: 1.6), FlowerMotion.frameCount)
        XCTAssertEqual(FlowerMotion.angle(frame: 0), -Double.pi / 4)
        XCTAssertEqual(FlowerMotion.angle(frame: 24), 0)
        XCTAssertEqual(FlowerMotion.angle(frame: 100), 0)
        for i in 1...24 {
            XCTAssertGreaterThan(FlowerMotion.angle(frame: i), FlowerMotion.angle(frame: i - 1))
        }
    }
}
