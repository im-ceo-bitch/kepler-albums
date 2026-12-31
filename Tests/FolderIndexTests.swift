import Foundation
import XCTest
@testable import Albums

/// Exercises the metadata reader inside the test sandbox. No picker, PhotoKit
/// authorization, network access or private photographs are required.
final class FolderIndexTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    @discardableResult
    private func write(_ path: String, in root: URL, bytes: Data? = nil, date: Date? = nil) throws -> URL {
        let file = root.appendingPathComponent(path)
        let parent = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        // A 1×1 PNG. Tests exercise indexing and file dates, not image decoding.
        let png = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        ))
        try (bytes ?? png).write(to: file)
        if let date {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        return file
    }

    private func read(_ root: URL, lease: NSObject = NSObject()) throws -> SourceSnapshot {
        try FolderIndex.read(root: root, lease: lease, scan: SourceScan(), progress: { _ in })
    }

    func testNestedAlbumMembershipOrderAndReadOnlyScan() throws {
        let root = try temporaryFolder()
        let first = Date(timeIntervalSince1970: 1_600_000_000)
        let original = try write("2025/Trip/frame.png", in: root, date: first)
        let before = try Data(contentsOf: original)
        try write("2026/Trip/frame.png", in: root, date: first.addingTimeInterval(60))
        try write("2026/Trip/frame 2.png", in: root, date: first.addingTimeInterval(60))
        try write("Top level.png", in: root, date: first.addingTimeInterval(120))

        let result = try read(root)
        XCTAssertEqual(result.items.count, 4)
        XCTAssertEqual(Set(result.items.map(\.id)).count, 4)
        XCTAssertEqual(result.albums.map(\.name), ["2025/Trip", "2026/Trip"])
        XCTAssertEqual(result.albums.map { $0.items.count }, [1, 2])
        XCTAssertEqual(result.items.first?.date, first.addingTimeInterval(120))
        XCTAssertEqual(result.items.last?.date, first)
        let later = try XCTUnwrap(result.albums.last)
        XCTAssertEqual(later.items, Array(result.items.dropFirst().dropLast()))
        XCTAssertEqual(try read(root).items.map(\.id), result.items.map(\.id))
        XCTAssertEqual(try Data(contentsOf: original), before)
        XCTAssertEqual(try original.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, first)
    }

    func testUnknownSidecarHiddenMediaAndEmptyFiles() throws {
        let root = try temporaryFolder()
        try write("Still.PNG", in: root)
        // Header only. The scanner determines a candidate's type without reading its contents.
        try write("Clip.MOV", in: root, bytes: Data([0, 0, 0, 12, 102, 116, 121, 112, 113, 116, 32, 32]))
        try write(".hidden.png", in: root)
        try write(".private/hidden.png", in: root)
        try write("Still.AAE", in: root, bytes: Data("<plist/>".utf8))
        try write("empty.png", in: root, bytes: Data())

        let result = try read(root)
        XCTAssertEqual(result.items.count, 2)
        XCTAssertEqual(result.items.filter(\.isVideo).count, 1)
        XCTAssertTrue(result.albums.isEmpty)
        XCTAssertEqual(result.skippedFiles, 1)
        XCTAssertEqual(result.readErrors, 1)
    }

    func testSymlinksDoNotEscapeSelectedDirectory() throws {
        let root = try temporaryFolder()
        let outside = try temporaryFolder()
        let outsideFile = try write("secret.png", in: outside)
        try write("visible.png", in: root)
        let link = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias.png"),
                                                  withDestinationURL: outsideFile)
        let result = try read(root)
        XCTAssertEqual(result.items.count, 1)
        guard let item = result.items.first, case .file(let file) = item.origin else {
            return XCTFail("Expected the local file")
        }
        XCTAssertEqual(file.lastPathComponent, "visible.png")
        XCTAssertTrue(result.albums.isEmpty)
        XCTAssertThrowsError(try read(link))
    }

    func testEmptyFolderIsDifferentFromAFileOrMissingDirectory() throws {
        let root = try temporaryFolder()
        let empty = try read(root)
        XCTAssertTrue(empty.items.isEmpty)
        XCTAssertTrue(empty.albums.isEmpty)
        XCTAssertEqual(empty.readErrors, 0)
        let file = try write("single.png", in: root)
        XCTAssertThrowsError(try read(file))
        XCTAssertThrowsError(try read(root.appendingPathComponent("missing")))
    }

    func testFileItemRetainsLeaseAndRevisionChangesOnReplacement() throws {
        let root = try temporaryFolder()
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        try write("single.png", in: root, date: date)
        var lease: NSObject? = NSObject()
        let retained = { [weak lease] in lease }
        var item = try read(root, lease: XCTUnwrap(lease)).items.first
        lease = nil
        XCTAssertNotNil(retained())
        XCTAssertTrue(item?.accessLease === retained())
        let previous = try XCTUnwrap(item?.id)
        item = nil
        XCTAssertNil(retained())

        try write("single.png", in: root, date: date.addingTimeInterval(60))
        let current = try XCTUnwrap(read(root).items.first?.id)
        XCTAssertNotEqual(previous, current)
    }

    func testPrecancelledScanDoesNotReadOrReportProgress() throws {
        let root = try temporaryFolder()
        let scan = SourceScan()
        XCTAssertNoThrow(try scan.check())
        scan.cancel()
        scan.cancel()
        XCTAssertTrue(scan.isCancelled)
        XCTAssertThrowsError(try FolderIndex.read(root: root, lease: NSObject(), scan: scan,
                                                  progress: { _ in XCTFail("Unexpected progress") })) {
            XCTAssertTrue($0 is CancellationError)
        }
    }

    func testCancellationAtFirstProgressBoundaryDiscardsPartialSnapshot() throws {
        let root = try temporaryFolder()
        for i in 0..<130 { try write("\(i).png", in: root) }
        let scan = SourceScan()
        XCTAssertThrowsError(try FolderIndex.read(root: root, lease: NSObject(), scan: scan, progress: { count in
            XCTAssertEqual(count, 128)
            scan.cancel()
        })) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertTrue(scan.isCancelled)
        XCTAssertEqual(try read(root).items.count, 130)
    }
}
