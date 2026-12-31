import SwiftUI
import UIKit

/// A native scroll view owns only visible thumbnails. Selection is one compact
/// IndexSet, independent of UIKit cell reuse, including after "Select all".
struct SelectionGrid: UIViewControllerRepresentable {
    let items: [MediaItem]
    @Binding var selection: IndexSet

    func makeUIViewController(context: Context) -> SelectionGridController {
        SelectionGridController(items: items, selection: $selection)
    }

    func updateUIViewController(_ controller: SelectionGridController, context: Context) {
        controller.update($selection)
    }
}

final class SelectionGridController: UICollectionViewController, UIGestureRecognizerDelegate {
    private let items: [MediaItem]
    private var selected: Binding<IndexSet>
    private var sweep: SelectionSweep?
    private let layout = UICollectionViewFlowLayout()
    private let badgeTag = 9207
    private var oldSize: CGSize = .zero
    private var oldScale: CGFloat = 0

    init(items: [MediaItem], selection: Binding<IndexSet>) {
        self.items = items
        self.selected = selection
        super.init(collectionViewLayout: layout)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        layout.minimumLineSpacing = 1
        layout.minimumInteritemSpacing = 1
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.backgroundColor = .systemBackground
        collectionView.alwaysBounceVertical = true
        collectionView.register(MediaCell.self, forCellWithReuseIdentifier: "select")
        let pan = UIPanGestureRecognizer(target: self, action: #selector(swept(_:)))
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        collectionView.addGestureRecognizer(pan)
        collectionView.panGestureRecognizer.require(toFail: pan)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = collectionView.bounds.size
        let scale = max(traitCollection.displayScale, 1)
        guard size.width > 1, oldSize != size || oldScale != scale else { return }
        oldSize = size
        oldScale = scale
        let columns = max(2, Int((size.width / 110).rounded()))
        let edge = floor((size.width - CGFloat(columns - 1)) * scale / CGFloat(columns)) / scale
        layout.itemSize = CGSize(width: edge, height: edge)
        layout.invalidateLayout()
        for case let cell as MediaCell in collectionView.visibleCells {
            if let index = collectionView.indexPath(for: cell)?.item {
                configure(cell, at: index)
            }
        }
    }

    func update(_ selection: Binding<IndexSet>) {
        selected = selection
        if isViewLoaded { paintVisible() }
    }

    override func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    override func collectionView(_ collectionView: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "select", for: path)
        if let cell = cell as? MediaCell { configure(cell, at: path.item) }
        return cell
    }

    private func configure(_ cell: MediaCell, at index: Int) {
        if cell.contentView.viewWithTag(badgeTag) == nil {
            let badge = UIImageView()
            badge.tag = badgeTag
            badge.translatesAutoresizingMaskIntoConstraints = false
            badge.contentMode = .scaleAspectFit
            badge.isAccessibilityElement = false
            badge.layer.shadowColor = UIColor.black.cgColor
            badge.layer.shadowOpacity = 0.36
            badge.layer.shadowOffset = .zero
            badge.layer.shadowRadius = 3
            cell.contentView.addSubview(badge)
            NSLayoutConstraint.activate([
                badge.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -6),
                badge.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 6),
                badge.widthAnchor.constraint(equalToConstant: 25),
                badge.heightAnchor.constraint(equalToConstant: 25)
            ])
        }
        let pixels = max(2, layout.itemSize.width * max(1, traitCollection.displayScale))
        cell.configure(items[index], pixels: CGSize(width: pixels, height: pixels))
        paint(cell, index: index)
    }

    private let emptyMark = UIImage(systemName: "circle")?.withTintColor(.white, renderingMode: .alwaysOriginal)
    private let filledMark = UIImage(systemName: "checkmark.circle.fill",
                                     withConfiguration: UIImage.SymbolConfiguration(paletteColors: [.white, .systemBlue]))

    private func paint(_ cell: MediaCell, index: Int) {
        guard let badge = cell.contentView.viewWithTag(badgeTag) as? UIImageView else { return }
        let active = selected.wrappedValue.contains(index)
        badge.image = active ? filledMark : emptyMark
        cell.accessibilityTraits = active ? [.selected, .image, .button] : [.image, .button]
    }

    private func paintVisible() {
        for case let cell as MediaCell in collectionView.visibleCells {
            if let index = collectionView.indexPath(for: cell)?.item { paint(cell, index: index) }
        }
    }

    override func collectionView(_ collectionView: UICollectionView, didSelectItemAt path: IndexPath) {
        collectionView.deselectItem(at: path, animated: false)
        var set = selected.wrappedValue
        if set.contains(path.item) { set.remove(path.item) } else { set.insert(path.item) }
        selected.wrappedValue = set
        if let cell = collectionView.cellForItem(at: path) as? MediaCell { paint(cell, index: path.item) }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        let velocity = pan.velocity(in: collectionView)
        let now = pan.location(in: collectionView)
        let delta = pan.translation(in: collectionView)
        let start = CGPoint(x: now.x - delta.x, y: now.y - delta.y)
        guard abs(velocity.x) > abs(velocity.y) * 1.25,
              let i = collectionView.indexPathForItem(at: start)?.item else { return false }
        sweep = SelectionSweep(original: selected.wrappedValue, start: i, count: items.count)
        return true
    }

    @objc private func swept(_ pan: UIPanGestureRecognizer) {
        guard let sweep else { return }
        defer {
            if pan.state != .began && pan.state != .changed { self.sweep = nil }
        }
        if pan.state == .cancelled || pan.state == .failed {
            selected.wrappedValue = sweep.original
        } else if let i = collectionView.indexPathForItem(at: pan.location(in: collectionView))?.item {
            let result = sweep.updated(through: i)
            guard result != selected.wrappedValue else { return }
            selected.wrappedValue = result
        }
        paintVisible()
    }
}
