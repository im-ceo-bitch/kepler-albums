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
