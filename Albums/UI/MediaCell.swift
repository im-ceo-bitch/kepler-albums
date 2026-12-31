import UIKit

final class MediaCell: UICollectionViewCell {
    let photo = UIImageView()
    private static let missingIcon = UIImage(systemName: "photo.badge.exclamationmark") ?? UIImage(systemName: "photo")
    private static let cloudIcon = UIImage(systemName: "icloud.and.arrow.down")
    private let unavailable = UIImageView(image: MediaCell.missingIcon)
    private let shade = CAGradientLayer()
    private let kind = UIImageView()
    private let duration = UILabel()
    private var ticket: ImageTicket?
    private var represented: MediaItem?
    private var spokenTitle: String?
    private static let videoIcon = UIImage(systemName: "video.fill")
    private static let favoriteIcon = UIImage(systemName: "heart.fill")
    private static let liveIcon = UIImage(systemName: "livephoto")

    // Formatting dates for every skipped row did expensive work in a fast
    // fling. Build the full localized description only when a client asks.
    override var accessibilityLabel: String? {
        get {
            if let spokenTitle { return spokenTitle }
            guard let item = represented else { return super.accessibilityLabel }
            var tags = [item.isVideo ? L("Video", "Видео") : L("Photo", "Фото")]
            if let date = item.date { tags.append(date.formatted(date: .abbreviated, time: .shortened)) }
            if item.isLivePhoto { tags.append("Live Photo") }
            if item.isFavorite { tags.append(L("Favorite", "В избранном")) }
            if item.isScreenshot { tags.append(L("Screenshot", "Снимок экрана")) }
            if let text = duration.text { tags.append(text) }
            spokenTitle = tags.joined(separator: ", ")
            return spokenTitle
        }
        set { spokenTitle = newValue }
    }

    private var resolution = CGSize.zero
    private var generation = 0
    private var edge: CGFloat { contentView.bounds.width }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityTraits = [.image, .button]
        contentView.clipsToBounds = true
        contentView.backgroundColor = .secondarySystemBackground
        photo.contentMode = .scaleAspectFill
        photo.clipsToBounds = true
        contentView.addSubview(photo)
        unavailable.tintColor = .secondaryLabel
        unavailable.contentMode = .center
        unavailable.isHidden = true
        contentView.addSubview(unavailable)
        shade.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.5).cgColor]
        shade.actions = ["bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
        contentView.layer.addSublayer(shade)
        kind.tintColor = .white
        kind.contentMode = .scaleAspectFit
        duration.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        duration.textColor = .white
        duration.adjustsFontSizeToFitWidth = true
        duration.minimumScaleFactor = 0.78
        duration.textAlignment = .right
        contentView.addSubview(kind)
        contentView.addSubview(duration)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        photo.bounds = CGRect(origin: .zero, size: contentView.bounds.size)
        photo.center = CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        unavailable.frame = contentView.bounds
        shade.frame = CGRect(x: 0, y: edge - 36, width: edge, height: 36)
        kind.frame = CGRect(x: 5, y: edge - 20, width: 14, height: 14)
        duration.frame = CGRect(x: 20, y: edge - 22, width: max(0, edge - 25), height: 18)
        duration.isHidden = edge < 76 || duration.text == nil
        kind.isHidden = edge < 56 || kind.image == nil
        shade.isHidden = kind.isHidden && duration.isHidden
    }

    override var isHighlighted: Bool {
        didSet { photo.alpha = isHighlighted ? 0.72 : 1 }
    }

    func configure(_ item: MediaItem, pixels: CGSize) {
        let changed = represented?.id != item.id || represented?.imageRevision != item.imageRevision
        if changed {
            reset()
        }
        if changed || represented?.isFavorite != item.isFavorite || represented?.duration != item.duration ||
           represented?.isLivePhoto != item.isLivePhoto || represented?.isVideo != item.isVideo ||
           represented?.date != item.date || represented?.isScreenshot != item.isScreenshot {
            represented = item
            spokenTitle = nil
            kind.image = item.isVideo ? Self.videoIcon :
                item.isFavorite ? Self.favoriteIcon : item.isLivePhoto ? Self.liveIcon : nil
            duration.text = item.duration.flatMap(Self.durationText)
            setNeedsLayout()
        }
        // A previously unavailable photo may have downloaded while the
        // viewer was open. A failed load must not permanently pin the tile.
        guard changed || resolution != pixels || (ticket == nil && photo.image == nil) else { return }
        ticket?.cancel()
        resolution = pixels
        generation += 1
        let current = generation
        unavailable.isHidden = true
        unavailable.image = Self.missingIcon
        accessibilityHint = nil
        ticket = ImagePipeline.shared.request(item, pixels: pixels, mode: .thumbnail, onCloudOnly: { [weak self] in
            guard let self, generation == current, photo.image == nil else { return }
            unavailable.image = Self.cloudIcon
            accessibilityHint = L("Open to download from iCloud", "Откройте для загрузки из iCloud")
        }) { [weak self] image in
            guard let self, generation == current else { return }
            if let image { photo.image = image }
            unavailable.isHidden = photo.image != nil
            ticket = nil
        }
    }

    private static func durationText(_ value: TimeInterval) -> String? {
        guard value.isFinite, value > 0, value < 1e10 else { return nil }
        let s = Int(value.rounded(.up))
        if s >= 3600 { return String(format: "%d:%02d:%02d", s/3600, (s/60)%60, s%60) }
        return String(format: "%d:%02d", s/60, s%60)
    }

    func reset() {
        generation += 1
        ticket?.cancel()
        ticket = nil
        represented = nil
        photo.layer.removeAllAnimations()
        photo.transform = .identity
        photo.image = nil
        photo.isHidden = false
        photo.alpha = 1
        unavailable.isHidden = true
        duration.text = nil
        kind.image = nil
        accessibilityLabel = nil
        accessibilityHint = nil
    }
    override func prepareForReuse() {
        super.prepareForReuse()
        reset()
    }
}
