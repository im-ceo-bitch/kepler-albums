import XCTest
@testable import Albums

final class ImageBudgetTests: XCTestCase {
    private func job(_ key: String, _ priority: ImageBudget.Priority = .visible,
                     _ lane: ImageBudget.Lane = .files, side: CGFloat = 160) -> ImageBudget.Job {
        .init(key: key, lane: lane, priority: priority, size: CGSize(width: side, height: side))
    }

    func testPriorityAndStableOrderInEachClass() {
        var queue = ImageBudget()
        queue.enqueue(job("warm", .preheat))
        queue.enqueue(job("a"))
        queue.enqueue(job("b"))
        queue.enqueue(job("adjacent", .neighbor))
        queue.enqueue(job("viewer", .viewer))
        for key in ["viewer", "a", "b", "adjacent", "warm"] {
            XCTAssertEqual(queue.takeNext(constrained: false), key)
            queue.remove(key)
        }
        XCTAssertNil(queue.takeNext(constrained: false))
    }

    func testFullSizeImageWaitsForMemoryAndDoesNotStarve() {
        var queue = ImageBudget()
        queue.enqueue(job("visible", .viewer, .photos, side: 2048))
        XCTAssertEqual(queue.takeNext(constrained: false), "visible")
        queue.enqueue(job("tile"))
        queue.enqueue(job("zoom", .viewer, .photos, side: 3072))
        XCTAssertNil(queue.takeNext(constrained: false))
        queue.remove("visible")
        XCTAssertEqual(queue.takeNext(constrained: false), "zoom")
        XCTAssertEqual(queue.takeNext(constrained: false), "tile")
    }

    func testIndependentLimitsAndCancellation() {
        var queue = ImageBudget()
        for i in 0..<12 { queue.enqueue(job("p\(i)", .visible, .photos)) }
        for i in 0..<4 { queue.enqueue(job("f\(i)")) }
        for i in 0..<8 { XCTAssertEqual(queue.takeNext(constrained: false), "p\(i)") }
        for i in 0..<2 { XCTAssertEqual(queue.takeNext(constrained: false), "f\(i)") }
        XCTAssertNil(queue.takeNext(constrained: false))
        queue.remove("p8")
        queue.remove("p1")
        XCTAssertEqual(queue.takeNext(constrained: false), "p9")
        XCTAssertNil(queue.takeNext(constrained: false))
    }

    func testPrefetchAdoptionFreesOneSpeculativeSlotWithoutDuplicatingWork() {
        var queue = ImageBudget()
        queue.enqueue(job("a", .preheat))
        queue.enqueue(job("b", .preheat))
        XCTAssertEqual(queue.takeNext(constrained: false), "a")
        XCTAssertNil(queue.takeNext(constrained: false))
        queue.promote("a", to: .visible)
        queue.enqueue(job("a", .visible))
        XCTAssertEqual(queue.takeNext(constrained: false), "b")
        queue.remove("a")
        queue.remove("b")
        XCTAssertNil(queue.takeNext(constrained: false))
    }

    func testConstrainedQueueStillAllowsOneLargeVisibleRequestAndNoSpeculation() {
        var queue = ImageBudget()
        queue.enqueue(job("tile"))
        queue.enqueue(job("warm", .preheat))
        queue.enqueue(job("zoom", .viewer, .photos, side: 3072))
        XCTAssertEqual(queue.takeNext(constrained: true), "zoom")
        XCTAssertNil(queue.takeNext(constrained: true))
        queue.remove("zoom")
        XCTAssertEqual(queue.takeNext(constrained: true), "tile")
        queue.remove("tile")
        XCTAssertNil(queue.takeNext(constrained: true))
        XCTAssertEqual(queue.takeNext(constrained: false), "warm")
    }

    func testPhotoWindowStaysBoundedWhenDensityChanges() {
        XCTAssertEqual(ImageBudget.photoWindow(.zero), 72)
        XCTAssertEqual(ImageBudget.photoWindow(.init(width: 1024, height: 1024)), 2)
        let count = ImageBudget.photoWindow(.init(width: 414, height: 414))
        XCTAssertLessThanOrEqual(count * 414 * 414 * 4, 10 * 1024 * 1024)
        XCTAssertEqual(ImageBudget.photoWindow(.init(width: CGFloat.infinity, height: 2)), 72)
    }
}
