import Foundation
import XCTest
@testable import Albums

final class FileInspectorTests: XCTestCase {
    func testMetadataDatePreservesOffsetAndFraction() throws {
        let date = try XCTUnwrap(CaptureMetadata.exifDate("2024:02:29 05:20:33", offset: "+05:00", fraction: "125"))
        let utc = try XCTUnwrap(ISO8601DateFormatter().date(from: "2024-02-29T00:20:33Z"))
        XCTAssertEqual(date.timeIntervalSince(utc), 0.125, accuracy: 0.000_001)
        let west = CaptureMetadata.exifDate("2024:02:28 20:50:33", offset: "-03:30", fraction: nil)
        XCTAssertEqual(west, utc)
        XCTAssertNil(CaptureMetadata.exifDate("2023:02:29 00:00:00", offset: nil, fraction: nil))
        XCTAssertNil(CaptureMetadata.exifDate("2024:02:29 00:00:00", offset: "+05:65", fraction: nil))
        XCTAssertNil(CaptureMetadata.exifDate("2024-02-29 00:00:00", offset: "+05:00", fraction: nil))
        XCTAssertNil(CaptureMetadata.exifDate(nil, offset: nil, fraction: nil))
    }

    func testPairingIdentifierNormalization() {
        XCTAssertEqual(CaptureMetadata.normalizedID("  9CC41332-28D2-4D29-9853-8670B512CA50\n"),
                       "9cc41332-28d2-4d29-9853-8670b512ca50")
        XCTAssertNil(CaptureMetadata.normalizedID("  "))
        XCTAssertNil(CaptureMetadata.normalizedID("00000000-0000-0000-0000-000000000000"))
        XCTAssertNil(CaptureMetadata.normalizedID("test\u{0}id"))
        XCTAssertNil(CaptureMetadata.normalizedID(String(repeating: "a", count: 512)))
    }

    #if !SWIFT_PACKAGE
    private func fixture(_ data: Data, name: String = "frame.png") throws -> (MediaItem, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(name)
        try data.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                                              ofItemAtPath: file.path)
        let snapshot = try FolderIndex.read(root: root, lease: NSObject(), scan: SourceScan(), progress: { _ in })
        return (try XCTUnwrap(snapshot.items.first), file)
    }

    func testExactDigestOriginalPreservedAndReplacementDetected() async throws {
        let image = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        ))
        let (item, url) = try fixture(image)
        let original = try await FileInspector.inspect(item)
        XCTAssertEqual(original.bytes, 68)
        XCTAssertEqual(original.digest, "431ced6916a2a21a156e38701afe55bbd7f88969fbbfc56d7fe099d47f265460")
        XCTAssertEqual(original.typeIdentifier, "public.png")
        XCTAssertNil(original.captured)
        XCTAssertNil(original.liveID)
        XCTAssertNoThrow(try FileInspector.validate(original))
        XCTAssertEqual(try Data(contentsOf: url), image)

        // Replace the inode while keeping both the size and modification date.
        try Data(repeating: 0, count: image.count).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: try XCTUnwrap(item.date)], ofItemAtPath: url.path)
        XCTAssertThrowsError(try FileInspector.validate(original))
    }

    func testDamagedFileAndChangedFileAreRejected() async throws {
        let (corrupt, _) = try fixture(Data([1, 2, 3]))
        do {
            _ = try await FileInspector.inspect(corrupt)
            XCTFail("Damaged image was accepted")
        } catch FileInspector.Failure.invalidMedia {}

        let (stale, url) = try fixture(Data([1, 2, 3]))
        try Data([4, 5, 6, 7]).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: try XCTUnwrap(stale.date)], ofItemAtPath: url.path)
        do {
            _ = try await FileInspector.inspect(stale)
            XCTFail("Changed resource was accepted")
        } catch FileInspector.Failure.changed {}
    }

    func testCancellationBeforeOpeningAnyFile() async throws {
        let (item, _) = try fixture(Data([1]))
        let child = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await FileInspector.inspect(item)
        }
        do {
            _ = try await child.value
            XCTFail("Cancelled inspection returned an original")
        } catch is CancellationError {}
    }
    #endif
}
