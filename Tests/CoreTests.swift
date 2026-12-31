import Foundation
import XCTest
@testable import Albums

final class CoreTests: XCTestCase {
    private func makeItem(_ index: Int, video: Bool = false) -> MediaItem {
        MediaItem(id: "item-\(index)", origin: .file(URL(fileURLWithPath: "/sample/\(index)")),
                  date: Date(timeIntervalSinceReferenceDate: Double(index)), isVideo: video)
    }

    func testCatalogPreservesOrderAndNeverInfersAppFromFileName() {
        var item = makeItem(4)
        item.isScreenshot = true
        item.isFavorite = true
        let telegram = MediaItem(id: "other", origin: .file(URL(fileURLWithPath: "/Telegram.png")),
                                 date: nil, isVideo: false)
        let items = [item, telegram]
        let index = Catalog(SourceSnapshot(items: items))
        XCTAssertEqual(index.total, 2)
        XCTAssertEqual(index.automatic.first?.items, items)
        XCTAssertEqual(index.automatic.map(\.kind), [.all, .favorites, .screenshots])
        XCTAssertTrue(index.named.isEmpty)
        XCTAssertEqual(index.album(id: "automatic/favorites")?.items, [item])
    }

    func testEmptyCatalogAndErrorAccounting() {
        let index = Catalog(SourceSnapshot(skippedFiles: 3, readErrors: 1))
        XCTAssertEqual(index.total, 0)
        XCTAssertEqual(index.skippedFiles, 3)
        XCTAssertEqual(index.readErrors, 1)
        XCTAssertTrue(index.automatic.isEmpty)
        XCTAssertTrue(index.named.isEmpty)
    }

    func testSubtypesCanOverlapWithoutDuplicatingSourceItems() {
        var live = makeItem(1)
        live.isPortrait = true
        live.isLivePhoto = true
        var capture = makeItem(2, video: true)
        capture.isScreenRecording = true
        let index = Catalog(SourceSnapshot(items: [capture, live]))
        XCTAssertEqual(index.total, 2)
        XCTAssertEqual(index.album(id: "automatic/recordings")?.items, [capture])
        XCTAssertEqual(index.album(id: "automatic/live")?.items, [live])
        XCTAssertEqual(index.album(id: "automatic/portraits")?.items, [live])
        XCTAssertEqual(index.album(id: "automatic/videos")?.items, [capture])
    }

    func testSourceMembershipUsesStableIDsAndSearchFoldsAccents() {
        let a = SourceAlbum(id: "1", name: "İstanbul", items: [makeItem(4)])
        let b = SourceAlbum(id: "2", name: "İstanbul", items: [makeItem(8)])
        let c = SourceAlbum(id: "3", name: "Vacances à Paris", items: [makeItem(1)])
        let index = Catalog(SourceSnapshot(items: a.items + b.items + c.items, albums: [b,a,a,c]))
        XCTAssertEqual(index.named.count, 3)
        XCTAssertEqual(index.album(id: "source/1")?.items, a.items)
        XCTAssertEqual(index.album(id: "source/2")?.items, b.items)
        XCTAssertEqual(index.named.filter { $0.matches("  A PARIS ") }.map(\.id), ["source/3"])
        XCTAssertTrue(index.named.allSatisfy { $0.matches("  ") })
    }

    func testFamilyArchiveScale() {
        var items = (0..<8663).map { makeItem($0, video: $0.isMultiple(of: 5)) }
        items[3].isScreenshot = true
        let names = [SourceAlbum(id: "1", name: "Pinterest", items: Array(items.prefix(24)))]
        let index = Catalog(SourceSnapshot(items: items, albums: names))
        XCTAssertEqual(index.total, 8663)
        XCTAssertEqual(index.album(id: "automatic/videos")?.items.count, 1733)
        XCTAssertEqual(index.album(id: "automatic/photos")?.items.count, 6930)
        XCTAssertEqual(index.named.first?.items.count, 24)
        XCTAssertEqual(index.album(id: "automatic/screenshots")?.items.map(\.id), ["item-3"])
        XCTAssertEqual(Set(index.automatic[0].items.map(\.id)).count, 8663)
    }

    func testDensityBoundsAndDirection() {
        XCTAssertEqual(GridMath.columns(2, larger: true), 2)
        XCTAssertEqual(GridMath.columns(9, larger: false), 9)
        XCTAssertEqual(GridMath.columns(3, larger: false), 5)
        XCTAssertEqual(GridMath.columns(5, larger: true), 3)
    }

    func testGridPreservesVerticalAnchorForAllDensities() {
        for columns in GridMath.densities {
            for index in stride(from: 0, to: 8663, by: 7) {
                let pitch = 415.0 / Double(columns)
                let anchor = Double(index / columns) * pitch + pitch * 0.26
                let y = GridMath.anchorOffset(index: index, columns: columns, stride: pitch,
                                              fraction: 0.26, screenY: 322, minimum: 0, maximum: 400000)
                XCTAssertEqual(y, max(0, min(400000, anchor - 322)), accuracy: 0.00001)
            }
        }
        XCTAssertEqual(GridMath.anchorOffset(index: 0, columns: 3, stride: 140,
                                             fraction: 0, screenY: 30, minimum: 0, maximum: -300), 0)
    }

    func testBoundedDecode() {
        let source = CGSize(width: 2000, height: 1000)
        let target = CGSize(width: 150, height: 150)
        XCTAssertEqual(ImageSizing.maxImageEdge(source: source, target: target, mode: .thumbnail), 300)
        XCTAssertEqual(ImageSizing.maxImageEdge(source: source, target: target, mode: .full), 150)
        XCTAssertEqual(ImageSizing.target(CGSize(width: 13000, height: 8000), mode: .full).width, 3072)
        XCTAssertEqual(ImageSizing.target(.zero, mode: .thumbnail), CGSize(width: 1, height: 1))
        XCTAssertLessThanOrEqual(ImageSizing.maxImageEdge(source: CGSize(width: 50000, height: 460),
                                                          target: target, mode: .thumbnail), 375)
    }

    func testSwipeCancellationAndProjection() {
        XCTAssertTrue(ViewerMotion.accepts(CGPoint(x: 90, y: 210)))
        XCTAssertFalse(ViewerMotion.accepts(CGPoint(x: 210, y: 90)))
        XCTAssertFalse(ViewerMotion.accepts(CGPoint(x: 0, y: -10)))
        func finish(_ y: CGFloat, _ speed: CGFloat) -> Bool {
            ViewerMotion(delta: CGPoint(x: 0, y: y), speed: speed, height: 896, reducedMotion: false).shouldClose
        }
        XCTAssertFalse(finish(5, 1000))
        XCTAssertFalse(finish(250, -500))
        XCTAssertTrue(finish(90, 800))
        XCTAssertTrue(finish(220, 0))
    }

    func testReducedMotionAndAlphaLimits() {
        for height in [0, 320, 414, 568, 844, 896] {
            for y in -120...1200 {
                let result = ViewerMotion(delta: CGPoint(x: 20, y: y), speed: 0,
                                          height: CGFloat(height), reducedMotion: true)
                XCTAssertEqual(result.translation, .zero)
                XCTAssertEqual(result.scale, 1)
                XCTAssertTrue((0...1).contains(result.controlsAlpha))
                XCTAssertTrue((0...1).contains(result.backgroundAlpha))
            }
        }
    }
}

extension CoreTests {
    func testCatalogDeltaDistinguishesFavoriteChangesFromUnrelatedPhotoEdits() {
        let a = makeItem(1), b = makeItem(2)
        var favorite = a
        favorite.isFavorite = true
        let initial = Catalog(SourceSnapshot(items: [b, a]))
        let updated = Catalog(SourceSnapshot(items: [b, favorite]))
        let delta = CatalogDelta(from: initial, to: updated) { _ in 0 }
        XCTAssertTrue(delta.changed)
        XCTAssertTrue(delta.removed.isEmpty)
        XCTAssertTrue(delta.edited.isEmpty)
        let edited = CatalogDelta(from: initial, to: updated) { $0.isFavorite ? 1 : 0 }
        XCTAssertEqual(edited.edited, [a.id])
        XCTAssertFalse(CatalogDelta(from: initial, to: initial) { _ in 0 }.changed)
    }

    func testCatalogDeltaHandlesDeletionInsertionReorderAndLastAsset() {
        let a = makeItem(1), b = makeItem(2), c = makeItem(3)
        let before = Catalog(SourceSnapshot(items: [a, b]))
        let after = Catalog(SourceSnapshot(items: [c, a]))
        let mixed = CatalogDelta(from: before, to: after) { _ in 0 }
        XCTAssertTrue(mixed.changed)
        XCTAssertEqual(mixed.removed, [b.id])
        XCTAssertTrue(CatalogDelta(from: before, to: Catalog(SourceSnapshot(items: [b, a]))) { _ in 0 }.changed)
        let empty = CatalogDelta(from: after, to: Catalog(SourceSnapshot())) { _ in 0 }
        XCTAssertEqual(empty.removed, [c.id, a.id])
        XCTAssertTrue(empty.changed)
    }

    func testCatalogDeltaSeesAlbumOnlyChanges() {
        let items = [makeItem(1), makeItem(2)]
        func source(_ title: String, _ members: [MediaItem]) -> Catalog {
            Catalog(SourceSnapshot(items: items, albums: [SourceAlbum(id: "a", name: title, items: members)]))
        }
        let before = source("Travel", items)
        XCTAssertFalse(CatalogDelta(from: before, to: source("Travel", items)) { _ in 0 }.changed)
        XCTAssertTrue(CatalogDelta(from: before, to: source("Trip", items)) { _ in 0 }.changed)
        XCTAssertTrue(CatalogDelta(from: before, to: source("Travel", [items[0]])) { _ in 0 }.changed)
    }

    func testTimelineRevisionIsStableForRepeatedNavigationButChangesOnReindex() throws {
        let items = [makeItem(1), makeItem(2)]
        let index = TimelineIndex(items: items, calendar: .current)
        let id = try XCTUnwrap(index.days.first?.id)
        XCTAssertEqual(index.album(id: id)?.revision, index.revision)
        XCTAssertNotEqual(TimelineIndex(items: items, calendar: .current).album(id: id)?.revision, index.revision)
    }
}
