import UIKit

final class MediaCell: UICollectionViewCell {
    let photo = UIImageView()
    private let unavailable = UIImageView(image: UIImage(systemName: "photo.badge.exclamationmark") ?? UIImage(systemName: "photo"))
    private let shade = CAGradientLayer()
    private let kind = UIImageView()
    private let duration = UILabel()
    private var ticket: ImageTicket?
    private var identity: String?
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
        photo.frame = contentView.bounds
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
        guard identity != item.id || resolution != pixels else { return }
        if identity != item.id { reset() }
        ticket?.cancel()
        identity = item.id
        resolution = pixels
        generation += 1
        let current = generation
        var tags = [item.isVideo ? L("Video", "Видео") : L("Photo", "Фото")]
        if let date = item.date { tags.append(date.formatted(date: .abbreviated, time: .shortened)) }
        if item.isLivePhoto { tags.append("Live Photo") }
        if item.isFavorite { tags.append(L("Favorite", "В избранном")) }
        if item.isScreenshot { tags.append(L("Screenshot", "Снимок экрана")) }
        let symbol: String?
        if item.isVideo { symbol = "video.fill" }
        else if item.isFavorite { symbol = "heart.fill" }
        else if item.isLivePhoto { symbol = "livephoto" }
        else { symbol = nil }
        kind.image = symbol.flatMap { UIImage(systemName: $0) }
        duration.text = item.duration.flatMap(Self.durationText)
        if let text = duration.text { tags.append(text) }
        accessibilityLabel = tags.joined(separator: ", ")
        unavailable.isHidden = true
        setNeedsLayout()
        ticket = ImagePipeline.shared.request(item, pixels: pixels, mode: .thumbnail) { [weak self] image in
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
        identity = nil
        photo.image = nil
        photo.isHidden = false
        photo.alpha = 1
        unavailable.isHidden = true
        duration.text = nil
        kind.image = nil
        accessibilityLabel = nil
    }
    override func prepareForReuse() {
        super.prepareForReuse()
        reset()
    }
}
