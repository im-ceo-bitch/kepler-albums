import AVFoundation
import CoreVideo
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

    @MainActor func testUnifiedAlbumCoversKeepAllItemsFirstAndNeverRepeatPins() throws {
        var items = try fixture(count: 8)
        items.append(MediaItem(id: "video", origin: items[0].origin, date: nil, isVideo: true))
        let named = SourceAlbum(id: "sample", name: "Pinterest", items: [items[0]])
        let personal = Album(SourceAlbum(id: "personal/one", name: "Trips", items: [items[1]]))
        let catalog = Catalog(SourceSnapshot(items: items, albums: [named]))
        let covers = AlbumsHome.orderedAlbums(in: catalog, personal: [personal]) { _ in false }
        XCTAssertEqual(covers.map(\.id), ["automatic/all", "source/sample", "source/personal/one",
                                          "automatic/favorites", "automatic/photos", "automatic/videos",
                                          "automatic/screenshots"])
        let pinned = AlbumsHome.orderedAlbums(in: catalog, personal: [personal]) {
            $0.id == personal.id || $0.kind == .videos
        }
        XCTAssertEqual(pinned.prefix(3).map(\.id), ["automatic/all", personal.id, "automatic/videos"])
        XCTAssertEqual(pinned.map(\.id).sorted(), covers.map(\.id).sorted())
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
    @MainActor private func saveSyntheticScreen(_ view: UIView, name: String) throws {
        let out = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlbumsSyntheticScreens")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        XCTAssertGreaterThan(view.bounds.width, 300)
        XCTAssertGreaterThan(view.bounds.height, 300)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let screenshot = UIGraphicsImageRenderer(bounds: view.bounds, format: format).pngData { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        XCTAssertGreaterThan(screenshot.count, 4000)
        try screenshot.write(to: out.appendingPathComponent("\(name).png"), options: .atomic)
    }

    @MainActor func testNativeScreensWithAnIsolatedCatalog() async throws {
        let items = try fixture(count: 280)
        let groups = [SourceAlbum(id: "sample-a", name: L("Tashkent", "Ташкент"), items: Array(items[4..<52])),
                      SourceAlbum(id: "sample-b", name: L("Samarkand", "Самарканд"), items: Array(items[2..<37]))]
        let catalog = Catalog(SourceSnapshot(items: items, albums: groups))
        let store = LibraryStore(previewCatalog: catalog, title: L("Archive", "Архив"))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            ImagePipeline.shared.clear()
        }
        for tab in [ArchiveTab.albums, .memories, .search] {
            let host = UIHostingController(rootView: AlbumsHome(store: store, initialTab: tab))
            host.overrideUserInterfaceStyle = tab == .memories ? .dark : .light
            window.rootViewController = host
            window.isHidden = false
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(1150))
            try saveSyntheticScreen(host.view, name: String(describing: tab))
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

#if DEBUG && targetEnvironment(simulator)
/// Four seconds of a moving spot on a dark background. No audio input,
/// Photos access, networking, sample downloads or bundled media.
private enum SyntheticMovie {
    private static let width = 320
    private static let height = 240
    private enum Failure: Error { case pixelBuffer, writerInput, encoding }

    private static func frame(_ index: Int) throws -> CVReadOnlyPixelBuffer {
        var storage: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &storage)
        guard status == kCVReturnSuccess, let buffer = storage,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw Failure.pixelBuffer }
        guard let bytes = CVPixelBufferGetBaseAddress(buffer) else {
            CVPixelBufferUnlockBaseAddress(buffer, [])
            throw Failure.pixelBuffer
        }
        let pitch = CVPixelBufferGetBytesPerRow(buffer)
        let center = 36 + index * 5
        for y in 0..<height {
            let row = bytes.advanced(by: y * pitch).assumingMemoryBound(to: UInt32.self)
            let dy = y - height / 2
            for x in 0..<width {
                let dx = x - center
                row[x] = dx * dx + dy * dy < 900 ? 0xffffd279 : 0xff27233b
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return CVReadOnlyPixelBuffer(unsafeBuffer: buffer)
    }

    static func write(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        guard writer.canAdd(input) else { throw Failure.writerInput }
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
        try writer.start()
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        for index in 0..<48 {
            try await receiver.append(frame(index), with: CMTime(value: Int64(index), timescale: 12))
        }
        writer.endSession(atSourceTime: CMTime(value: 4, timescale: 1))
        receiver.finish()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.encoding }
    }
}

extension GalleryInterfaceTests {
    @MainActor private func control(_ id: String, in view: UIView) -> UIControl? {
        if view.accessibilityIdentifier == id { return view as? UIControl }
        for child in view.subviews {
            if let result = control(id, in: child) { return result }
        }
        return nil
    }

    @MainActor private func movieLayer(in layer: CALayer) -> AVPlayerLayer? {
        if let movie = layer as? AVPlayerLayer { return movie }
        for child in layer.sublayers ?? [] {
            if let result = movieLayer(in: child) { return result }
        }
        return nil
    }

    /// Poll observable conditions without blocking UIKit, the player, or async asset loading.
    @MainActor private func eventually(_ message: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw NSError(domain: "GalleryInterfaceTests", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for " + message])
            }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    @MainActor private func containsGrid(_ view: UIView, count: Int) -> Bool {
        if let grid = view as? UICollectionView, grid.accessibilityIdentifier == "archive.grid",
           grid.numberOfSections > 0, grid.numberOfItems(inSection: 0) == count,
           !grid.visibleCells.isEmpty, grid.window != nil { return true }
        for child in view.subviews where containsGrid(child, count: count) { return true }
        return false
    }

    @MainActor func testAllItemsOpensFromDefaultAlbumsAndNavigatesToDay() async throws {
        let photos = try fixture(count: 18)
        let catalog = Catalog(SourceSnapshot(items: photos))
        let store = LibraryStore(previewCatalog: catalog, title: "Fixture")
        let host = UIHostingController(rootView: AlbumsHome(store: store))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            ImagePipeline.shared.clear()
        }

        let all = try XCTUnwrap(catalog.automatic.first { $0.kind == .all })
        let timeline = TimelineIndex(items: photos, calendar: Calendar(identifier: .gregorian))
        let day = try XCTUnwrap(timeline.days.first)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(store.path.isEmpty)
        store.path = [all.id]
        try await eventually("All Items from Albums") { self.containsGrid(host.view, count: photos.count) }
        try await Task.sleep(for: .milliseconds(550))
        store.path.append(day.id)
        try await eventually("a single day within All Items") { self.containsGrid(host.view, count: day.range.count) }
        try await Task.sleep(for: .milliseconds(550))
        store.path.removeLast()
        try await eventually("return to the full grid") { self.containsGrid(host.view, count: photos.count) }
        XCTAssertEqual(store.path, [all.id])
    }

    @MainActor func testInlineMoviePlaysAndReleasesWhenPaging() async throws {
        let photos = try fixture(count: 11)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await SyntheticMovie.write(to: url)
        let movie = MediaItem(id: "test/" + url.lastPathComponent, origin: .file(url),
                              date: photos.first?.date, isVideo: true, duration: 4)
        let viewer = MediaViewerController(items: [movie] + photos, initialIndex: 0) { _ in }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = viewer
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            viewer.closeForLibraryChange()
            window.isHidden = true
            window.rootViewController = nil
            ImagePipeline.shared.clear()
        }

        try await eventually("a visible inline movie") {
            guard let page = viewer.currentPage, page.hasMovie,
                  let layer = self.movieLayer(in: page.contentView.layer) else { return false }
            return layer.isReadyForDisplay && !layer.isHidden && layer.opacity > 0 && !layer.bounds.isEmpty
        }
        let page = try XCTUnwrap(viewer.currentPage)
        let layer = try XCTUnwrap(movieLayer(in: page.contentView.layer))
        let player = try XCTUnwrap(layer.player)
        XCTAssertNil(viewer.presentedViewController)
        XCTAssertTrue(player.isMuted)
        let seek = try XCTUnwrap(control("viewer.seek", in: viewer.view) as? UISlider)
        let play = try XCTUnwrap(control("viewer.playPause", in: viewer.view) as? UIButton)
        let mute = try XCTUnwrap(control("viewer.mute", in: viewer.view) as? UIButton)
        let next = try XCTUnwrap(control("viewer.next", in: viewer.view) as? UIButton)
        try await eventually("muted autoplay and a moving playhead") {
            player.rate > 0 && player.currentTime().seconds > 0.12 && seek.value > 0 && seek.maximumValue > 3.8
        }
        XCTAssertTrue(play.isEnabled)
        let beforePause = player.currentTime().seconds
        play.sendActions(for: .touchUpInside)
        try await eventually("pause before reaching the end") {
            player.timeControlStatus == .paused && abs(player.currentTime().seconds - beforePause) < 0.4
        }
        let target: Float = beforePause < 1.5 ? 2.5 : 0.5
        seek.sendActions(for: .touchDown)
        seek.value = target
        seek.sendActions(for: .valueChanged)
        seek.sendActions(for: .touchUpInside)
        try await eventually("seek while paused") {
            abs(player.currentTime().seconds - Double(target)) < 0.12 && player.rate == 0
        }
        // The visible page changes at halfway, but a cancelled drag must
        // not rewind or resume a paused video.
        viewer.scrollViewWillBeginDragging(viewer.pager)
        viewer.pager.setContentOffset(CGPoint(x: viewer.pager.bounds.width * 0.63, y: 0), animated: false)
        viewer.pager.layoutIfNeeded()
        XCTAssertEqual(viewer.index, 1)
        viewer.pager.setContentOffset(.zero, animated: false)
        viewer.pager.layoutIfNeeded()
        viewer.scrollViewDidEndDragging(viewer.pager, willDecelerate: false)
        XCTAssertEqual(viewer.index, 0)
        XCTAssertTrue(viewer.currentPage === page)
        XCTAssertTrue(layer.player === player)
        XCTAssertEqual(player.currentTime().seconds, Double(target), accuracy: 0.12)
        XCTAssertEqual(player.rate, 0)
        mute.sendActions(for: .touchUpInside)
        try await eventually("unmute") { !player.isMuted }
        play.sendActions(for: .touchUpInside)
        try await eventually("resume from selected time") {
            player.rate > 0 && player.currentTime().seconds > Double(target) + 0.05
        }
        next.sendActions(for: .touchUpInside)
        try await eventually("a still photo and full player teardown") {
            viewer.index == 1 && viewer.currentPage?.ready == true && !page.hasMovie &&
                layer.superlayer == nil && layer.player == nil && player.currentItem == nil && player.rate == 0
        }
        XCTAssertNil(viewer.presentedViewController)
        XCTAssertFalse(try XCTUnwrap(viewer.currentPage).hasMovie)
        try saveSyntheticScreen(viewer.view, name: "viewer")
    }
}
#endif
