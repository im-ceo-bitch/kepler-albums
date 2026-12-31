import SwiftUI
import UIKit

struct AlbumScreen: View {
    let album: Album
    @ObservedObject var personal: PersonalAlbums
    @AppStorage("gridDensity") private var density = 3
    @State private var oldestFirst = false

    var body: some View {
        MediaGrid(items: album.items, density: $density, oldestFirst: oldestFirst, revision: album.revision)
            .id(album.id)
            .overlay {
                if album.items.isEmpty {
                    ContentUnavailableView(L("Empty album", "Пустой альбом"), systemImage: "rectangle.stack")
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(verbatim: album.title).font(.headline).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: album.items.count.formatted()).font(.caption).foregroundStyle(.secondary)
                    }.accessibilityElement(children: .combine)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    OrganizeButton(album: album, personal: personal, oldestFirst: oldestFirst)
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
    var revision: UUID? = nil
    @EnvironmentObject private var store: LibraryStore
    var initialItemID: String? = nil
    var onAnchor: ((String) -> Void)? = nil
    var onViewing: ((Bool) -> Void)? = nil

    func makeUIViewController(context: Context) -> GridController {
        let binding = $density
        let controller = GridController(items: items, columns: density, reversed: oldestFirst,
                                        initialItemID: initialItemID, onAnchor: onAnchor) {
            binding.wrappedValue = $0
        }
        controller.library = store
        controller.revision = revision
        return controller
    }
    func updateUIViewController(_ controller: GridController, context: Context) {
        controller.onAnchor = onAnchor
        controller.onViewing = onViewing
        controller.replaceItems(items, revision: revision)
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
    private var screenScale: CGFloat = 1
    private var gap: CGFloat { columns >= 9 ? 0.5 : 1 }

    override func prepare() {
        super.prepare()
        guard let cv = collectionView else { return }
        count = cv.numberOfItems(inSection: 0)
        width = cv.bounds.width
        screenScale = max(1, cv.traitCollection.displayScale)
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
        // Round boundaries, never the pitch itself. Rounding the pitch would
        // accumulate visible error over thousands of rows.
        let x = (CGFloat(column) * pitch * screenScale).rounded() / screenScale
        let y = (CGFloat(row) * pitch * screenScale).rounded() / screenScale
        let endX = ((CGFloat(column + 1) * pitch - gap) * screenScale).rounded() / screenScale
        let endY = ((CGFloat(row + 1) * pitch - gap) * screenScale).rounded() / screenScale
        attr.frame = CGRect(x: x, y: y, width: max(0, endX - x), height: max(0, endY - y))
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
    weak var library: LibraryStore?
    fileprivate var revision: UUID?
    private weak var activeViewer: MediaViewerController?
    private var viewing = false
    private var deferredItems: [MediaItem]?
    private var deletedIDs = Set<String>()
    private var pendingAnchor: String?
    private var reversed: Bool
    private var warm = Set<IndexPath>()
    private let dateBadge = UILabel()
    private var lastDateKey: Int?
    private var badgeTask: Task<Void, Never>?
    private var previousWidth: CGFloat = 0
    private var previousScale: CGFloat = 0
    private var pinch: GridPinch?
    private var warmPixels = CGSize.zero
    private let feedback = UISelectionFeedbackGenerator()
    private var month: DateInterval?
    private let calendar = Calendar.autoupdatingCurrent
    private var warmLimit: Int { min(90, layout.columns * 10) }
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
        grid.automaticallyAdjustsScrollIndicatorInsets = false
        grid.alwaysBounceVertical = true
        grid.accessibilityIdentifier = "archive.grid"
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
        // Let photos travel behind the floating tab bar. Only the resting
        // position of the final row has to clear it, not the grid itself.
        var insets = view.safeAreaInsets
        var clearance = insets.bottom
        insets.bottom = 0
        let area = view.bounds.inset(by: insets)
        if let bar = tabBarController?.tabBar, !bar.isHidden, bar.window != nil,
           bar.window === view.window, bar.alpha > 0 {
            let top = bar.convert(bar.bounds, to: view).minY
            if top > area.minY { clearance = max(clearance, area.maxY - top) }
        }
        if grid.contentInset.bottom != clearance {
            grid.contentInset.bottom = clearance
            grid.verticalScrollIndicatorInsets.bottom = clearance
        }
        guard area.width > 1, area.height > 1 else { return }
        let changed = previousWidth != area.width || previousScale != traitCollection.displayScale
        let top = max(0, grid.contentOffset.y) / max(1, layout.pitch)
        let first = min(max(0, items.count - 1), Int(top) * layout.columns)
        previousWidth = area.width
        previousScale = traitCollection.displayScale
        if changed {
            stopWarming()
            hideBadge()
            pinch = nil
        }
        grid.frame = area
        if changed {
            layout.invalidateLayout()
            grid.layoutIfNeeded()
            let restored = pendingAnchor.flatMap { id in items.firstIndex { $0.id == id } }
            pendingAnchor = nil
            reposition(index: restored ?? first, fraction: restored == nil ? top - floor(top) : 0, screenY: 0)
            refreshImages()
        }
    }

    /// SwiftUI reuses this controller when Photos changes an existing album.
    /// Keep the original offsets while a transition is using its thumbnails.
    func replaceItems(_ snapshot: [MediaItem], revision: UUID?) {
        guard self.revision != revision else { return }
        self.revision = revision
        let ordered = reversed ? Array(snapshot.reversed()) : snapshot
        if viewing {
            deferredItems = ordered
        } else {
            install(ordered)
        }
    }

    private func install(_ updated: [MediaItem]) {
        pinch = nil
        guard isViewLoaded else { items = updated; return }
        stopWarming()
        hideBadge()
        let top = max(0, grid.contentOffset.y) / max(1, layout.pitch)
        let first = Int(top) * layout.columns
        // Stay at the top for newly captured photos. Further down, preserve the
        // visible item and sub-row offset rather than an obsolete numeric index.
        var target = min(first, max(0, updated.count - 1))
        if first > 0, items.indices.contains(first) {
            let id = items[first].id
            target = updated.firstIndex { $0.id == id } ?? target
        }
        UIView.performWithoutAnimation {
            items = updated
            grid.reloadData()
            layout.invalidateLayout()
            grid.layoutIfNeeded()
            reposition(index: target, fraction: top - floor(top), screenY: 0)
        }
    }

    func update(columns: Int, reversed: Bool) {
        if self.reversed != reversed {
            pinch = nil
            if isViewLoaded { stopWarming() }
            self.reversed = reversed
            items.reverse()
            if isViewLoaded {
                grid.reloadData()
                grid.setContentOffset(.zero, animated: false)
                hideBadge()
            }
        }
        guard pinch == nil, layout.columns != columns, GridMath.densities.contains(columns) else { return }
        if !isViewLoaded || grid.bounds.width <= 1 { layout.columns = columns; return }
        guard let anchor = focus(at: CGPoint(x: grid.bounds.midX, y: grid.bounds.midY)) else {
            layout.columns = columns
            layout.invalidateLayout()
            return
        }
        resize(columns, anchor: anchor, screenY: grid.bounds.height * 0.5)
    }

    private func focus(at point: CGPoint) -> GridPinch? {
        GridPinch(count: items.count, columns: layout.columns, pitch: layout.pitch,
                  point: point, hit: grid.indexPathForItem(at: point)?.item,
                  rightToLeft: grid.effectiveUserInterfaceLayoutDirection == .rightToLeft)
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        let point = gesture.location(in: grid)
        switch gesture.state {
        case .began:
            pinch = focus(at: point)
            if pinch != nil { feedback.prepare() }
        case .changed:
            guard var current = pinch else { return }
            let columns = current.move(scale: gesture.scale)
            pinch = current
            guard columns != layout.columns else { return }
            let y = max(0, min(grid.bounds.height, point.y - grid.bounds.minY))
            resize(columns, anchor: current, screenY: y)
            feedback.selectionChanged()
            feedback.prepare()
            onAnchor?(items[current.index].id)
        case .ended, .cancelled, .failed:
            if let pinch, layout.columns != pinch.startColumns { saveDensity(layout.columns) }
            pinch = nil
        default: break
        }
    }

    private func resize(_ columns: Int, anchor: GridPinch, screenY: CGFloat) {
        let oldPitch = layout.pitch
        stopWarming()
        hideBadge()
        // Reflow only visible cells. Avoid a full-screen snapshot and unnecessary
        // decoding of the unrelated rows at the old scroll offset.
        let gap: CGFloat = columns >= 9 ? 0.5 : 1
        let pitch = (grid.bounds.width + gap) / CGFloat(columns)
        let rows = (items.count + columns - 1) / columns
        let y = GridMath.anchorOffset(index: anchor.index, columns: columns, stride: Double(pitch),
                                     fraction: Double(anchor.rowFraction), screenY: Double(screenY), minimum: 0,
                                     maximum: Double(CGFloat(rows) * pitch - gap - grid.bounds.height + grid.contentInset.bottom))
        UIView.performWithoutAnimation {
            layout.columns = columns
            layout.invalidateLayout()
            grid.bounds.origin.y = CGFloat(y)
            grid.layoutIfNeeded()
            refreshImages()
        }
        guard !UIAccessibility.isReduceMotionEnabled, grid.window != nil, layout.pitch > 0 else { return }
        // Only animate the visible photos within their clips. Keep the selected
        // frame visible throughout a fast succession of changes.
        let cells = grid.visibleCells.compactMap { $0 as? MediaCell }
        let ratio = max(0.90, min(1.14, oldPitch / layout.pitch))
        for cell in cells { cell.photo.transform = CGAffineTransform(scaleX: ratio, y: ratio) }
        UIView.animate(withDuration: 0.26, delay: 0, usingSpringWithDamping: 0.91,
                       initialSpringVelocity: 0.35, options: [.allowUserInteraction, .beginFromCurrentState]) {
            for cell in cells { cell.photo.transform = .identity }
        }
    }

    private func reposition(index: Int, fraction: CGFloat, screenY: CGFloat) {
        let y = GridMath.anchorOffset(index: index, columns: layout.columns, stride: Double(layout.pitch),
                                      fraction: Double(fraction), screenY: Double(screenY), minimum: 0,
                                      maximum: Double(layout.collectionViewContentSize.height - grid.bounds.height + grid.contentInset.bottom))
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

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell,
                        forItemAt path: IndexPath) {
        if items.indices.contains(path.item) { (cell as? MediaCell)?.configure(items[path.item], pixels: pixels) }
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell,
                        forItemAt path: IndexPath) {
        (cell as? MediaCell)?.reset()
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt path: IndexPath) {
        grid.deselectItem(at: path, animated: false)
        guard !viewing, !isBeingDismissed, view.window != nil, presentedViewController == nil,
              library?.viewerActive != true, library?.deleting != true,
              items.indices.contains(path.item) else { return }
        hideBadge()
        stopWarming()
        let viewer = MediaViewerController(items: items, initialIndex: path.item) { [weak self] index in
            self?.reveal(index)
        }
        viewer.thumbnailAt = { [weak self] index in
            let path = IndexPath(item: index, section: 0)
            return (self?.grid.cellForItem(at: path) as? MediaCell)?.photo
        }
        if let store = library {
            viewer.onDelete = { [weak store, weak self] item in
                guard let store, try await store.deleteFromLibrary([item]) else { return false }
                self?.deletedIDs.insert(item.id)
                return true
            }
            viewer.onSetFavorite = { [weak store] value, item in
                try await store?.setFavorite(value, for: [item]) ?? false
            }
        }
        viewer.onDismissed = { [weak self] in self?.finishViewing() }
        present(viewer, animated: true)
        guard viewer.presentingViewController != nil else { return }
        activeViewer = viewer
        viewing = true
        library?.viewerActive = true
        onViewing?(true)
        onAnchor?(items[path.item].id)
    }

    private func finishViewing() {
        guard viewing else { return }
        viewing = false
        activeViewer = nil
        if !deletedIDs.isEmpty {
            // Don't briefly show removed assets while PhotoKit rebuilds the catalog.
            install((deferredItems ?? items).filter { !deletedIDs.contains($0.id) })
            deletedIDs.removeAll()
        } else if let deferredItems {
            install(deferredItems)
        }
        deferredItems = nil
        library?.viewerActive = false
        onViewing?(false)
    }

    private func reveal(_ index: Int) {
        guard items.indices.contains(index) else { return }
        let path = IndexPath(item: index, section: 0)
        onAnchor?(items[index].id)
        if let cell = grid.cellForItem(at: path), grid.bounds.inset(by: grid.contentInset).contains(cell.frame) { return }
        grid.scrollToItem(at: path, at: .centeredVertically, animated: false)
        grid.layoutIfNeeded()
    }

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt paths: [IndexPath]) {
        guard grid.window != nil, presentedViewController == nil, layout.pitch > 0 else { return }
        let target = pixels
        if target != warmPixels { stopWarming(); warmPixels = target }
        let center = Int(max(0, grid.bounds.midY) / layout.pitch) * layout.columns
        let maxDistance = Int(ceil(grid.bounds.height / (2 * layout.pitch))) * layout.columns + warmLimit
        if warm.count + paths.count > warmLimit {
            let visible = Set(grid.indexPathsForVisibleItems)
            let stale = warm.filter { abs($0.item - center) > maxDistance || visible.contains($0) }
            removeWarming(Array(stale))
        }
        let fresh = paths.filter {
            warm.count < warmLimit && items.indices.contains($0.item) && warm.insert($0).inserted
        }
        guard !fresh.isEmpty else { return }
        ImagePipeline.shared.preheat(fresh.map { items[$0.item] }, pixels: target, start: true)
    }
    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt paths: [IndexPath]) {
        removeWarming(paths)
    }
    private func removeWarming(_ paths: [IndexPath]) {
        let drop = paths.filter { warm.remove($0) != nil && items.indices.contains($0.item) }
        guard !drop.isEmpty else { return }
        ImagePipeline.shared.preheat(drop.map { items[$0.item] }, pixels: warmPixels, start: false)
    }
    private func stopWarming() { removeWarming(Array(warm)) }

    func close() {
        guard isViewLoaded else { return }
        badgeTask?.cancel()
        stopWarming()
        if viewing {
            activeViewer?.onDismissed = nil
            activeViewer?.closeForLibraryChange()
            activeViewer = nil
            viewing = false
            library?.viewerActive = false
            let changed = onViewing
            Task { @MainActor in changed?(false) }
        }
        for case let cell as MediaCell in grid.visibleCells { cell.reset() }
    }

    private func reportAnchor() {
        guard let onAnchor, layout.pitch > 0 else { return }
        let row = Int(max(0, grid.contentOffset.y) / layout.pitch)
        let index = row * layout.columns
        if items.indices.contains(index) { onAnchor(items[index].id) }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopWarming()
        hideBadge()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        stopWarming()
        if isViewLoaded && view.window == nil {
            for case let cell as MediaCell in grid.visibleCells { cell.reset() }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        refreshImages()
    }

    private func hideBadge() {
        badgeTask?.cancel()
        dateBadge.layer.removeAllAnimations()
        dateBadge.alpha = 0
        lastDateKey = nil
        month = nil
    }

    private func finishScroll() {
        reportAnchor()
        guard dateBadge.alpha > 0 else { return }
        badgeTask?.cancel()
        badgeTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(540)) } catch { return }
            guard let self else { return }
            UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.17) {
                self.dateBadge.alpha = 0
            }
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        badgeTask?.cancel()
        lastDateKey = nil
    }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { finishScroll() }
    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { finishScroll() }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { finishScroll() }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard grid.isDragging || grid.isDecelerating, layout.pitch > 0, pinch == nil else { return }
        let first = Int(max(0, grid.contentOffset.y) / layout.pitch) * layout.columns
        guard first != lastDateKey, items.indices.contains(first) else { return }
        lastDateKey = first
        guard let date = items[first].date else { dateBadge.alpha = 0; return }
        if let month, date >= month.start && date < month.end && dateBadge.alpha == 1 { return }
        month = calendar.dateInterval(of: .month, for: date)
        dateBadge.text = date.formatted(.dateTime.month(.wide).year())
        let size = dateBadge.intrinsicContentSize
        let width = min(max(0, grid.bounds.width - 16), size.width + 26)
        dateBadge.frame = CGRect(x: grid.frame.midX - width / 2, y: grid.frame.minY + 12,
                                 width: width, height: size.height + 14)
        dateBadge.layer.cornerRadius = dateBadge.bounds.height * 0.5
        dateBadge.layer.removeAllAnimations()
        dateBadge.alpha = 1
    }
}
