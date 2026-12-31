import UIKit
import Photos
import PhotosUI
import AVFoundation

/// At most the visible pages own display-size images. A larger decode starts only for
/// a zoomed photo. Item generations also cover callbacks already enqueued at reuse.
final class ViewerPage: UICollectionViewCell, UIScrollViewDelegate, PHLivePhotoViewDelegate {
    private let scroll = UIScrollView()
    private let canvas = UIView()
    private let image = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let message = UIStackView()
    private let errorLabel = UILabel()
    private let retry = UIButton(type: .system)
    private var item: MediaItem?
    private var ticket: ImageTicket?
    private var generation = 0
    private var previousSize = CGSize.zero
    private var requestedDetail = false
    private var liveView: PHLivePhotoView?
    private var liveRequest: PHImageRequestID?
    private var liveGeneration = 0

    private(set) var ready = false
    var onPreviewLoaded: (() -> Void)?
    var onToggleBars: (() -> Void)?
    var onZoom: ((Bool) -> Void)?
    var onLiveUnavailable: (() -> Void)?
    var isMagnified: Bool { scroll.zoomScale > 1.01 || scroll.isZooming || scroll.isZoomBouncing }
    var preview: UIImage? { image.image }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.clipsToBounds = true
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.delegate = self
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 6
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.panGestureRecognizer.isEnabled = false
        contentView.addSubview(scroll)
        scroll.addSubview(canvas)
        image.contentMode = .scaleAspectFit
        image.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        canvas.addSubview(image)

        let single = UITapGestureRecognizer(target: self, action: #selector(toggleBars))
        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
        double.numberOfTapsRequired = 2
        single.require(toFail: double)
        scroll.addGestureRecognizer(single)
        scroll.addGestureRecognizer(double)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.accessibilityLabel = L("Loading", "Загрузка")
        spinner.isUserInteractionEnabled = false
        contentView.addSubview(spinner)

        errorLabel.numberOfLines = 0
        errorLabel.font = .preferredFont(forTextStyle: .body)
        errorLabel.textColor = .white
        errorLabel.textAlignment = .center
        errorLabel.adjustsFontForContentSizeCategory = true
        var config = UIButton.Configuration.gray()
        config.title = L("Try again", "Повторить")
        config.cornerStyle = .capsule
        config.baseForegroundColor = .white
        retry.configuration = config
        retry.addTarget(self, action: #selector(retryImage), for: .touchUpInside)
        message.axis = .vertical
        message.alignment = .center
        message.spacing = 14
        message.isHidden = true
        message.translatesAutoresizingMaskIntoConstraints = false
        message.addArrangedSubview(errorLabel)
        message.addArrangedSubview(retry)
        contentView.addSubview(message)
        NSLayoutConstraint.activate([
            message.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: contentView.widthAnchor, multiplier: 0.8),
            retry.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = contentView.bounds.size
        guard size != previousSize, size.width > 0, size.height > 0 else { return }
        previousSize = size
        scroll.frame = contentView.bounds
        spinner.center = CGPoint(x: size.width / 2, y: size.height / 2)
        fitCanvas()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        clearPage()
    }

    func clearPage() {
        generation &+= 1
        stopLive()
        ticket?.cancel()
        ticket = nil
        onPreviewLoaded = nil
        onToggleBars = nil
        onZoom = nil
        onLiveUnavailable = nil
        // The delegate must still supply its zooming view while unwinding the transform.
        scroll.setZoomScale(1, animated: false)
        scroll.panGestureRecognizer.isEnabled = false
        canvas.transform = .identity
        scroll.contentInset = .zero
        scroll.contentOffset = .zero
        scroll.contentSize = .zero
        item = nil
        ready = false
        image.image = nil
        requestedDetail = false
        message.isHidden = true
        spinner.stopAnimating()
    }

    func show(_ media: MediaItem, initialPreview: UIImage?) {
        clearPage()
        item = media
        image.isAccessibilityElement = true
        image.accessibilityTraits = .image
        image.accessibilityLabel = media.isVideo ? L("Video", "Видео") :
            (media.isLivePhoto ? "Live Photo" : L("Photo", "Фото"))
        scroll.maximumZoomScale = media.isVideo ? 1 : 6
        scroll.pinchGestureRecognizer?.isEnabled = !media.isVideo
        if let initialPreview {
            image.image = initialPreview
            fitCanvas()
        }
        requestImage(detail: false)
    }

    private func requestImage(detail: Bool) {
        guard let media = item else { return }
        generation &+= 1
        let current = generation
        ticket?.cancel()
        if !detail {
            message.isHidden = true
            // Avoid flashing the progress indicator when a memory hit is imminent.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                guard let self, current == self.generation, self.image.image == nil,
                      self.message.isHidden else { return }
                self.spinner.startAnimating()
            }
        }
        let edge = max(bounds.width, bounds.height) * max(1, traitCollection.displayScale)
        let side: CGFloat = detail ? 3072 : min(2048, max(1280, edge.rounded(.up)))
        ticket = ImagePipeline.shared.request(media, pixels: CGSize(width: side, height: side),
                                              mode: .full) { [weak self] result in
            guard let self, self.generation == current else { return }
            self.spinner.stopAnimating()
            if let result {
                self.image.image = result
                self.image.isAccessibilityElement = true
                if !detail {
                    self.ready = true
                    self.fitCanvas()
                    self.onPreviewLoaded?()
                }
            } else if !detail {
                self.image.image = nil
                self.image.isAccessibilityElement = false
                switch media.origin {
                case .photos:
                    self.errorLabel.text = L("Preview unavailable. Check access and download the original in Photos.",
                                             "Нет превью. Проверьте доступ и загрузите оригинал в «Фото».")
                case .file:
                    self.errorLabel.text = L("Preview unavailable. Check the file and its folder in Files.",
                                             "Нет превью. Проверьте файл и доступ к папке в «Файлах».")
                }
                self.message.isHidden = false
            }
        }
    }

    @objc private func retryImage() { requestImage(detail: false) }
    @objc private func toggleBars() { onToggleBars?() }

    @objc private func doubleTap(_ tap: UITapGestureRecognizer) {
        let point = tap.location(in: canvas)
        toggleZoom(around: canvas.bounds.contains(point) ? point : nil)
    }

    func toggleZoom(around point: CGPoint? = nil) {
        guard ready, item?.isVideo == false else { return }
        let animate = !UIAccessibility.isReduceMotionEnabled
        if scroll.zoomScale > 1.01 {
            scroll.setZoomScale(1, animated: animate)
            return
        }
        let width = scroll.bounds.width / 2.5
        let height = scroll.bounds.height / 2.5
        let center = point ?? CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
        let rect = CGRect(x: center.x - width / 2, y: center.y - height / 2,
                          width: width, height: height)
        scroll.zoom(to: rect, animated: animate)
    }

    private func fitCanvas() {
        guard let bitmap = image.image, scroll.bounds.width > 0, scroll.bounds.height > 0 else { return }
        scroll.setZoomScale(1, animated: false)
        var aspect = bitmap.size
        // The grid may carry a square crop. Preserve the destination geometry while
        // the real image is loading to avoid a jump at the end of the transition.
        if !ready, let item, case .photos(let asset) = item.origin, asset.pixelWidth > 0, asset.pixelHeight > 0 {
            aspect = CGSize(width: CGFloat(asset.pixelWidth), height: CGFloat(asset.pixelHeight))
        }
        canvas.clipsToBounds = true
        image.contentMode = ready ? .scaleAspectFit : .scaleAspectFill
        let size = AVMakeRect(aspectRatio: aspect, insideRect: CGRect(origin: .zero, size: scroll.bounds.size)).size
        canvas.frame = CGRect(origin: .zero, size: size)
        image.frame = canvas.bounds
        scroll.contentSize = size
        centerCanvas()
        scroll.contentOffset = CGPoint(x: -scroll.contentInset.left, y: -scroll.contentInset.top)
        updatePaging()
    }

    private func centerCanvas() {
        let x = max(0, (scroll.bounds.width - scroll.contentSize.width) / 2)
        let y = max(0, (scroll.bounds.height - scroll.contentSize.height) / 2)
        let inset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
        if scroll.contentInset != inset { scroll.contentInset = inset }
    }

    private func updatePaging() {
        let magnified = scroll.zoomScale > 1.01
        if magnified != scroll.panGestureRecognizer.isEnabled {
            scroll.panGestureRecognizer.isEnabled = magnified
        }
        onZoom?(magnified)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        guard item?.isVideo == false, ready else { return nil }
        return canvas
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerCanvas()
        updatePaging()
        if scroll.zoomScale > 1.25, !requestedDetail, ready {
            requestedDetail = true
            requestImage(detail: true)
        }
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        updatePaging()
    }

    func imageRect(in container: UIView) -> CGRect { image.convert(image.bounds, to: container) }

    func playLive() {
        guard let media = item, media.isLivePhoto, case .photos(let asset) = media.origin else { return }
        guard ready else { onLiveUnavailable?(); return }
        if let liveView {
            liveView.startPlayback(with: .full)
            return
        }
        guard liveRequest == nil else { return }
        liveGeneration &+= 1
        let current = liveGeneration
        let options = PHLivePhotoRequestOptions()
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .highQualityFormat
        spinner.startAnimating()
        let side = min(2048, max(bounds.width, bounds.height) * max(1, traitCollection.displayScale))
        liveRequest = PHImageManager.default().requestLivePhoto(
            for: asset, targetSize: CGSize(width: side, height: side), contentMode: .aspectFit, options: options
        ) { [weak self] live, _ in
            DispatchQueue.main.async {
                guard let self, self.liveGeneration == current else { return }
                self.spinner.stopAnimating()
                self.liveRequest = nil
                guard let live else { self.onLiveUnavailable?(); return }
                let player = PHLivePhotoView(frame: self.canvas.bounds)
                player.contentMode = .scaleAspectFit
                player.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                player.isUserInteractionEnabled = false
                player.livePhoto = live
                player.delegate = self
                self.liveView = player
                self.canvas.addSubview(player)
                player.startPlayback(with: .full)
            }
        }
    }

    func stopLive() {
        liveGeneration &+= 1
        if let liveRequest {
            PHImageManager.default().cancelImageRequest(liveRequest)
            self.liveRequest = nil
            spinner.stopAnimating()
        }
        liveView?.delegate = nil
        liveView?.stopPlayback()
        liveView?.removeFromSuperview()
        liveView = nil
    }

    func livePhotoView(_ livePhotoView: PHLivePhotoView, didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
        guard livePhotoView === liveView else { return }
        livePhotoView.removeFromSuperview()
        liveView = nil
    }
}
