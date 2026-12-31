import Foundation
import XCTest
@testable import Albums

final class TimelineIndexTests: XCTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func date(_ value: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: value))
    }

    private func item(_ id: String, _ date: Date?, favorite: Bool = false, video: Bool = false) -> MediaItem {
        MediaItem(id: id, origin: .file(URL(fileURLWithPath: "/example/" + id)),
                  date: date, isVideo: video, isFavorite: favorite)
    }

    func testSparseCalendarAndExactMembershipAcrossNewYear() throws {
        let a = item("a", try date("2025-12-31T23:59:59Z"))
        let b = item("b", try date("2026-01-01T00:00:00Z"))
        let c = item("c", try date("2026-04-09T01:00:00Z"))
        let d = item("d", try date("2026-04-09T02:30:00Z"))
        let index = TimelineIndex(items: [c, b, a, d], calendar: utc)
        XCTAssertEqual(index.all.items, [d, c, b, a])
        XCTAssertEqual(index.years.map(\.range.count), [3, 1])
        XCTAssertEqual(index.months.map(\.range.count), [2, 1, 1])
        XCTAssertEqual(index.days.map(\.range.count), [2, 1, 1])
        let year = try XCTUnwrap(index.years.first)
        let months = index.children(of: year)
        XCTAssertEqual(Array(months.map(\.id)), Array(index.months.prefix(2).map(\.id)))
        let april = try XCTUnwrap(months.first)
        let day = try XCTUnwrap(index.children(of: april).first)
        XCTAssertEqual(index.album(id: day.id)?.items, [d, c])
        XCTAssertEqual(index.album(id: year.id)?.items, [d, c, b])
        XCTAssertEqual(index.album(id: april.id)?.id, april.id)
        XCTAssertEqual(index.album(id: index.all.id)?.items, index.all.items)
        XCTAssertTrue(index.children(of: day).isEmpty)
        XCTAssertNil(index.album(id: "source/memory/unknown"))
    }

    func testBoundariesUseArchiveCalendarAndLeapDay() throws {
        var tashkent = utc
        tashkent.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tashkent"))
        let a = item("a", try date("2024-02-29T18:59:59Z"))
        let b = item("b", try date("2024-02-29T19:00:00Z"))
        let local = TimelineIndex(items: [a, b], calendar: tashkent)
        let same = TimelineIndex(items: [a, b], calendar: utc)
        XCTAssertEqual(local.days.count, 2)
        XCTAssertEqual(local.months.count, 2)
        XCTAssertEqual(same.days.count, 1)
        XCTAssertEqual(same.months.count, 1)
        let day = try XCTUnwrap(local.days.last?.start)
        XCTAssertEqual(tashkent.component(.day, from: day), 29)
        XCTAssertEqual(tashkent.component(.month, from: day), 2)
    }

    func testDaylightSavingRepeatedHourAndShortDay() throws {
        var pacific = utc
        pacific.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let samples = [
            "2024-11-03T08:30:00Z", "2024-11-03T09:30:00Z",
            "2024-03-10T08:00:00Z", "2024-03-11T06:59:59Z", "2024-03-11T07:00:00Z"
        ]
        let items = try samples.map { item($0, try date($0)) }
        let result = TimelineIndex(items: items, calendar: pacific)
        XCTAssertEqual(result.days.map(\.range.count), [2, 1, 2])
        XCTAssertEqual(result.months.map(\.range.count), [2, 3])
    }

    func testUndatedAndEmptyArchiveRemainReachable() throws {
        let empty = TimelineIndex(items: [], calendar: utc)
        XCTAssertTrue(empty.years.isEmpty)
        XCTAssertTrue(empty.months.isEmpty)
        XCTAssertTrue(empty.days.isEmpty)
        XCTAssertNil(empty.containing(0, at: .days))
        let input = [item("a", nil), item("c", try date("1999-03-08T12:13:14Z")),
                     item("b", Date(timeIntervalSince1970: .nan))]
        let result = TimelineIndex(items: input, calendar: utc)
        XCTAssertEqual(result.all.items.map(\.id), ["c", "b", "a"])
        for scale in [TimelineIndex.Scale.years, .months, .days] {
            let group = try XCTUnwrap(result.periods(at: scale).last)
            XCTAssertNil(group.start)
            XCTAssertEqual(result.album(id: group.id)?.items.map(\.id), ["b", "a"])
            XCTAssertTrue(result.children(of: group).isEmpty)
            XCTAssertNil(result.containing(-1, at: scale))
            XCTAssertNil(result.containing(3, at: scale))
        }
    }

    func testCoverChoiceNeverChangesMemberOrderOrPeriodIdentity() throws {
        let base = try date("2024-06-01T12:00:00Z")
        let items = [
            item("a", base, favorite: true), item("b", base, video: true), item("c", base)
        ]
        let first = TimelineIndex(items: items, calendar: utc)
        let second = TimelineIndex(items: [item("new", base.addingTimeInterval(366 * 86400))] +
                                   Array(items.reversed()), calendar: utc)
        let day = try XCTUnwrap(first.days.first)
        XCTAssertEqual(first.all.items[day.lead].id, "a")
        XCTAssertEqual(first.album(id: day.id)?.items.map(\.id), ["c", "b", "a"])
        XCTAssertEqual(day.id, second.days.last?.id)
        XCTAssertTrue(day.id.hasPrefix("source/time/"))
        XCTAssertNotEqual(first.months.first?.id, first.years.first?.id)
        XCTAssertEqual(Set([day.lead, try XCTUnwrap(day.second), try XCTUnwrap(day.third)]).count, 3)
    }

    func testArchiveScalesPartitionAll8663ItemsAndAnchorsRoundTrip() throws {
        let end = try date("2026-12-31T21:00:00Z")
        let items = (0..<8_663).map { n in
            item("item-\(n)", end.addingTimeInterval(-Double(n) * 86400))
        }
        let index = TimelineIndex(items: Array(items.reversed()), calendar: utc)
        XCTAssertEqual(index.days.count, 8_663)
        XCTAssertEqual(index.all.items, items)
        for scale in [TimelineIndex.Scale.years, .months, .days] {
            let groups = index.periods(at: scale)
            XCTAssertEqual(groups.flatMap(\.range), Array(items.indices))
            XCTAssertEqual(Set(groups.map(\.id)).count, groups.count)
            for (position, item) in items.enumerated() {
                let offset = try XCTUnwrap(index.offset(itemID: item.id))
                XCTAssertEqual(offset, position)
                let range = try XCTUnwrap(index.containing(offset, at: scale)?.range)
                XCTAssertTrue(range.contains(position))
            }
        }
    }
}
