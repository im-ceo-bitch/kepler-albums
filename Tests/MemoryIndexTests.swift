import Foundation
import XCTest
@testable import Albums

final class MemoryIndexTests: XCTestCase {
    private var civil: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 5 * 3_600)!
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        civil.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func file(_ id: String, when: Date?, favorite: Bool = false, video: Bool = false) -> MediaItem {
        let location = URL(fileURLWithPath: "/sample/" + id)
        return MediaItem(id: id, origin: .file(location), date: when, isVideo: video, isFavorite: favorite)
    }

    private func index(_ items: [MediaItem], viewed: [String: Date] = [:], at now: Date) -> MemoryIndex {
        MemoryIndex(items: items, viewed: viewed, now: now, calendar: civil)
    }

    func testLocalDayBoundaryAndChronologicalNavigation() {
        let now = date(2026, 1, 1, hour: 1)
        let result = index([
            file("older", when: date(2023, 1, 1, hour: 16)),
            file("newer", when: date(2025, 1, 1, hour: 0)),
            file("yesterday", when: date(2025, 12, 31, hour: 23)),
            file("today", when: date(2026, 1, 1, hour: 0)),
            file("future", when: date(2027, 1, 1)),
            file("unknown", when: nil)
        ], at: now)
        XCTAssertEqual(result.albums.first?.id, "source/memory/day/1/1")
        XCTAssertEqual(result.albums.first?.items.map(\.id), ["newer", "older"])
        XCTAssertEqual(Set(result.albums.flatMap { $0.items.map(\.id) }), ["older", "newer", "yesterday"])
        XCTAssertTrue(result.usesFileDates)
        XCTAssertFalse(result.today.isEmpty)
    }

    func testLeapDayIsNeverMislabelledAsFebruary28() {
        let leap = file("leap", when: date(2024, 2, 29))
        let commonYear = index([leap], at: date(2025, 2, 28))
        XCTAssertEqual(commonYear.albums.map(\.id), ["source/memory/month/2024/2"])
        let leapYear = index([leap], at: date(2028, 2, 29))
        XCTAssertEqual(leapYear.albums.map(\.id), ["source/memory/day/2/29"])
    }

    func testOnlyRecordedViewsCountTowardRediscovery() {
        let now = date(2026, 10, 11)
        let limit = civil.date(byAdding: .day, value: -90, to: now)!
        let items = ["never", "old", "recent", "future"].map { file($0, when: date(2020, 3, 2)) }
        let emptyHistory = index(items, at: now)
        XCTAssertFalse(emptyHistory.albums.contains { $0.id.hasSuffix("/rediscover") })
        let result = index(items, viewed: [
            "old": limit, "recent": limit.addingTimeInterval(1), "future": now.addingTimeInterval(100),
            "revoked": limit
        ], at: now)
        let revisited = result.albums.first { $0.id == "source/memory/rediscover" }
        XCTAssertEqual(revisited?.items.map(\.id), ["old"])
        XCTAssertFalse(result.albums.flatMap(\.items).contains { $0.id == "revoked" })
    }

    func testScreenshotsAndRecordingsRequireAnExplicitFavorite() {
        var capture = file("capture", when: date(2023, 1, 2))
        capture.isScreenshot = true
        var recording = file("recording", when: date(2023, 1, 3), video: true)
        recording.isScreenRecording = true
        let now = date(2026, 10, 11)
        XCTAssertTrue(index([capture, recording], at: now).albums.isEmpty)
        capture.isFavorite = true
        let visible = index([capture, recording], at: now)
        XCTAssertEqual(visible.albums.map(\.id), ["source/memory/favorites"])
        XCTAssertEqual(visible.albums.first?.items.map(\.id), ["capture"])
    }

    func testMembershipAndArtAreStableAcrossRescans() {
        let portrait = file("portrait", when: date(2020, 12, 31), favorite: true)
        let video = file("video", when: date(2021, 12, 31), video: true)
        let second = file("other", when: date(2020, 12, 10))
        let items = [video, portrait, second, portrait]
        let now = date(2026, 12, 31)
        let original = index(items, at: now)
        let reversed = index(Array(items.reversed()), at: now)
        XCTAssertEqual(original.albums.map(\.id), reversed.albums.map(\.id))
        XCTAssertEqual(original.albums.map { $0.items }, reversed.albums.map { $0.items })
        XCTAssertEqual(original.albums.first?.items.first?.id, "video")
        XCTAssertEqual(original.details["source/memory/day/12/31"]?.covers.first?.id, "portrait")
        XCTAssertEqual(original.details["source/memory/month/2020/12"]?.covers.first?.id, "other")
        for album in original.albums {
            XCTAssertEqual(original.details[album.id]?.covers, reversed.details[album.id]?.covers)
            XCTAssertEqual(Set(album.items).count, album.items.count)
        }
        XCTAssertEqual(Set(original.albums.map { $0.items }).count, original.albums.count)
    }

    func testSingleCopyDateKeepsAllDistinctFiles() {
        let sameDate = date(2025, 3, 1)
        let result = index((0..<40).map { file(String($0), when: sameDate) }, at: date(2026, 10, 2))
        XCTAssertEqual(result.albums.count, 1)
        XCTAssertEqual(result.albums.first?.items.count, 40)
    }

    func testYearHighlightsSpanDaysAndKeepFavorites() {
        let items = (1...20).flatMap { day in
            [file("a-\(day)", when: date(2025, 4, day, hour: 18)),
             file("b-\(day)", when: date(2025, 4, day, hour: 12), favorite: day.isMultiple(of: 2))]
        }
        let result = index(items, at: date(2026, 10, 10))
        let highlights = result.albums.first { $0.id == "source/memory/year/2025" }
        XCTAssertEqual(highlights?.items.count, 20)
        XCTAssertEqual(highlights?.items.prefix(2).map(\.id), ["b-20", "a-19"])
    }

    func testLargeArchiveHasBoundedHighlightsAndLocalCoverCandidates() throws {
        let start = date(2020, 1, 1)
        let items = (0..<8663).map { n in
            file("id-\(n)", when: start.addingTimeInterval(Double(n * 3_600)))
        }
        let result = index(items, at: date(2026, 12, 31))
        let highlights = try XCTUnwrap(result.albums.first { $0.id == "source/memory/year/2020" })
        XCTAssertEqual(highlights.items.count, 24)
        XCTAssertEqual(civil.component(.month, from: try XCTUnwrap(highlights.items.first?.date)), 12)
        XCTAssertEqual(civil.component(.month, from: try XCTUnwrap(highlights.items.last?.date)), 1)
        XCTAssertEqual(Set(result.albums.map(\.id)), Set(result.details.keys))
        for album in result.albums {
            let covers = try XCTUnwrap(result.details[album.id]?.covers)
            XCTAssertTrue((1...4).contains(covers.count))
            XCTAssertTrue(Set(covers).isSubset(of: Set(album.items)))
        }
    }
}
