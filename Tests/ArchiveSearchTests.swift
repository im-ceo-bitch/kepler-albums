import Foundation
import XCTest
@testable import Albums

final class ArchiveSearchTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 5 * 3_600)!
        return calendar
    }

    private func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    private func asset(_ id: Int, _ date: Date? = nil, name: String? = nil, video: Bool = false) -> MediaItem {
        let url = URL(fileURLWithPath: "/neversearch/").appendingPathComponent(name ?? "IMG_\(id).jpg")
        return MediaItem(id: "private-key-\(id)", origin: .file(url), date: date, isVideo: video)
    }

    private func named(_ id: String, _ title: String, _ items: [MediaItem]) -> Album {
        Album(SourceAlbum(id: id, name: title, items: items))
    }

    private func index(_ items: [MediaItem], albums: [Album] = []) -> ArchiveSearch {
        ArchiveSearch(items: items, albums: albums, now: day(2024, 3, 1), calendar: calendar)
    }

    func testMonthFormsCalendarDayAndLeapYear() async throws {
        let first = asset(1, day(2024, 2, 29))
        let second = asset(2, day(2024, 2, 28))
        let third = asset(3, day(2023, 2, 28))
        let search = index([first, second, third, asset(4)])
        XCTAssertEqual(search.yearCovers["2024"], first)
        XCTAssertEqual(search.yearCovers["2023"], third)
        for phrase in ["29.02.2024", "2024-02-29", "29 февраля 2024", "February 29, 2024", "вчера"] {
            let hits = try await search.search(phrase)
            XCTAssertEqual(hits.media?.items, [first], phrase)
        }
        for phrase in ["2024-02", "02.2024", "ФЕВРАЛЬ 2024", "2024 feb"] {
            let hits = try await search.search(phrase)
            XCTAssertEqual(hits.media?.items, [first, second], phrase)
        }
        for phrase in ["29.02.2023", "2024-00-29", "2024-13-01", "29 February 2023", "today"] {
            let hits = try await search.search(phrase)
            XCTAssertTrue(hits.isEmpty, phrase)
        }
    }

    func testLocalDayBoundaryAndDateQueriesExcludeUndatedFiles() async throws {
        let midnight = calendar.startOfDay(for: day(2024, 3, 1))
        let first = asset(1, midnight)
        let second = asset(2, midnight.addingTimeInterval(-1))
        let missing = asset(3, nil, name: "2024.jpg")
        let search = index([first, second, missing])
        for phrase in ["today", "Сегодня", "1 марта 2024", "01/03/2024"] {
            let hits = try await search.search(phrase)
            XCTAssertEqual(hits.media?.items, [first], phrase)
        }
        let yesterday = try await search.search("yesterday")
        XCTAssertEqual(yesterday.media?.items, [second])
        let year = try await search.search("2024")
        XCTAssertEqual(year.media?.items, [first, second])
    }

    func testFoldedFileNameIsSearchableWithoutThePathOrPrivateIdentifier() async throws {
        let file = asset(1, nil, name: "Météo 0234.HEIC")
        let search = index([file])
        XCTAssertTrue(search.hasFiles)
        for phrase in ["meteo", "ÉTÉ", "0234", "0234.heic", "MÉtÉo   heic"] {
            let hits = try await search.search(phrase)
            XCTAssertEqual(hits.media?.items, [file], phrase)
            XCTAssertTrue(hits.albums.isEmpty)
            XCTAssertTrue(hits.media?.id.hasPrefix("source/search/") == true)
            XCTAssertFalse(hits.media?.id.contains(phrase) == true)
        }
        for phrase in ["neversearch", "private-key", "  \n ", "2022"] {
            let hits = try await search.search(phrase)
            XCTAssertTrue(hits.isEmpty, phrase)
        }
    }

    func testNamesAndMultipleFiltersApplyToSameItemInSourceOrder() async throws {
        var first = asset(1, day(2025, 5, 12), video: true)
        first.isFavorite = true
        let second = asset(2, day(2025, 5, 12))
        let third = asset(3, day(2025, 5, 12), video: true)
        let media = [first, second, third]
        let search = index(media, albums: [
            named("A", "Поездки/İstanbul", [third, second, first]),
            named("B", "Telegram", [first, second]),
            named("C", "Telegram", [third]),
            named("D", "Семья", [second, third])
        ])
        for phrase in ["май 2025 telegram video", "ISTANBUL 12 мая видео", "telegram   videos may"] {
            let hits = try await search.search(phrase)
            XCTAssertEqual(hits.media?.items, [first, third], phrase)
            XCTAssertTrue(hits.albums.isEmpty)
        }
        let favorite = try await search.search("telegram 2025 избранное")
        XCTAssertEqual(favorite.media?.items, [first])
        let named = try await search.search("TELEGRAM")
        XCTAssertEqual(named.albums.map(\.id), ["source/B", "source/C"])
        XCTAssertEqual(named.media?.items, media)
        let intersect = try await search.search("семья поездки видео")
        XCTAssertEqual(intersect.media?.items, [third])
    }

    func testSubtypeShortcutsAreBackedByFlags() async throws {
        var first = asset(1)
        first.isScreenshot = true
        var second = asset(2, video: true)
        second.isScreenRecording = true
        var third = asset(3)
        third.isLivePhoto = true
        third.isPortrait = true
        third.isFavorite = true
        let deceptive = asset(4, name: "Screenshot.jpg")
        let search = index([first, second, third, deceptive])
        for (phrase, expected) in [
            ("Screenshots", first), ("Снимки экрана", first),
            ("Screen Recordings", second), ("записи экрана", second),
            ("портреты", third), ("live photos", third), ("избранное Live", third)
        ] {
            let hits = try await search.search(phrase)
            XCTAssertEqual(hits.media?.items, [expected], phrase)
        }
        for shortcut in search.suggestions {
            let hits = try await search.search(shortcut.text)
            XCTAssertFalse(hits.isEmpty, shortcut.text)
        }
    }

    func testNamedAlbumsAreReprojectedIntoCurrentVisibleScope() async throws {
        let stale = asset(1, name: "outdated.jpg")
        let fresh = asset(1, name: "current.jpg")
        let hidden = asset(2, name: "revoked.jpg")
        let overlapping = named("personal/a", "Семья", [hidden, stale, stale])
        let search = index([fresh, fresh], albums: [
            overlapping, overlapping, named("personal/b", "Secret", [hidden]), Album(.all, [stale, hidden])
        ])
        XCTAssertEqual(search.count, 1)
        let hits = try await search.search("семья")
        XCTAssertEqual(hits.albums.map(\.id), ["source/personal/a"])
        XCTAssertEqual(hits.albums.first?.items.count, 1)
        let visible = try XCTUnwrap(hits.albums.first?.items.first)
        guard case .file(let url) = visible.origin else { return XCTFail("Expected file") }
        XCTAssertEqual(url.lastPathComponent, "current.jpg")
        for text in ["secret", "revoked", "outdated"] {
            let results = try await search.search(text)
            XCTAssertTrue(results.isEmpty)
        }
    }

    func testArchiveScaleAndRepeatedQueriesKeepDistinctResultIDs() async throws {
        let date = day(2021, 9, 1)
        let items = (0..<8_663).map { asset($0, date, video: $0.isMultiple(of: 3)) }
        let even = items.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? $0.element : nil }
        let search = index(items, albums: [named("1", "Pinterest", even)])
        let first = try await search.search("Pinterest 2021 видео")
        let again = try await search.search("Pinterest 2021 видео")
        XCTAssertEqual(first.media?.items, even.filter(\.isVideo))
        XCTAssertEqual(first.media?.items, again.media?.items)
        XCTAssertNotEqual(first.media?.id, again.media?.id)
        XCTAssertEqual(search.count, 8_663)
    }

    func testUndatedArchiveStillOffersResultsAndCameraSequenceSearch() async throws {
        let image = asset(10, name: "IMG_5799.heic")
        let badTime = asset(11, Date(timeIntervalSinceReferenceDate: .infinity))
        let archive = index([image, badTime])
        XCTAssertFalse(archive.suggestions.isEmpty)
        for phrase in ["без даты", "undated", "Фото без даты"] {
            let hits = try await archive.search(phrase)
            XCTAssertEqual(hits.media?.items, [image, badTime], phrase)
        }
        let hits = try await archive.search("5799")
        XCTAssertEqual(hits.media?.items, [image])
    }

    func testPrecancelledQueryDoesNotPublishResults() async throws {
        let search = index([asset(1)])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await search.search("IMG")
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled query returned results")
        } catch is CancellationError {}
    }
}
