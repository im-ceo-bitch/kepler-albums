import Foundation
import XCTest
@testable import Albums

final class ViewingLogTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 795_000_000)
    private func key(_ value: UInt8) -> Data { Data(repeating: value, count: 32) }
    private func item(_ id: String) -> MediaItem {
        MediaItem(id: id, origin: .file(URL(fileURLWithPath: "/test/" + id)), date: nil, isVideo: false)
    }
    func testLastViewOverwritesOneRecordAndNoFutureOrGuessedDates() {
        var log = ViewingLog()
        log.record(key(1), at: now.addingTimeInterval(-700))
        log.record(key(1), at: now)
        log.record(Data([1]), at: now)
        XCTAssertEqual(log.count, 1)
        XCTAssertEqual(log.date(for: key(1), asOf: now), now)
        XCTAssertNil(log.date(for: key(1), asOf: now.addingTimeInterval(-1)))
        XCTAssertNil(log.date(for: key(2), asOf: now))
    }
    func testOnlyCurrentItemsAreProjectedAndPersistedKeysAreOpaque() throws {
        let secret = "local-unshared-id"
        var log = ViewingLog()
        log.record(key(1), at: now)
        log.record(key(2), at: now.addingTimeInterval(-800))
        let bytes = try PropertyListEncoder().encode(log)
        let snapshot = try PropertyListDecoder().decode(ViewingLog.self, from: bytes)
        let visible = try snapshot.visibleDates([item(secret), item("new")], at: now) { key($0 == secret ? 1 : 3) }
        XCTAssertEqual(visible, [secret: now])
        XCTAssertEqual(snapshot.count, 2)
        XCTAssertNil(bytes.range(of: Data(secret.utf8)))
        XCTAssertEqual(try ViewingLog().visibleDates([item(secret)], at: now) { _ in key(1) }, [:])
    }
}
