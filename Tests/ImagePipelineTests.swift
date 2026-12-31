import XCTest
import UIKit
@testable import Albums

/// These run on an Apple simulator or device without access to the Photos library.
final class ImagePipelineTests: XCTestCase {
    @MainActor private func fixture(invalid: Bool = false) throws -> MediaItem {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let bytes = UIGraphicsImageRenderer(size: CGSize(width: 800, height: 400), format: format)
            .pngData { ctx in
                UIColor.systemPurple.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 400))
            }
        try (invalid ? Data("invalid image".utf8) : bytes).write(to: url)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return MediaItem(id: UUID().uuidString, origin: .file(url), date: nil, isVideo: false)
    }

    @MainActor func testFullPreviewPreservesAspectRatioAndBounds() async throws {
        let item = try fixture()
        let done = expectation(description: "display size image")
        let ticket = ImagePipeline.shared.request(item, pixels: CGSize(width: 140, height: 140), mode: .full) {
            result in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(result?.cgImage?.width, 140)
            XCTAssertEqual(result?.cgImage?.height, 70)
            done.fulfill()
        }
        defer { ticket.cancel() }
        await fulfillment(of: [done], timeout: 5)
    }

    @MainActor func testCancellingOneListenerLeavesTheOtherListenerAlive() async throws {
        let item = try fixture()
        let done = expectation(description: "second view completed")
        let size = CGSize(width: 50, height: 50)
        let revoked = ImagePipeline.shared.request(item, pixels: size, mode: .thumbnail) { _ in
            XCTFail("Cancelled thumbnail reached a reused cell")
        }
        let active = ImagePipeline.shared.request(item, pixels: size, mode: .thumbnail) { result in
            XCTAssertEqual(result?.cgImage?.width, 100)
            XCTAssertEqual(result?.cgImage?.height, 50)
            done.fulfill()
        }
        revoked.cancel()
        defer { active.cancel() }
        await fulfillment(of: [done], timeout: 5)
    }

    @MainActor func testClearingSourceCannotDeliverAnOldImage() async throws {
        let item = try fixture()
        let done = expectation(description: "cleared source")
        let ticket = ImagePipeline.shared.request(item, pixels: CGSize(width: 80, height: 80), mode: .thumbnail) {
            result in
            XCTAssertNil(result)
            done.fulfill()
        }
        ImagePipeline.shared.clear()
        defer { ticket.cancel() }
        await fulfillment(of: [done], timeout: 5)
    }

    @MainActor func testBadMediaFinishesWithNoImage() async throws {
        let item = try fixture(invalid: true)
        let done = expectation(description: "corrupt image completed")
        let ticket = ImagePipeline.shared.request(item, pixels: CGSize(width: 160, height: 160), mode: .full) {
            result in
            XCTAssertNil(result)
            done.fulfill()
        }
        defer { ticket.cancel() }
        await fulfillment(of: [done], timeout: 5)
    }
}

extension ImagePipelineTests {
    @MainActor func testChangeOfSourceInsideSharedCompletionRevokesRemainingDeliveries() async throws {
        let item = try fixture()
        let done = expectation(description: "Both listeners received an answer")
        done.expectedFulfillmentCount = 2
        var outcomes: [Bool] = []
        let pipeline = ImagePipeline.shared
        let tickets = (0..<2).map { _ in
            pipeline.request(item, pixels: .init(width: 128, height: 128), mode: .thumbnail) { result in
                outcomes.append(result != nil)
                if outcomes.count == 1 { pipeline.clear() }
                done.fulfill()
            }
        }
        defer { tickets.forEach { $0.cancel() } }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(outcomes, [true, false])
    }

    @MainActor func testStoppingPreheatAfterAdoptionDoesNotDropVisibleResult() async throws {
        let item = try fixture()
        let pipeline = ImagePipeline.shared
        let size = CGSize(width: 90, height: 90)
        let done = expectation(description: "Visible work survived grid resize")
        pipeline.preheat([item], pixels: size, start: true)
        let ticket = pipeline.request(item, pixels: size, mode: .thumbnail) { result in
            XCTAssertEqual(result?.cgImage?.height, 90)
            done.fulfill()
        }
        pipeline.preheat([item], pixels: size, start: false)
        let next = CGSize(width: 40, height: 40)
        pipeline.preheat([item], pixels: next, start: true)
        pipeline.preheat([item], pixels: next, start: false)
        defer { ticket.cancel() }
        await fulfillment(of: [done], timeout: 5)
    }

    @MainActor func testVisiblePageAdoptsNeighborEvenWhenSpeculationIsCancelled() async throws {
        let item = try fixture()
        let size = CGSize(width: 512, height: 512)
        let pipeline = ImagePipeline.shared
        let done = expectation(description: "Current page owns request")
        let speculative = pipeline.request(item, pixels: size, mode: .full, speculative: true) { _ in
            XCTFail("A cancelled adjacent-page listener received a result")
        }
        let visible = pipeline.request(item, pixels: size, mode: .full) { result in
            XCTAssertEqual(result?.cgImage?.width, 512)
            done.fulfill()
        }
        speculative.cancel()
        defer { visible.cancel() }
        await fulfillment(of: [done], timeout: 5)
    }
}

extension ImagePipelineTests {
    func testCloudFallbackRequiresAVisibleViewerAndIsBounded() {
        XCTAssertEqual(PhotoRequestStage.local.fallback(mode: .thumbnail, visibleViewer: false), .localProxy)
        XCTAssertEqual(PhotoRequestStage.local.fallback(mode: .thumbnail, visibleViewer: true), .localProxy)
        XCTAssertNil(PhotoRequestStage.localProxy.fallback(mode: .thumbnail, visibleViewer: false))
        XCTAssertNil(PhotoRequestStage.local.fallback(mode: .full, visibleViewer: false))
        XCTAssertEqual(PhotoRequestStage.local.fallback(mode: .full, visibleViewer: true), .cloud)
        XCTAssertNil(PhotoRequestStage.cloud.fallback(mode: .full, visibleViewer: true))
    }

    @MainActor func testDeletingAnAssetPreservesOtherRequestsAndAllowsFreshReload() async throws {
        let first = try fixture()
        let second = try fixture()
        let pipeline = ImagePipeline.shared
        let size = CGSize(width: 85, height: 85)
        let done = expectation(description: "Only the deleted photo is invalidated")
        done.expectedFulfillmentCount = 3
        let revoked = pipeline.request(first, pixels: size, mode: .thumbnail) { image in
            XCTAssertNil(image)
            done.fulfill()
        }
        let other = pipeline.request(second, pixels: size, mode: .thumbnail) { image in
            XCTAssertNotNil(image)
            done.fulfill()
        }
        pipeline.invalidate([first.id])
        let replacement = pipeline.request(first, pixels: size, mode: .thumbnail) { image in
            XCTAssertNotNil(image)
            done.fulfill()
        }
        defer { [revoked, other, replacement].forEach { $0.cancel() } }
        await fulfillment(of: [done], timeout: 5)
    }

    @MainActor func testDeletedPhotoCannotReachAReusedCellFromQueuedCacheHit() async throws {
        let item = try fixture()
        let pipeline = ImagePipeline.shared
        let size = CGSize(width: 64, height: 64)
        let warmed = expectation(description: "Thumbnail is available")
        let initial = pipeline.request(item, pixels: size, mode: .thumbnail) { image in
            XCTAssertNotNil(image)
            warmed.fulfill()
        }
        defer { initial.cancel() }
        await fulfillment(of: [warmed], timeout: 5)
        let done = expectation(description: "Cached delivery is revoked")
        let cached = pipeline.request(item, pixels: size, mode: .thumbnail) { image in
            XCTAssertNil(image)
            done.fulfill()
        }
        pipeline.invalidate([item.id])
        defer { cached.cancel() }
        await fulfillment(of: [done], timeout: 5)
    }

    @MainActor func testExistingTileUpdatesItsMetadataWithoutAnIDChange() throws {
        var item = try fixture()
        let cell = MediaCell(frame: CGRect(x: 0, y: 0, width: 90, height: 90))
        defer { cell.reset() }
        cell.configure(item, pixels: cell.bounds.size)
        let initial = cell.accessibilityLabel
        item.isFavorite = true
        cell.configure(item, pixels: cell.bounds.size)
        XCTAssertNotEqual(initial, cell.accessibilityLabel)
    }
}
