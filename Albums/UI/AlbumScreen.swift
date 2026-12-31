import SwiftUI
import UIKit

struct AlbumScreen: View {
    let album: Album
    @ObservedObject var personal: PersonalAlbums
    var importSelection: (([MediaItem]) -> Void)? = nil
    @AppStorage("gridDensity") private var density = 3
    @State private var oldestFirst = false

    var body: some View {
        MediaGrid(items: album.items, density: $density, oldestFirst: oldestFirst)
            .id(album.id.hasPrefix("source/personal/") ? personal.revision.uuidString : album.id)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(verbatim: album.title).font(.headline).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: album.items.count.formatted()).font(.caption).foregroundStyle(.secondary)
                    }.accessibilityElement(children: .combine)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    OrganizeButton(album: album, personal: personal, importSelection: importSelection, oldestFirst: oldestFirst)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            density = GridMath.columns(density, larger: true)
                        } label: {
                            Label(L("Zoom in", "Крупнее"), systemImage: "plus.magnifyingglass")
                        }.disabled(density == GridMath.densities.first)
                        Button {
                            density = GridMath.columns(density, larger: false)
                        } label: {
                            Label(L("Zoom out", "Мельче"), systemImage: "minus.magnifyingglass")
                        }.disabled(density == GridMath.densities.last)
                        Picker(L("Order", "Сортировка"), selection: $oldestFirst) {
                            Text(L("Newest first", "Сначала новые")).tag(false)
                            Text(L("Oldest first", "Сначала старые")).tag(true)
                        }
                    } label: { Image(systemName: "slider.horizontal.3") }
                    .accessibilityLabel(L("Grid options", "Вид сетки"))
                }
            }
    }
}

struct MediaGrid: UIViewControllerRepresentable {
    let items: [MediaItem]
    @Binding var density: Int
    let oldestFirst: Bool
    var initialItemID: String? = nil
    var onAnchor: ((String) -> Void)? = nil
    var onViewing: ((Bool) -> Void)? = nil

    func makeUIViewController(context: Context) -> GridController {
        let binding = $density
        return GridController(items: items, columns: density, reversed: oldestFirst,
                              initialItemID: initialItemID, onAnchor: onAnchor) {
            binding.wrappedValue = $0
        }
    }
    func updateUIViewController(_ controller: GridController, context: Context) {
        controller.onAnchor = onAnchor
        controller.onViewing = onViewing
        controller.update(columns: density, reversed: oldestFirst)
    }
    static func dismantleUIViewController(_ controller: GridController, coordinator: Void) {
        controller.close()
    }
}

/// All cell frames are derived from row arithmetic. No array of thousands of
/// layout objects is rebuilt while the grid changes density.
private final class SquareLayout: UICollectionViewLayout {
    var columns = 3
    private(set) var width: CGFloat = 0
    private(set) var pitch: CGFloat = 0
    private var count = 0
    private var gap: CGFloat { columns >= 9 ? 0.5 : 1 }

    override func prepare() {
        super.prepare()
        guard let cv = collectionView else { return }
        count = cv.numberOfItems(inSection: 0)
        width = cv.bounds.width
        pitch = (width + gap) / CGFloat(columns)
    }

    override var collectionViewContentSize: CGSize {
        let rows = (count + columns - 1) / columns
        return CGSize(width: width, height: max(0, CGFloat(rows) * pitch - gap))
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard pitch > 0, count > 0, rect.minY.isFinite, rect.maxY.isFinite else { return [] }
        let first = Int(min(CGFloat(count), max(0, floor(rect.minY / pitch)))) * columns
        let end = min(count, Int(max(0, min(CGFloat(count), ceil(rect.maxY / pitch)))) * columns)
        guard first < end else { return [] }
        return (first..<end).compactMap { layoutAttributesForItem(at: IndexPath(item: $0, section: 0)) }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.item < count else { return nil }
        let column = indexPath.item % columns
        let row = indexPath.item / columns
        let attr = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        attr.frame = CGRect(x: CGFloat(column) * pitch, y: CGFloat(row) * pitch,
                            width: max(0, pitch - gap), height: max(0, pitch - gap))
        return attr
    }

    override func shouldInvalidateLayout(forBoundsChange bounds: CGRect) -> Bool {
        bounds.width != width
    }
    override var flipsHorizontallyInOppositeLayoutDirection: Bool { true }
}

final class GridController: UIViewController, UICollectionViewDelegate,
    UICollectionViewDataSource, UICollectionViewDataSourcePrefetching {
    private let layout = SquareLayout()
    private lazy var grid = UICollectionView(frame: .zero, collectionViewLayout: layout)
    private var items: [MediaItem]
    private let saveDensity: (Int) -> Void
    var onAnchor: ((String) -> Void)?
    var onViewing: ((Bool) -> Void)?
    private var pendingAnchor: String?
    private var reversed: Bool
    private var warm = Set<IndexPath>()
    private let dateBadge = UILabel()
    private var lastDateKey: Int?
    private var badgeTask: Task<Void, Never>?
    private var previousWidth: CGFloat = 0
    private var pixels: CGSize {
        let edge = max(2, (layout.pitch - 0.5) * traitCollection.displayScale)
        return CGSize(width: edge, height: edge)
    }

    init(items: [MediaItem], columns: Int, reversed: Bool, initialItemID: String?,
         onAnchor: ((String) -> Void)?, save: @escaping (Int) -> Void) {
        self.items = reversed ? Array(items.reversed()) : items
        self.pendingAnchor = initialItemID
        self.onAnchor = onAnchor
        self.reversed = reversed
        self.saveDensity = save
        super.init(nibName: nil, bundle: nil)
        layout.columns = GridMath.densities.contains(columns) ? columns : 3
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        grid.backgroundColor = .systemBackground
        grid.contentInsetAdjustmentBehavior = .never
        grid.alwaysBounceVertical = true
        grid.dataSource = self
        grid.delegate = self
        grid.prefetchDataSource = self
        grid.register(MediaCell.self, forCellWithReuseIdentifier: "media")
        grid.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        view.addSubview(grid)

        dateBadge.adjustsFontForContentSizeCategory = true
        dateBadge.font = .preferredFont(forTextStyle: .subheadline)
        dateBadge.layer.cornerCurve = .continuous
        dateBadge.clipsToBounds = true
        dateBadge.textAlignment = .center
        dateBadge.backgroundColor = .black.withAlphaComponent(0.70)
        dateBadge.textColor = .white
        dateBadge.alpha = 0
        dateBadge.isAccessibilityElement = false
        view.addSubview(dateBadge)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard view.bounds.width > 1, view.bounds.height > 1 else { return }
        let changed = previousWidth != view.bounds.width
        let top = max(0, grid.contentOffset.y)
        let first = Int(top / max(1, layout.pitch)) * layout.columns
        previousWidth = view.bounds.width
        if changed { stopWarming() }
        grid.frame = view.bounds
        if changed {
            layout.invalidateLayout()
            grid.layoutIfNeeded()
            let restored = pendingAnchor.flatMap { id in items.firstIndex { $0.id == id } }
            pendingAnchor = nil
            reposition(index: restored ?? first, fraction: 0, screenY: 0)
            refreshImages()
        }
    }

    func update(columns: Int, reversed: Bool) {
        if self.reversed != reversed {
            if isViewLoaded { stopWarming() }
            self.reversed = reversed
            items.reverse()
            if isViewLoaded {
                grid.reloadData()
                grid.setContentOffset(.zero, animated: false)
                dateBadge.alpha = 0
                lastDateKey = nil
            }
        }
        guard layout.columns != columns, GridMath.densities.contains(columns) else { return }
        if !isViewLoaded || grid.bounds.width <= 1 { layout.columns = columns; return }
        resize(columns, at: CGPoint(x: grid.bounds.midX, y: grid.bounds.midY))
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        guard gesture.state == .changed else { return }
        let grow = gesture.scale > 1.24
        guard grow || gesture.scale < 0.80 else { return }
        let value = GridMath.columns(layout.columns, larger: grow)
        gesture.scale = 1
        guard value != layout.columns else { return }
        resize(value, at: gesture.location(in: grid), trackAnchor: true)
        saveDensity(value)
    }

    private func resize(_ columns: Int, at point: CGPoint, trackAnchor: Bool = false) {
        guard layout.pitch > 0, !items.isEmpty else { return }
        let row = Int(max(0, point.y) / layout.pitch)
        let column = max(0, min(layout.columns - 1, Int(point.x / layout.pitch)))
        let index = min(items.count - 1, grid.indexPathForItem(at: point)?.item ?? row * layout.columns + column)
        if trackAnchor { onAnchor?(items[index].id) }
        let fraction = point.y / layout.pitch - CGFloat(row)
        let screenY = point.y - grid.contentOffset.y
        stopWarming()
        let changes = {
            self.layout.columns = columns
            self.layout.invalidateLayout()
            self.grid.layoutIfNeeded()
            self.reposition(index: index, fraction: fraction, screenY: screenY)
            self.refreshImages()
        }
        if UIAccessibility.isReduceMotionEnabled || grid.window == nil { changes() }
        else {
            UIView.transition(with: grid, duration: 0.17,
                              options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState],
                              animations: changes)
        }
    }

    private func reposition(index: Int, fraction: CGFloat, screenY: CGFloat) {
        let y = GridMath.anchorOffset(index: index, columns: layout.columns, stride: Double(layout.pitch),
                                      fraction: Double(fraction), screenY: Double(screenY), minimum: 0,
                                      maximum: Double(layout.collectionViewContentSize.height - grid.bounds.height))
        grid.setContentOffset(CGPoint(x: 0, y: CGFloat(y)), animated: false)
        grid.layoutIfNeeded()
    }

    private func refreshImages() {
        for case let cell as MediaCell in grid.visibleCells {
            if let index = grid.indexPath(for: cell)?.item, items.indices.contains(index) {
                cell.configure(items[index], pixels: pixels)
            }
        }
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "media", for: path)
        (cell as? MediaCell)?.configure(items[path.item], pixels: pixels)
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt path: IndexPath) {
        grid.deselectItem(at: path, animated: false)
        guard presentedViewController == nil, items.indices.contains(path.item) else { return }
        let viewer = MediaViewerController(items: items, initialIndex: path.item) { [weak self] index in
            self?.reveal(index)
        }
        viewer.thumbnailAt = { [weak self] index in
            let path = IndexPath(item: index, section: 0)
            return (self?.grid.cellForItem(at: path) as? MediaCell)?.photo
        }
        let changed = onViewing
        viewer.onDismissed = { changed?(false) }
        changed?(true)
        onAnchor?(items[path.item].id)
        present(viewer, animated: true)
    }

    private func reveal(_ index: Int) {
        guard items.indices.contains(index) else { return }
        let path = IndexPath(item: index, section: 0)
        onAnchor?(items[index].id)
        if let cell = grid.cellForItem(at: path), grid.bounds.contains(cell.frame) { return }
        grid.scrollToItem(at: path, at: .centeredVertically, animated: false)
        grid.layoutIfNeeded()
    }

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt paths: [IndexPath]) {
        let fresh = paths.filter { items.indices.contains($0.item) && warm.insert($0).inserted }
        ImagePipeline.shared.preheat(fresh.map { items[$0.item] }, pixels: pixels, start: true)
        if warm.count > 160 {
            let visible = grid.indexPathsForVisibleItems.first?.item ?? 0
            let stale = warm.filter { abs($0.item - visible) > 130 }
            removeWarming(Array(stale))
        }
    }
    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt paths: [IndexPath]) {
        removeWarming(paths)
    }
    private func removeWarming(_ paths: [IndexPath]) {
        let drop = paths.filter { warm.remove($0) != nil && items.indices.contains($0.item) }
        ImagePipeline.shared.preheat(drop.map { items[$0.item] }, pixels: pixels, start: false)
    }
    private func stopWarming() { removeWarming(Array(warm)) }

    func close() {
        guard isViewLoaded else { return }
        badgeTask?.cancel()
        stopWarming()
        if presentedViewController is MediaViewerController { dismiss(animated: false) }
        for case let cell as MediaCell in grid.visibleCells { cell.reset() }
    }

    private func reportAnchor() {
        guard let onAnchor, layout.pitch > 0 else { return }
        let row = Int(max(0, grid.contentOffset.y) / layout.pitch)
        let index = row * layout.columns
        if items.indices.contains(index) { onAnchor(items[index].id) }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { reportAnchor() }
    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { reportAnchor() }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { reportAnchor() }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard grid.isDragging || grid.isDecelerating, layout.pitch > 0 else { return }
        let first = Int(max(0, grid.contentOffset.y) / layout.pitch) * layout.columns
        guard first != lastDateKey, items.indices.contains(first) else { return }
        lastDateKey = first
        guard let date = items[first].date else { dateBadge.alpha = 0; return }
        dateBadge.text = date.formatted(.dateTime.month(.wide).year())
        let size = dateBadge.intrinsicContentSize
        let width = min(max(0, grid.bounds.width - 16), size.width + 26)
        dateBadge.frame = CGRect(x: (grid.bounds.width - width) / 2, y: 12, width: width, height: size.height + 14)
        dateBadge.layer.cornerRadius = dateBadge.bounds.height * 0.5
        dateBadge.layer.removeAllAnimations()
        dateBadge.alpha = 1
        badgeTask?.cancel()
        badgeTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            guard let self else { return }
            UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.17) {
                self.dateBadge.alpha = 0
            }
        }
    }
}
