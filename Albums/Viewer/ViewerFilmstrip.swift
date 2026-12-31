import UIKit

/// Only the on-screen window is materialized, even when Photos has 100k items.
/// The scroll range starts and ends with an item exactly under the center.
@MainActor
final class ViewerFilmstrip: UIView, UIScrollViewDelegate {
    var onSelect: ((Int) -> Void)?
    var mediaAt: ((Int) -> MediaItem?)?

    private final class Thumb: UIImageView {
        var ticket: ImageTicket?

        func bind(_ media: MediaItem?, scale: CGFloat) {
            clear()
            guard let media else { return }
            let side = 42 * max(1, scale)
            ticket = ImagePipeline.shared.request(media, pixels: CGSize(width: side, height: side),
                                                  mode: .thumbnail) { [weak self] image in
                self?.image = image
                self?.ticket = nil
            }
        }

        func clear() {
            ticket?.cancel()
            ticket = nil
            image = nil
        }
    }

    private let scroll = UIScrollView()
    private let pitch: CGFloat = 27
    private var thumbnails: [Int: Thumb] = [:]
    private var count = 0
    private var selected = 0
    private var scrubbing = false
    private var positioning = false
    private var oldSize = CGSize.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "viewer.filmstrip"
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityLabel = L("Photo strip", "Лента миниатюр")
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.semanticContentAttribute = .forceLeftToRight
        scroll.decelerationRate = .fast
        scroll.scrollsToTop = false
        scroll.delegate = self
        scroll.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        addSubview(scroll)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func reload(count: Int, index: Int) {
        scrubbing = false
        self.count = max(0, count)
        selected = min(max(0, index), max(0, self.count - 1))
        for tile in thumbnails.values {
            tile.clear()
            tile.removeFromSuperview()
        }
        thumbnails.removeAll(keepingCapacity: true)
        isAccessibilityElement = self.count > 0
        scroll.isScrollEnabled = self.count > 1
        recenter()
    }

    func select(index: Int, animated: Bool) {
        guard index >= 0, index < count else { return }
        scrubbing = false
        selected = index
        updateVoiceOver()
        let target = CGFloat(index) * pitch
        let nearby = abs(scroll.contentOffset.x - target) <= bounds.width
        scroll.setContentOffset(CGPoint(x: target, y: 0),
                                animated: animated && nearby && !UIAccessibility.isReduceMotionEnabled)
        renderWindow()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if oldSize != bounds.size { recenter() }
    }

    private func recenter() {
        positioning = true
        scrubbing = false
        oldSize = bounds.size
        scroll.frame = bounds
        scroll.contentSize = CGSize(width: bounds.width + CGFloat(max(0, count - 1)) * pitch,
                                    height: bounds.height)
        scroll.setContentOffset(CGPoint(x: CGFloat(selected) * pitch, y: 0), animated: false)
        positioning = false
        updateVoiceOver()
        renderWindow()
    }

    private func updateVoiceOver() {
        accessibilityValue = count > 0 ? "\(selected + 1) " + L("of", "из") + " \(count)" : nil
    }

    override func accessibilityIncrement() { jump(to: selected + 1) }
    override func accessibilityDecrement() { jump(to: selected - 1) }

    private func jump(to index: Int) {
        guard index >= 0, index < count else { return }
        let changed = selected != index
        select(index: index, animated: true)
        if changed { onSelect?(index) }
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        let x = tap.location(in: scroll).x
        guard let nearest = thumbnails.min(by: { abs($0.value.center.x - x) < abs($1.value.center.x - x) }),
              abs(nearest.value.center.x - x) < 20 else { return }
        jump(to: nearest.key)
    }

    private func nearestIndex(_ offset: CGFloat) -> Int {
        let last = max(0, count - 1)
        return Int(min(CGFloat(last), max(0, (offset / pitch).rounded())))
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { renderWindow() }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { scrubbing = true }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard scrubbing else { return }
        targetContentOffset.pointee.x = CGFloat(nearestIndex(targetContentOffset.pointee.x)) * pitch
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settle() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settle() }

    private func settle() {
        guard scrubbing else { return }
        scrubbing = false
        jump(to: nearestIndex(scroll.contentOffset.x))
    }

    private func renderWindow() {
        guard !positioning, count > 0, bounds.width > 0, bounds.height > 0 else { return }
        let focus = scroll.contentOffset.x / pitch
        let middle = nearestIndex(scroll.contentOffset.x)
        let padding = Int(ceil(bounds.width / (2 * pitch))) + 1
        let window = max(0, middle - padding)...min(count - 1, middle + padding)
        var spare: [Thumb] = []
        for index in thumbnails.keys.filter({ !window.contains($0) }) {
            if let tile = thumbnails.removeValue(forKey: index) {
                tile.clear()
                spare.append(tile)
            }
        }
        for index in window {
            let tile: Thumb
            if let visible = thumbnails[index] {
                tile = visible
            } else {
                tile = spare.popLast() ?? Thumb(frame: .zero)
                if tile.superview == nil {
                    tile.contentMode = .scaleAspectFill
                    tile.clipsToBounds = true
                    tile.backgroundColor = .white.withAlphaComponent(0.13)
                    tile.layer.cornerCurve = .continuous
                    tile.layer.borderColor = UIColor.white.cgColor
                    scroll.addSubview(tile)
                }
                thumbnails[index] = tile
                tile.bind(mediaAt?(index), scale: traitCollection.displayScale)
            }
            let distance = min(1, max(-1, CGFloat(index) - focus))
            let strength = 1 - abs(distance)
            let width = min(bounds.width, 24 + 9 * strength)
            let height = min(bounds.height, 32 + 10 * strength)
            let x = bounds.width / 2 + CGFloat(index) * pitch + 7 * distance
            tile.frame = CGRect(x: x - width / 2, y: (bounds.height - height) / 2, width: width, height: height)
            tile.layer.cornerRadius = 4 + 3 * strength
            tile.layer.borderWidth = 1.5 * strength
            tile.alpha = 0.82 + 0.18 * strength
        }
        for tile in spare { tile.removeFromSuperview() }
    }
}
