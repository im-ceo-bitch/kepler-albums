import UIKit
import Photos
import PhotosUI
import AVFoundation

/// A long iCloud movie can take much longer than a minute. Cancel only
/// stalled requests and stop observing when the page releases the deadline.
@MainActor
final class PlaybackDeadline {
    private var progress = -1.0
    private let expire: () -> Void
    private var task: Task<Void, Never>?

    init(expire: @escaping () -> Void) {
        self.expire = expire
        update(0)
    }

    deinit { task?.cancel() }

    func update(_ fraction: Double) {
        guard fraction.isFinite, fraction > progress else { return }
        progress = fraction
        task?.cancel()
        task = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.expire()
        }
    }
}

/// The layer follows the cell during horizontal paging and interactive dismissal.
/// Its aspect ratio comes from the player, independently of the thumbnail.
private final class MovieSurface: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var videoLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

/// At most the visible pages own display-size images. A larger decode starts only for
/// a zoomed photo. Item generations also cover callbacks already enqueued at reuse.
final class ViewerPage: UICollectionViewCell, UIScrollViewDelegate, PHLivePhotoViewDelegate {
    private let scroll = UIScrollView()
    private let canvas = UIView()
    private let image = UIImageView()
    private lazy var zoomTap = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let message = UIStackView()
    private let errorLabel = UILabel()
    private let retry = UIButton(type: .system)
    private var item: MediaItem?
    private var ticket: ImageTicket?
    private var generation = 0
    private var previousViewport = CGRect.null
    var mediaInsets: UIEdgeInsets = .zero {
        didSet { if oldValue != mediaInsets { setNeedsLayout() } }
    }
    private var mediaViewport: CGRect {
        let viewport = contentView.bounds.inset(by: mediaInsets)
        return viewport.width > 0 && viewport.height > 0 ? viewport : contentView.bounds
    }
    private var requestedDetail = false
    private var displayImage: UIImage?
    private var releaseTask: Task<Void, Never>?
    private var fitting = false
    private var liveView: PHLivePhotoView?
    private var liveRequest: PHImageRequestID?
    private var liveTimeout: PlaybackDeadline?
    private var liveGeneration = 0

    private var movie: AVPlayer?
    private var surface: MovieSurface?
    private var movieGeneration = 0
    private var movieObservers: [NSKeyValueObservation] = []
    private var movieNotifications: [NSObjectProtocol] = []
    private var movieClock: Any?
    private var movieTimeout: PlaybackDeadline?
    private var intendsToPlay = false
    private var reachedEnd = false
    private var requestedTime: Double?
    private var pendingSeek: (seconds: Double, final: Bool)?
    private var seeking = false
    var hasMovie: Bool { movie != nil }
    var onMovieUpdate: ((_ playing: Bool, _ seconds: Double, _ duration: Double, _ waiting: Bool) -> Void)?
    var onMovieFailure: (() -> Void)?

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

        let single = UITapGestureRecognizer(target: self, action: #selector(toggleBars(_:)))
        single.cancelsTouchesInView = false
        zoomTap.numberOfTapsRequired = 2
        single.require(toFail: zoomTap)
        contentView.addGestureRecognizer(single)
        scroll.addGestureRecognizer(zoomTap)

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
        let viewport = mediaViewport
        guard viewport != previousViewport, viewport.width > 0, viewport.height > 0 else { return }
        // Capture the normalized focus before rotating. A panorama keeps its
        // current subject even if the viewport changes aspect ratio completely.
        let focus = zoomFocus()
        previousViewport = viewport
        scroll.frame = viewport
        surface?.frame = viewport
        spinner.center = CGPoint(x: viewport.midX, y: viewport.midY)
        fitCanvas(restoring: focus)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        clearPage()
    }

    func clearPage() {
        generation &+= 1
        releaseTask?.cancel()
        releaseTask = nil
        displayImage = nil
        requestedDetail = false
        stopMovie()
        onMovieUpdate = nil
        onMovieFailure = nil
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
        zoomTap.isEnabled = !media.isVideo
        scroll.maximumZoomScale = media.isVideo ? 1 : 6
        scroll.pinchGestureRecognizer?.isEnabled = false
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
            let delay = image.image == nil ? 0.18 : 0.55
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, current == self.generation, self.ticket != nil, !self.ready,
                      !self.hasMovie, self.message.isHidden else { return }
                self.spinner.startAnimating()
            }
        }
        let edge = max(bounds.width, bounds.height) * max(1, traitCollection.displayScale)
        let side: CGFloat = detail ? 3072 : min(2048, max(1280, edge.rounded(.up)))
        ticket = ImagePipeline.shared.request(media, pixels: CGSize(width: side, height: side),
                                              mode: .full) { [weak self] result in
            guard let self, self.generation == current else { return }
            self.ticket = nil
            if self.liveRequest == nil { self.spinner.stopAnimating() }
            if let result {
                self.image.image = result
                self.image.isAccessibilityElement = true
                if !detail {
                    self.ready = true
                    self.displayImage = result
                    self.scroll.pinchGestureRecognizer?.isEnabled = !media.isVideo
                    self.fitCanvas()
                    self.onPreviewLoaded?()
                }
            } else if detail {
                self.requestedDetail = false
            } else {
                // The movie can be available even when its poster request failed.
                if media.isVideo && (self.hasMovie || self.image.image != nil) { return }
                self.image.image = nil
                self.image.isAccessibilityElement = false
                switch media.origin {
                case .photos:
                    self.errorLabel.text = L("Check Photos access and your internet connection.",
                                             "Проверьте доступ к «Фото» и подключение к интернету.")
                case .file:
                    self.errorLabel.text = L("Preview unavailable. Check the file and its folder in Files.",
                                             "Нет превью. Проверьте файл и доступ к папке в «Файлах».")
                }
                self.message.isHidden = false
            }
        }
    }

    @objc private func retryImage() { requestImage(detail: false) }
    @objc private func toggleBars(_ tap: UITapGestureRecognizer) {
        if !message.isHidden, message.frame.contains(tap.location(in: contentView)) { return }
        onToggleBars?()
    }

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
        let target = CGSize(width: width, height: height)
        let origin = ViewerMotion.viewportOrigin(center: center, extent: canvas.bounds.size, viewport: target)
        scroll.zoom(to: CGRect(origin: origin, size: target), animated: animate)
    }

    private struct Focus {
        let relative: CGPoint
        let scale: CGFloat
    }

    private func zoomFocus() -> Focus? {
        guard ready, scroll.zoomScale > 1.01, canvas.bounds.width > 0, canvas.bounds.height > 0 else { return nil }
        let center = scroll.convert(CGPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: canvas)
        let point = CGPoint(x: center.x / canvas.bounds.width, y: center.y / canvas.bounds.height)
        return Focus(relative: point, scale: scroll.zoomScale)
    }

    private func fitCanvas(restoring focus: Focus? = nil) {
        guard let bitmap = image.image, scroll.bounds.width > 0, scroll.bounds.height > 0 else { return }
        fitting = true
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
        if let focus { scroll.setZoomScale(min(focus.scale, scroll.maximumZoomScale), animated: false) }
        centerCanvas()
        let fraction = focus?.relative ?? CGPoint(x: 0.5, y: 0.5)
        let center = CGPoint(x: scroll.contentSize.width * fraction.x, y: scroll.contentSize.height * fraction.y)
        scroll.contentOffset = ViewerMotion.viewportOrigin(center: center, extent: scroll.contentSize,
                                                         viewport: scroll.bounds.size)
        fitting = false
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

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        guard !fitting else { return }
        releaseTask?.cancel()
        stopLive()
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        guard !fitting else { return }
        centerCanvas()
        updatePaging()
        if scroll.zoomScale > 1.25, !requestedDetail, ready, !fitting {
            releaseTask?.cancel()
            requestedDetail = true
            requestImage(detail: true)
        } else if scroll.zoomScale <= 1.01, requestedDetail {
            deferRelease()
        }
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        guard !fitting else { return }
        updatePaging()
        if scale <= 1.01, requestedDetail { deferRelease() }
    }

    private func deferRelease() {
        releaseTask?.cancel()
        releaseTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self, !self.isMagnified else { return }
            self.discardDetail()
        }
    }

    /// Return to the screen-size frame without resampling or moving the canvas.
    func discardDetail() {
        releaseTask?.cancel()
        releaseTask = nil
        guard requestedDetail, let displayImage else { return }
        generation &+= 1
        ticket?.cancel()
        ticket = nil
        requestedDetail = false
        image.image = displayImage
    }

    func imageRect(in container: UIView) -> CGRect { image.convert(image.bounds, to: container) }

    // MARK: Inline video

    func startMovie(_ source: AVPlayerItem, muted: Bool) {
        guard item?.isVideo == true else { return }
        stopMovie()
        let token = movieGeneration
        spinner.stopAnimating()
        message.isHidden = true

        let player = AVPlayer(playerItem: source)
        player.isMuted = muted
        player.actionAtItemEnd = .pause
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        let screen = MovieSurface(frame: mediaViewport)
        screen.isUserInteractionEnabled = false
        screen.backgroundColor = .black
        screen.alpha = 0
        screen.videoLayer.videoGravity = .resizeAspect
        screen.videoLayer.player = player
        contentView.insertSubview(screen, aboveSubview: scroll)
        surface = screen
        movie = player
        intendsToPlay = true

        // The callbacks can arrive off-main or after reuse. Validate this
        // particular playback session again on the main queue, even for KVO.
        let update: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.async { [weak self] in self?.reportMovie(token) }
        }
        movieObservers = [
            source.observe(\.status, options: [.new]) { _, _ in update() },
            source.observe(\.duration, options: [.new]) { _, _ in update() },
            player.observe(\.timeControlStatus, options: [.new]) { _, _ in update() },
            screen.videoLayer.observe(\.isReadyForDisplay, options: [.new]) { _, _ in update() }
        ]
        let center = NotificationCenter.default
        movieNotifications = [
            center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                               object: source, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.movieGeneration == token, self.requestedTime == nil else { return }
                    self.intendsToPlay = false
                    self.reachedEnd = true
                    self.reportMovie(token)
                }
            },
            center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification,
                               object: source, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.failMovie(token) }
            }
        ]
        movieClock = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20),
                                                     queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reportMovie(token) }
        }
        player.play()
        reportMovie(token)
    }

    func stopMovie() {
        movieGeneration &+= 1
        movieTimeout = nil
        movieObservers.forEach { $0.invalidate() }
        movieObservers.removeAll()
        movieNotifications.forEach { NotificationCenter.default.removeObserver($0) }
        movieNotifications.removeAll()
        if let movieClock { movie?.removeTimeObserver(movieClock) }
        movieClock = nil
        movie?.pause()
        movie?.currentItem?.cancelPendingSeeks()
        surface?.videoLayer.player = nil
        surface?.removeFromSuperview()
        surface = nil
        movie?.replaceCurrentItem(with: nil)
        movie = nil
        intendsToPlay = false
        reachedEnd = false
        requestedTime = nil
        pendingSeek = nil
        seeking = false
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil, hasMovie { stopMovie() }
    }

    func pauseMovie() {
        intendsToPlay = false
        movie?.pause()
        // A system interruption can cancel a slider gesture without touch-up.
        if let requestedTime {
            pendingSeek = (requestedTime, true)
            issueMovieSeek()
        }
        reportMovie(movieGeneration)
    }

    func toggleMovie() {
        guard let movie else { return }
        if intendsToPlay {
            pauseMovie()
            return
        }
        intendsToPlay = true
        if reachedEnd {
            scrubMovie(to: 0, final: true)
        } else if requestedTime == nil {
            movie.play()
        }
        reportMovie(movieGeneration)
    }

    func setMovieMuted(_ muted: Bool) { movie?.isMuted = muted }

    private var movieDuration: Double {
        let seconds = movie?.currentItem?.duration.seconds ?? 0
        if seconds.isFinite && seconds > 0 { return seconds }
        let estimated = item?.duration ?? 0
        return estimated.isFinite && estimated > 0 ? estimated : 0
    }

    func refreshMovieState() { reportMovie(movieGeneration) }

    private func reportMovie(_ token: Int) {
        guard movieGeneration == token, let movie, let source = movie.currentItem else { return }
        if source.status == .failed || movie.status == .failed {
            failMovie(token)
            return
        }
        let visible = surface?.videoLayer.isReadyForDisplay == true
        if visible, surface?.alpha == 0 { surface?.alpha = 1 }
        let duration = movieDuration
        let time = requestedTime ?? (reachedEnd ? duration : movie.currentTime().seconds)
        let seconds = time.isFinite ? max(0, duration > 0 ? min(time, duration) : time) : 0
        // A seek can temporarily pause AVPlayer even if the user intends to
        // continue. The transport must reflect what the next tap will do.
        let playing = intendsToPlay
        let waiting = playing && requestedTime == nil && (!visible || source.status != .readyToPlay ||
                                  movie.timeControlStatus == .waitingToPlayAtSpecifiedRate)
        if waiting {
            if movieTimeout == nil {
                movieTimeout = PlaybackDeadline { [weak self] in self?.failMovie(token) }
            }
            movieTimeout?.update(seconds)
        } else {
            movieTimeout = nil
        }
        onMovieUpdate?(playing, seconds, duration, waiting)
    }

    private func failMovie(_ token: Int) {
        guard movieGeneration == token, hasMovie else { return }
        stopMovie()
        onMovieFailure?()
    }

    // Follow the thumb immediately. Coalesce movement into one pending target
    // while the decoder catches up, then resolve the released position exactly.
    func scrubMovie(to seconds: Double, final: Bool) {
        let duration = movieDuration
        guard let movie, seconds.isFinite, duration > 0 else { return }
        if requestedTime == nil { movie.pause() }
        reachedEnd = false
        let target = min(duration, max(0, seconds))
        requestedTime = target
        pendingSeek = (target, final)
        issueMovieSeek()
        reportMovie(movieGeneration)
    }

    private func issueMovieSeek() {
        guard !seeking, let target = pendingSeek, let movie else { return }
        pendingSeek = nil
        seeking = true
        let token = movieGeneration
        let endpoint = movie.currentItem?.duration ?? .invalid
        let time = target.seconds >= movieDuration && endpoint.isNumeric
            ? endpoint : CMTime(seconds: target.seconds, preferredTimescale: 600)
        let tolerance: CMTime = target.final ? .zero : CMTime(value: 1, timescale: 15)
        movie.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.movieGeneration == token, let current = self.movie else { return }
                self.seeking = false
                if self.pendingSeek != nil {
                    self.issueMovieSeek()
                    return
                }
                if target.final {
                    self.requestedTime = nil
                    self.reachedEnd = finished && target.seconds >= self.movieDuration
                    if self.reachedEnd || !finished { self.intendsToPlay = false }
                    if self.intendsToPlay { current.play() }
                }
                self.reportMovie(token)
            }
        }
    }

    // MARK: Live Photos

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
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        let deadline = PlaybackDeadline { [weak self] in
            guard let self, self.liveGeneration == current, self.liveRequest != nil else { return }
            self.stopLive()
            self.onLiveUnavailable?()
        }
        liveTimeout = deadline
        options.progressHandler = { [weak deadline] progress, _, _, _ in
            DispatchQueue.main.async { deadline?.update(progress) }
        }
        spinner.startAnimating()
        let side = min(2048, max(bounds.width, bounds.height) * max(1, traitCollection.displayScale))
        liveRequest = PHImageManager.default().requestLivePhoto(
            for: asset, targetSize: CGSize(width: side, height: side), contentMode: .aspectFit, options: options
        ) { [weak self] live, info in
            guard info?[PHImageResultIsDegradedKey] as? Bool != true,
                  info?[PHLivePhotoInfoIsDegradedKey] as? Bool != true else { return }
            DispatchQueue.main.async {
                guard let self, self.liveGeneration == current, self.liveRequest != nil else { return }
                self.liveTimeout = nil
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
        liveTimeout = nil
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
