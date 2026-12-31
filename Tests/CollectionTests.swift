import Foundation
import XCTest
@testable import Albums

final class CollectionTests: XCTestCase {
    private func digest(_ n: Int) -> Data {
        var bytes = Data(repeating: 0, count: 32)
        bytes[0] = UInt8(truncatingIfNeeded: n)
        bytes[1] = UInt8(truncatingIfNeeded: n >> 8)
        return bytes
    }

    private func file(_ n: Int) -> MediaItem {
        MediaItem(id: "private-id-\(n)",
                  origin: .file(URL(fileURLWithPath: "/private/Example/Telegram-\(n).jpg")),
                  date: nil, isVideo: false)
    }

    func testRoundTripAndRenamePreserveStableIdentity() throws {
        var book = CollectionBook()
        try book.apply(.create("  Лето  2026 \n"), members: [digest(4), digest(9)])
        let entry = try XCTUnwrap(book.entries.first)
        XCTAssertEqual(entry.title, "Лето 2026")
        XCTAssertTrue(entry.albumID.hasPrefix("source/personal/"))
        try book.apply(.rename(entry.albumID, "Самарканд"))
        let bytes = try PropertyListEncoder().encode(book)
        let decoded = try PropertyListDecoder().decode(CollectionBook.self, from: bytes)
        try decoded.check()
        XCTAssertEqual(decoded.entries.first?.albumID, entry.albumID)
        XCTAssertEqual(decoded.entries.first?.members, entry.members)
        XCTAssertEqual(decoded.entries.first?.title, "Самарканд")
    }

    func testDuplicateOrInvalidNameDoesNotChangeBook() throws {
        var book = CollectionBook()
        try book.apply(.create("Telegram"))
        try book.apply(.create("Vacation"))
        let original = book
        let id = try XCTUnwrap(original.entries.last?.albumID)
        for name in [" \n ", "teLeGram", "/raw/path", "A\u{0000}B", String(repeating: "x", count: 65)] {
            XCTAssertThrowsError(try book.apply(.create(name)))
            XCTAssertThrowsError(try book.apply(.rename(id, name)))
            XCTAssertEqual(original, book)
        }
        XCTAssertThrowsError(try book.apply(.delete("source/system")))
        XCTAssertThrowsError(try book.apply(.add(id), members: [Data("raw-path".utf8)]))
        XCTAssertEqual(original, book)
    }

    func testRemovingAndDeletingCannotAffectOtherMemberships() throws {
        var book = CollectionBook()
        try book.apply(.create("First"), members: [digest(1)])
        try book.apply(.create("Second"), members: [digest(1)])
        let index = [file(1).id: digest(1), file(2).id: digest(2)]
        let ordered = [file(2), file(1)]
        let id = try XCTUnwrap(book.entries.first?.albumID)
        for _ in 0..<3 { try book.apply(.add(id), members: [digest(1), digest(2)]) }
        let groups = book.project(ordered, keys: index)
        XCTAssertEqual(groups.map(\.items), [ordered, [file(1)]])
        XCTAssertEqual(groups.first?.id, id)
        try book.apply(.remove(id), members: [digest(1), digest(2)])
        XCTAssertEqual(book.project(ordered, keys: index).map(\.items), [[], [file(1)]])
        try book.apply(.delete(id))
        XCTAssertEqual(book.project(ordered, keys: index).map(\.items), [[file(1)]])
        XCTAssertEqual(ordered.count, 2)
    }

    func testLimitedAccessNeverErasesHiddenMemberships() throws {
        var book = CollectionBook()
        try book.apply(.create("Trips"), members: [digest(1), digest(2)])
        let id = try XCTUnwrap(book.entries.first?.albumID)
        let partial = book.project([file(2)], keys: [file(2).id: digest(2)])
        XCTAssertEqual(partial.first?.items, [file(2)])
        try book.apply(.remove(id), members: [digest(2)])
        let full = book.project([file(2), file(1)], keys: [file(1).id: digest(1), file(2).id: digest(2)])
        XCTAssertEqual(full.first?.items, [file(1)])
    }

    func testSourceHintsRequireNamedMembershipNotFilenames() {
        let items = [file(1), file(2)]
        XCTAssertTrue(CollectionNames.sourceHints(in: Catalog(SourceSnapshot(items: items)).named).isEmpty)
        let a = SourceAlbum(id: "photos", name: "2026/Telegram", items: [items[1]])
        let b = SourceAlbum(id: "other", name: "Telegram archive", items: [items[0]])
        let groups = CollectionNames.sourceHints(in: Catalog(SourceSnapshot(items: items, albums: [a,b])).named)
        XCTAssertEqual(groups["Telegram"], [items[1].id])
        XCTAssertNil(CollectionNames.suggestion(forSource: "Telegram.jpg"))
    }

    func testRangeSelectionCanReverseAndCancelWithoutLosingOtherSelections() {
        let add = SelectionSweep(original: [0,4,8], start: 2, count: 9)
        XCTAssertEqual(add.updated(through: 6), [0,2,3,4,5,6,8])
        XCTAssertEqual(add.updated(through: 3), [0,2,3,4,8])
        XCTAssertEqual(add.updated(through: -5), [0,1,2,4,8])
        XCTAssertEqual(add.original, [0,4,8])
        let remove = SelectionSweep(original: [0,4,5,8], start: 5, count: 9)
        XCTAssertEqual(remove.updated(through: 50), [0,4])
        XCTAssertEqual(remove.updated(through: 3), [0,8])
        XCTAssertTrue(SelectionSweep(original: [], start: 0, count: 0).updated(through: 4).isEmpty)
    }

    func testLargeArchiveAndPartialRecovery() throws {
        let ordered = (0..<8663).map(file)
        var index = [String: Data]()
        for (i, media) in ordered.enumerated() { index[media.id] = digest(i) }
        var book = CollectionBook()
        try book.apply(.create("Archive"), members: Set(index.values))
        let data = try PropertyListEncoder().encode(book)
        XCTAssertNil(data.range(of: Data("private-id-".utf8)))
        XCTAssertNil(data.range(of: Data("/private/Example".utf8)))
        XCTAssertEqual(book.project(Array(ordered.prefix(55)), keys: index).first?.items.count, 55)
        XCTAssertEqual(book.project(ordered, keys: index).first?.items, ordered)
    }

    #if !SWIFT_PACKAGE
    func testIdentityIsStableAcrossRescansAndScopedBySource() {
        let sourceA = CollectionIdentity.scope("folder A")
        let sourceB = CollectionIdentity.scope("folder B")
        let current = file(1)
        let rescanned = MediaItem(id: "changed timestamp", origin: current.origin, date: Date(), isVideo: false)
        let hash = CollectionIdentity.member(current, scope: sourceA)
        XCTAssertEqual(hash.count, 32)
        XCTAssertEqual(hash, CollectionIdentity.member(rescanned, scope: sourceA))
        XCTAssertNotEqual(hash, CollectionIdentity.member(current, scope: sourceB))
        XCTAssertNotEqual(hash, CollectionIdentity.member(file(2), scope: sourceA))
    }
    #endif
}
