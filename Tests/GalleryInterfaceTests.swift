import Photos
import UIKit
import SwiftUI
import XCTest
@testable import Albums

final class GalleryInterfaceTests: XCTestCase {
    @MainActor private func fixture(count: Int) throws -> [MediaItem] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        // Original procedural swatches have distinct horizons and focal points for
        // testing aspect fill. No data is fetched from Photos or a real folder.
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = 1
        let palette: [[UInt32]] = [
            [0x759cc0, 0xfbd4b0, 0x778aa7, 0x39536c, 0x142c42],
            [0x322c65, 0xf3a4af, 0xaa6d9d, 0x543b7e, 0x1f1841],
            [0x058e9e, 0xafdad0, 0x54a69b, 0x137776, 0x143b48],
            [0xe08052, 0xfcd79d, 0xe59767, 0x9b4743, 0x532943],
            [0x425667, 0xe7dcca, 0x8c9a88, 0x536c63, 0x213b3e],
            [0x355bbb, 0xe8a2a6, 0x686da6, 0x304075, 0x1f244b]
        ]
        func color(_ rgb: UInt32) -> CGColor {
            CGColor(red: CGFloat(rgb >> 16)/255, green: CGFloat((rgb >> 8) & 255)/255,
                    blue: CGFloat(rgb & 255)/255, alpha: 1)
        }
        let artwork = UIGraphicsImageRenderer(size: CGSize(width: 720, height: 570), format: format)
        var urls: [URL] = []
        for i in 0..<min(18, count) {
            let swatch = palette[i % palette.count].map(color)
            let data = artwork.pngData { output in
                let ctx = output.cgContext
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                             colors: Array(swatch.prefix(2)) as CFArray, locations: nil) {
                    ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: 380),
                                           options: .drawsAfterEndLocation)
                }
                ctx.setFillColor(color(0xffefd6))
                let diameter = CGFloat(52 + i % 5 * 14)
                ctx.fillEllipse(in: CGRect(x: CGFloat(150 + i * 211 % 332), y: CGFloat(75 + i * 75 % 145),
                                           width: diameter, height: diameter))
                for layer in 0...2 {
                    ctx.setFillColor(swatch[layer + 2])
                    ctx.move(to: CGPoint(x: 0, y: 570))
                    for x in stride(from: 0, through: 720, by: 2) {
                        let phase = Double(i * 3 + layer * 17) + Double(x) / 100
                        let y = Double(300 + 78 * layer) + sin(phase) * 47 + cos(phase * 2.4) * 16
                        ctx.addLine(to: CGPoint(x: CGFloat(x), y: CGFloat(y)))
                    }
                    ctx.addLine(to: CGPoint(x: 720, y: 570))
                    ctx.closePath()
                    ctx.fillPath()
                }
            }
            let url = root.appendingPathComponent("sample-\(i).png")
            try data.write(to: url)
            urls.append(url)
        }
        let base = Calendar.current.date(byAdding: .year, value: -1, to: Date()) ?? Date.distantPast
        var result = [MediaItem]()
        result.reserveCapacity(count)
        let prefix = "test/" + root.lastPathComponent + "/"
        for i in 0..<count {
            let url = urls[i % urls.count]
            let date = base.addingTimeInterval(-259_200.0 * Double(i))
            var item = MediaItem(id: prefix + String(i), origin: .file(url), date: date, isVideo: false)
            item.isFavorite = (i % 11 == 1)
            item.isScreenshot = (i % 9 == 7)
            result.append(item)
        }
        return result
    }

    @MainActor func testReusedThumbnailDropsOldAccessibilityTextAndBitmap() throws {
        let items = try fixture(count: 2)
        let cell = MediaCell(frame: CGRect(x: 0, y: 0, width: 136, height: 136))
        cell.configure(items[1], pixels: cell.bounds.size)
        let label = try XCTUnwrap(cell.accessibilityLabel)
        XCTAssertTrue(label.contains(L("Favorite", "В избранном")))
        cell.prepareForReuse()
        XCTAssertNil(cell.photo.image)
        XCTAssertNil(cell.accessibilityLabel)
        cell.configure(items[0], pixels: cell.bounds.size)
        XCTAssertFalse(try XCTUnwrap(cell.accessibilityLabel).contains(L("Favorite", "В избранном")))
        cell.reset()
    }

    @MainActor func testDeepGridRestoresTheAnchorAndKeepsVisibleCellsBounded() throws {
        let items = try fixture(count: 8663)
        let controller = GridController(items: items, columns: 3, reversed: false,
                                        initialItemID: items[6203].id, onAnchor: nil, save: { _ in })
        defer { controller.close() }
        controller.view.frame = CGRect(x: 0, y: 0, width: 414, height: 896)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let grid = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        grid.layoutIfNeeded()
        XCTAssertEqual(grid.numberOfItems(inSection: 0), 8663)
        XCTAssertTrue(grid.indexPathsForVisibleItems.contains(IndexPath(item: 6203, section: 0)))
        for density in [5, 9, 3, 2] {
            controller.update(columns: density, reversed: false)
            grid.layoutIfNeeded()
            let visible = grid.indexPathsForVisibleItems
            XCTAssertFalse(visible.isEmpty)
            XCTAssertLessThan(visible.count, 220)
            XCTAssertTrue(visible.contains { abs($0.item - 6203) < 130 })
        }
        controller.update(columns: 2, reversed: true)
        grid.layoutIfNeeded()
        XCTAssertEqual(grid.contentOffset.y, 0, accuracy: 1)
    }

    @MainActor func testViewerDoesNotPagePastItsBounds() throws {
        let items = try fixture(count: 2)
        let viewer = MediaViewerController(items: items, initialIndex: 500) { _ in }
        viewer.loadViewIfNeeded()
        viewer.view.frame = CGRect(x: 0, y: 0, width: 414, height: 896)
        viewer.view.layoutIfNeeded()
        XCTAssertEqual(viewer.index, 1)
        XCTAssertFalse(viewer.accessibilityScroll(.next))
        XCTAssertEqual(viewer.pager.numberOfItems(inSection: 0), 2)
        XCTAssertEqual(viewer.pager.contentOffset.x, viewer.pager.bounds.width, accuracy: 1)
    }

    #if DEBUG && targetEnvironment(simulator)
    @MainActor func testNativeScreensWithAnIsolatedCatalog() async throws {
        let items = try fixture(count: 280)
        let groups = [SourceAlbum(id: "sample-a", name: L("Tashkent", "Ташкент"), items: Array(items[4..<52])),
                      SourceAlbum(id: "sample-b", name: L("Samarkand", "Самарканд"), items: Array(items[2..<37]))]
        let catalog = Catalog(SourceSnapshot(items: items, albums: groups))
        let store = LibraryStore(previewCatalog: catalog, title: L("Archive", "Архив"))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let out = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlbumsSyntheticScreens")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            ImagePipeline.shared.clear()
        }
        for tab in [ArchiveTab.albums, .library, .memories, .search] {
            let host = UIHostingController(rootView: AlbumsHome(store: store, initialTab: tab))
            host.overrideUserInterfaceStyle = tab == .memories ? .dark : .light
            window.rootViewController = host
            window.isHidden = false
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(1150))
            let view = try XCTUnwrap(host.view)
            XCTAssertGreaterThan(view.bounds.width, 300)
            XCTAssertGreaterThan(view.bounds.height, 300)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 2
            let screenshot = UIGraphicsImageRenderer(bounds: view.bounds, format: format).pngData { _ in
                view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
            }
            XCTAssertGreaterThan(screenshot.count, 4000)
            try screenshot.write(to: out.appendingPathComponent("\(tab).png"), options: .atomic)
        }
        XCTAssertEqual(store.catalog?.total, items.count)
        XCTAssertNil(store.collectionScope)
        XCTAssertTrue(store.path.isEmpty)
    }
    #endif
}

extension GalleryInterfaceTests {
    @MainActor func testViewerDeleteUsesOriginalThumbnailOffsetsAndHandlesEmptyState() throws {
        let items = try fixture(count: 3)
        var revealed = [Int]()
        let viewer = MediaViewerController(items: items, initialIndex: 1) { revealed.append($0) }
        viewer.loadViewIfNeeded()
        viewer.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        viewer.view.layoutIfNeeded()
        viewer.removeDeletedItem(id: items[0].id) // stale completion
        XCTAssertEqual(viewer.pager.numberOfItems(inSection: 0), 3)
        viewer.removeDeletedItem(id: items[1].id)
        XCTAssertEqual(viewer.index, 1)
        XCTAssertEqual(viewer.pager.numberOfItems(inSection: 0), 2)
        XCTAssertEqual(revealed.last, 2)
        viewer.removeDeletedItem(id: items[2].id)
        XCTAssertEqual(viewer.index, 0)
        XCTAssertEqual(viewer.pager.numberOfItems(inSection: 0), 1)
        XCTAssertEqual(revealed.last, 0)
        viewer.removeDeletedItem(id: items[0].id)
        XCTAssertEqual(viewer.pager.numberOfItems(inSection: 0), 0)
        XCTAssertEqual(viewer.index, 0)
        XCTAssertFalse(viewer.accessibilityScroll(.next))
    }

    @MainActor func testGridReplacesDataToEmptyAndBackWithoutResettingTheController() throws {
        let items = try fixture(count: 20)
        let controller = GridController(items: items, columns: 3, reversed: false,
                                        initialItemID: nil, onAnchor: nil, save: { _ in })
        defer { controller.close() }
        controller.view.frame = CGRect(x: 0, y: 0, width: 414, height: 896)
        controller.view.layoutIfNeeded()
        let grid = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        controller.replaceItems([], revision: UUID())
        XCTAssertEqual(grid.numberOfItems(inSection: 0), 0)
        controller.replaceItems(Array(items.dropFirst()), revision: UUID())
        XCTAssertEqual(grid.numberOfItems(inSection: 0), 19)
    }

    @MainActor func testMutationRejectsFileFixturesAndEmptyBatches() throws {
        let files = try fixture(count: 1)
        XCTAssertThrowsError(try PhotoMutations.identifiers([]))
        XCTAssertThrowsError(try PhotoMutations.identifiers(files)) {
            XCTAssertEqual($0 as? LibraryWriteError, .stale)
        }
    }

    func testSystemCancellationIsDistinctFromFailedPhotoWrite() {
        let code = PHPhotosError.Code.userCancelled.rawValue
        XCTAssertTrue(PhotoMutations.cancelled(NSError(domain: PHPhotosErrorDomain, code: code)))
        XCTAssertTrue(PhotoMutations.cancelled(CocoaError(.userCancelled)))
        XCTAssertTrue(PhotoMutations.cancelled(CancellationError()))
        XCTAssertFalse(PhotoMutations.cancelled(NSError(domain: "Other", code: code)))
        XCTAssertFalse(PhotoMutations.cancelled(LibraryWriteError.permission))
    }

    #if DEBUG && targetEnvironment(simulator)
    @MainActor func testPreviewCannotWriteToRealPhotosLibrary() async throws {
        let items = try fixture(count: 1)
        let store = LibraryStore(previewCatalog: Catalog(SourceSnapshot(items: items)), title: "Fixture")
        do {
            _ = try await store.deleteFromLibrary(items)
            XCTFail("Expected preview writes to be rejected")
        } catch {
            XCTAssertEqual(error as? LibraryWriteError, .permission)
        }
        XCTAssertFalse(store.deleting)
        XCTAssertFalse(store.writing)
        XCTAssertEqual(store.catalog?.total, 1)
    }
    #endif
}
