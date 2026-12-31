import UIKit
import Photos
import AVKit
import AVFoundation

/// A snapshot of one visible album, including its access lease. No new permissions are
/// requested here. Reordering the library cannot move the page under the user's finger.
final class MediaViewerController: UIViewController, UICollectionViewDataSource,
    UICollectionViewDelegate, UIGestureRecognizerDelegate {

    var onDismissed: (() -> Void)?
    var thumbnailAt: ((Int) -> UIImageView?)?
    private let items: [MediaItem]
    private let onIndexChange: (Int) -> Void
    private(set) var index: Int
    private var item: MediaItem { items[index] }
    private var viewport = CGSize.zero
    private var sizing = false
    private var isClosing = false
    private var barsVisible = true
    private var lastReportedIndex: Int
    private var dwell: Task<Void, Never>?
    private var isOnscreen = false
    private var isPulling = false
    private var pullAnchor = CGPoint.zero
    private var pullOffset = CGPoint.zero
    private var returnAnimator: UIViewPropertyAnimator?
    private weak var hiddenThumbnail: UIImageView?
    private var hiddenAlpha: CGFloat = 1
    private(set) var releaseDuration: TimeInterval = 0.285
    private var warming: Task<Void, Never>?
    private var warmTickets = [Int: ImageTicket]()
    private var previews = [Int: UIImage]()
    private var movingForward = true
    private var suppressWarmingUntil = ContinuousClock.now
    private let layout = UICollectionViewFlowLayout()
    private(set) lazy var pager = UICollectionView(frame: .zero, collectionViewLayout: layout)
    private let backdrop = UIView()
    private let close = UIButton(type: .system)
    private let action = UIButton(type: .system)
    private let datePill = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
    private let dateLabel = UILabel()
    private let pagePill = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
    private let position = UILabel()
    private let previousButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private var controls: [UIView] { [close, action, datePill, pagePill] }
    private var videoRequest: PHImageRequestID?
    private var fileLoad: Task<Void, Never>?
    private var videoGeneration = 0

    var currentPage: ViewerPage? {
        pager.cellForItem(at: IndexPath(item: index, section: 0)) as? ViewerPage
    }

    init(items: [MediaItem], initialIndex: Int, onIndexChange: @escaping (Int) -> Void) {
        self.items = items
        self.index = max(0, min(items.count - 1, initialIndex))
        self.lastReportedIndex = self.index
        self.onIndexChange = onIndexChange
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .custom
        transitioningDelegate = self
        modalPresentationCapturesStatusBarAppearance = true
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    override var prefersStatusBarHidden: Bool { !barsVisible && !UIAccessibility.isVoiceOverRunning }
    override var prefersHomeIndicatorAutoHidden: Bool { !barsVisible }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.accessibilityViewIsModal = true
        backdrop.backgroundColor = .black
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.frame = view.bounds
        view.addSubview(backdrop)

        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        layout.sectionInset = .zero
        pager.backgroundColor = .clear
        pager.semanticContentAttribute = .forceLeftToRight
        pager.contentInsetAdjustmentBehavior = .never
        pager.isPagingEnabled = true
        pager.scrollsToTop = false
        pager.isPrefetchingEnabled = false
        pager.showsHorizontalScrollIndicator = false
        pager.register(ViewerPage.self, forCellWithReuseIdentifier: "ViewerPage")
        pager.dataSource = self
        pager.delegate = self
        view.addSubview(pager)
        let pull = UIPanGestureRecognizer(target: self, action: #selector(dragToClose(_:)))
        pull.maximumNumberOfTouches = 1
        pull.delegate = self
        view.addGestureRecognizer(pull)
        pager.panGestureRecognizer.maximumNumberOfTouches = 1
        pager.panGestureRecognizer.require(toFail: pull)
        installControls()
        refreshLabels()
        NotificationCenter.default.addObserver(self, selector: #selector(voiceOverChanged(_:)),
            name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appDidEnterBackground(_:)),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive(_:)),
            name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        pagePill.layer.cornerRadius = pagePill.bounds.height / 2
        datePill.layer.cornerRadius = min(26, datePill.bounds.height / 2)
        let size = view.bounds.size
        guard viewport != size, size.width > 0, size.height > 0, !sizing else { return }
        sizing = true
        viewport = size
        if isPulling || returnAnimator != nil {
            resetPull()
            scheduleViewDate()
        }
        pager.transform = .identity
        pager.frame = view.bounds
        layout.itemSize = size
        layout.invalidateLayout()
        pager.layoutIfNeeded()
        pager.setContentOffset(CGPoint(x: CGFloat(index) * size.width, y: 0), animated: false)
        pager.layoutIfNeeded()
        sizing = false
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isOnscreen = true
        scheduleViewDate()
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .screenChanged, argument: dateLabel)
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        guard isViewLoaded else { return }
        suppressWarmingUntil = ContinuousClock.now.advanced(by: .seconds(60))
        releasePreviews()
        for case let page as ViewerPage in pager.visibleCells { page.discardDetail() }
    }

    // A grid thumbnail is normally available. Only prime missing neighbors
    // after a pause. Never warm video, a zoom-level image, or a cloud download.
    private func releasePreviews() {
        warming?.cancel()
        warming = nil
        warmTickets.values.forEach { $0.cancel() }
        warmTickets.removeAll()
        previews.removeAll()
    }

    private var canPrime: Bool {
        let process = ProcessInfo.processInfo
        return isOnscreen && !isClosing && !isPulling && !pager.isDragging && !pager.isDecelerating &&
            UIApplication.shared.applicationState == .active && currentPage?.isMagnified == false &&
            ContinuousClock.now >= suppressWarmingUntil && !process.isLowPowerModeEnabled &&
            (process.thermalState == .nominal || process.thermalState == .fair)
    }

    private func primeNeighbors() {
        warming?.cancel()
        guard canPrime else { return }
        let visible = index
        let targets = ViewerMotion.neighbors(index: visible, count: items.count, forward: movingForward)
        for other in warmTickets.keys.filter({ !targets.contains($0) }) {
            warmTickets.removeValue(forKey: other)?.cancel()
        }
        previews = previews.filter { targets.contains($0.key) }
        warming = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(175)) } catch { return }
            guard let self, self.index == visible, self.canPrime else { return }
            for other in targets where !self.items[other].isVideo {
                guard self.warmTickets[other] == nil, self.previews[other] == nil,
                      self.thumbnailAt?(other)?.image == nil else { continue }
                self.warmTickets[other] = ImagePipeline.shared.request(self.items[other],
                    pixels: CGSize(width: 512, height: 512), mode: .full, speculative: true) { [weak self] image in
                        guard let self else { return }
                        self.warmTickets[other] = nil
                        guard self.canPrime, abs(self.index - other) == 1,
                              let image, let cg = image.cgImage,
                              cg.height > 0, cg.bytesPerRow <= 1_572_864 / cg.height else { return }
                        self.previews[other] = image
                    }
            }
        }
    }

    /// Only a settled, successfully loaded page counts as a view. Preheating a
    /// thumbnail or passing over an item in a fast swipe never touches history.
    private func scheduleViewDate() {
        dwell?.cancel()
        guard isOnscreen, currentPage?.ready == true, !isClosing, !isPulling, !pager.isDragging,
              !pager.isDecelerating, UIApplication.shared.applicationState == .active else { return }
        primeNeighbors()
        let visible = index
        dwell = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            guard let self, self.isOnscreen, self.index == visible, !self.isClosing,
                  self.currentPage?.ready == true, !self.pager.isDragging, !self.pager.isDecelerating,
                  UIApplication.shared.applicationState == .active else { return }
            if case .photos(let asset) = self.item.origin {
                let allowed = await Self.accessible(asset.localIdentifier)
                guard allowed, !Task.isCancelled, self.index == visible, self.isOnscreen,
                      !self.isClosing, UIApplication.shared.applicationState == .active else { return }
            }
            await ViewingHistory.shared.record(self.item.id, at: Date())
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        isOnscreen = false
        releasePreviews()
        resetPull()
        dwell?.cancel()
        super.viewDidDisappear(animated)
        stopPlayback()
        if isBeingDismissed || isClosing {
            onDismissed?()
            onDismissed = nil
            for case let page as ViewerPage in pager.visibleCells { page.clearPage() }
        }
    }

    // MARK: Controls

    private func installControls() {
        close.accessibilityIdentifier = "viewer.close"
        action.accessibilityIdentifier = "viewer.primary"
        previousButton.accessibilityIdentifier = "viewer.previous"
        nextButton.accessibilityIdentifier = "viewer.next"
        configure(close, symbol: "xmark", label: L("Close", "Закрыть"), glass: true)
        configure(previousButton, symbol: "chevron.backward", label: L("Previous", "Назад"), glass: false)
        configure(nextButton, symbol: "chevron.forward", label: L("Next", "Вперёд"), glass: false)
        close.addTarget(self, action: #selector(closeViewer), for: .touchUpInside)
        previousButton.addTarget(self, action: #selector(previousPage), for: .touchUpInside)
        nextButton.addTarget(self, action: #selector(nextPage), for: .touchUpInside)
        action.addTarget(self, action: #selector(performPrimary), for: .touchUpInside)

        for control in controls {
            control.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(control)
        }
        for button in [close, action, previousButton, nextButton] {
            button.widthAnchor.constraint(equalToConstant: 46).isActive = true
            button.heightAnchor.constraint(equalToConstant: 46).isActive = true
        }
        for pill in [datePill, pagePill] {
            pill.clipsToBounds = true
            pill.layer.cornerCurve = .continuous
        }
        datePill.isUserInteractionEnabled = false
        for label in [dateLabel, position] {
            label.textColor = .white
            label.textAlignment = .center
            label.font = .preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
            label.adjustsFontForContentSizeCategory = true
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.65
            label.translatesAutoresizingMaskIntoConstraints = false
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        dateLabel.numberOfLines = 2
        dateLabel.accessibilityTraits.insert(.header)
        datePill.contentView.addSubview(dateLabel)
        let pageControls = UIStackView(arrangedSubviews: [previousButton, position, nextButton])
        pageControls.axis = .horizontal
        pageControls.alignment = .center
        pageControls.spacing = 3
        pageControls.translatesAutoresizingMaskIntoConstraints = false
        pagePill.contentView.addSubview(pageControls)

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            close.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            close.topAnchor.constraint(equalTo: safe.topAnchor, constant: 10),
            action.centerYAnchor.constraint(equalTo: close.centerYAnchor),
            action.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            datePill.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            datePill.leadingAnchor.constraint(greaterThanOrEqualTo: close.trailingAnchor, constant: 8),
            datePill.trailingAnchor.constraint(lessThanOrEqualTo: action.leadingAnchor, constant: -8),
            datePill.topAnchor.constraint(equalTo: close.topAnchor),
            datePill.heightAnchor.constraint(greaterThanOrEqualToConstant: 46),
            dateLabel.leadingAnchor.constraint(equalTo: datePill.leadingAnchor, constant: 15),
            dateLabel.trailingAnchor.constraint(equalTo: datePill.trailingAnchor, constant: -15),
            dateLabel.topAnchor.constraint(equalTo: datePill.topAnchor, constant: 5),
            dateLabel.bottomAnchor.constraint(equalTo: datePill.bottomAnchor, constant: -5),
            pagePill.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -10),
            pagePill.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            pagePill.widthAnchor.constraint(lessThanOrEqualTo: safe.widthAnchor, constant: -28),
            pageControls.leadingAnchor.constraint(equalTo: pagePill.leadingAnchor, constant: 2),
            pageControls.trailingAnchor.constraint(equalTo: pagePill.trailingAnchor, constant: -2),
            pageControls.topAnchor.constraint(equalTo: pagePill.topAnchor, constant: 2),
            pageControls.bottomAnchor.constraint(equalTo: pagePill.bottomAnchor, constant: -2)
        ])
    }

    private func configure(_ button: UIButton, symbol: String, label: String, glass: Bool) {
        var config = UIButton.Configuration.plain()
        if glass {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                config = .glass()
            } else {
                config.background.visualEffect = UIBlurEffect(style: .systemThinMaterialDark)
            }
            #else
            config.background.visualEffect = UIBlurEffect(style: .systemThinMaterialDark)
            #endif
        }
        config.image = UIImage(systemName: symbol, withConfiguration:
            UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold))
        config.baseForegroundColor = .white
        config.cornerStyle = .capsule
        config.contentInsets = .zero
        button.configuration = config
        button.accessibilityLabel = label
        button.tintColor = .white
    }

    private func refreshLabels() {
        guard !items.isEmpty else { return }
        if let date = item.date {
            let format = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: .autoupdatingCurrent)
            dateLabel.text = date.formatted(format)
        } else if case .file(let url) = item.origin {
            dateLabel.text = url.lastPathComponent
        } else {
            dateLabel.text = item.isVideo ? L("Video", "Видео") : L("Photo", "Фото")
        }
        let current = (index + 1).formatted()
        let count = items.count.formatted()
        position.text = current + " / " + count
        position.accessibilityLabel = current + L(" of ", " из ") + count
        previousButton.isEnabled = index > 0
        nextButton.isEnabled = index < items.count - 1
        pagePill.isHidden = items.count < 2
        refreshAction(zoomed: currentPage?.isMagnified == true)
    }

    private func refreshAction(zoomed: Bool) {
        guard !items.isEmpty else { return }
        action.isEnabled = item.isVideo || currentPage?.ready == true
        if item.isVideo {
            configure(action, symbol: "play.fill", label: L("Play video", "Воспроизвести видео"), glass: true)
        } else if item.isLivePhoto {
            configure(action, symbol: "livephoto", label: L("Play Live Photo", "Воспроизвести Live Photo"), glass: true)
        } else {
            configure(action, symbol: zoomed ? "minus.magnifyingglass" : "plus.magnifyingglass",
                      label: zoomed ? L("Zoom out", "Уменьшить") : L("Zoom in", "Увеличить"), glass: true)
        }
    }

    @objc private func appDidEnterBackground(_ notification: Notification) {
        releasePreviews()
        if !isClosing { resetPull() }
        for case let page as ViewerPage in pager.visibleCells { page.discardDetail() }
        dwell?.cancel()
        stopPlayback()
    }

    private nonisolated static func accessible(_ identifier: String) async -> Bool {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: return true
        case .limited:
            return PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).count == 1
        default: return false
        }
    }

    @objc private func appDidBecomeActive(_ notification: Notification) {
        guard !isClosing, !items.isEmpty else { return }
        guard case .photos(let asset) = item.origin else { scheduleViewDate(); return }
        dwell?.cancel()
        let identifier = asset.localIdentifier
        let visible = index
        Task { [weak self] in
            let allowed = await Self.accessible(identifier)
            guard let self, !self.isClosing, self.index == visible else { return }
            if allowed { self.scheduleViewDate() } else { self.closeRevokedItem() }
        }
    }

    private func closeRevokedItem() {
        // Also dismiss a player presented over this controller after revocation.
        isClosing = true
        releasePreviews()
        stopPlayback()
        for case let page as ViewerPage in pager.visibleCells { page.clearPage() }
        presentingViewController?.dismiss(animated: false)
    }

    @objc private func voiceOverChanged(_ notification: Notification) {
        if UIAccessibility.isVoiceOverRunning { setBarsVisible(true) }
    }

    private func setBarsVisible(_ visible: Bool) {
        barsVisible = visible || UIAccessibility.isVoiceOverRunning
        let duration = UIAccessibility.isReduceMotionEnabled ? 0.0 : 0.18
        UIView.animate(withDuration: duration, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.controls.forEach { $0.alpha = self.barsVisible ? 1 : 0 }
            self.setNeedsStatusBarAppearanceUpdate()
            self.setNeedsUpdateOfHomeIndicatorAutoHidden()
        }
    }

    @objc private func previousPage() { move(to: index - 1) }
    @objc private func nextPage() { move(to: index + 1) }

    private func move(to target: Int) {
        guard items.indices.contains(target), !isClosing, !isPulling, !pager.isDragging, !pager.isDecelerating else { return }
        dwell?.cancel()
        stopPlayback()
        pager.isScrollEnabled = true
        let animate = !UIAccessibility.isReduceMotionEnabled && !UIAccessibility.isVoiceOverRunning
        pager.setContentOffset(CGPoint(x: CGFloat(target) * viewport.width, y: 0), animated: animate)
        if !animate {
            pager.layoutIfNeeded()
            settlePage()
        }
    }

    override func accessibilityPerformEscape() -> Bool {
        closeViewer()
        return true
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        let nextIndex: Int
        switch direction {
        case .left, .next: nextIndex = index + 1
        case .right, .previous: nextIndex = index - 1
        default: return super.accessibilityScroll(direction)
        }
        guard items.indices.contains(nextIndex), !isClosing, !isPulling,
              !pager.isDragging, !pager.isDecelerating else { return false }
        move(to: nextIndex)
        return true
    }

    // MARK: Paging

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueReusableCell(withReuseIdentifier: "ViewerPage", for: indexPath)
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell,
                        forItemAt indexPath: IndexPath) {
        guard let page = cell as? ViewerPage else { return }
        let offset = indexPath.item
        warmTickets.removeValue(forKey: offset)?.cancel()
        let primer = previews.removeValue(forKey: offset) ?? thumbnailAt?(offset)?.image
        page.show(items[offset], initialPreview: primer)
        page.onPreviewLoaded = { [weak self] in
            guard let self, self.index == indexPath.item else { return }
            self.scheduleViewDate()
            if !self.item.isVideo { self.action.isEnabled = true }
        }
        page.onToggleBars = { [weak self] in
            guard let self else { return }
            self.setBarsVisible(!self.barsVisible)
        }
        page.onZoom = { [weak self] zoomed in
            guard let self, self.index == indexPath.item else { return }
            if self.pager.isScrollEnabled == zoomed {
                self.pager.isScrollEnabled = !zoomed
                self.refreshAction(zoomed: zoomed)
            }
        }
        page.onLiveUnavailable = { [weak self] in self?.showUnavailable() }
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell,
                        forItemAt indexPath: IndexPath) {
        (cell as? ViewerPage)?.clearPage()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        dwell?.cancel()
        stopPlayback()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !sizing, viewport.width > 0, !items.isEmpty, !isClosing else { return }
        let nearest = Int((scrollView.contentOffset.x / viewport.width).rounded())
        guard items.indices.contains(nearest), nearest != index else { return }
        stopPlayback()
        movingForward = nearest > index
        index = nearest
        refreshLabels()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settlePage() }
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { settlePage() }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settlePage() }
    }

    private func settlePage() {
        scheduleViewDate()
        guard lastReportedIndex != index else { return }
        lastReportedIndex = index
        onIndexChange(index)
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .pageScrolled, argument: position.accessibilityLabel)
        }
    }

    // MARK: Drag down

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer, isOnscreen, !isClosing,
              presentedViewController == nil, !pager.isDecelerating, !pager.isDragging,
              abs(pager.contentOffset.x - CGFloat(index) * viewport.width) < 1,
              currentPage?.isMagnified == false else { return false }
        return ViewerMotion.accepts(pan.velocity(in: view))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var ancestor = touch.view
        while let child = ancestor {
            if child is UIControl { return false }
            ancestor = child.superview
        }
        return true
    }

    private func restoreThumbnail() {
        if let hiddenThumbnail, hiddenThumbnail.alpha == 0 { hiddenThumbnail.alpha = hiddenAlpha }
        hiddenThumbnail = nil
    }

    private func resetPull() {
        returnAnimator?.stopAnimation(true)
        returnAnimator = nil
        isPulling = false
        pager.transform = .identity
        backdrop.alpha = 1
        controls.forEach { $0.alpha = barsVisible ? 1 : 0 }
        restoreThumbnail()
    }

    private func beginPull(_ pan: UIPanGestureRecognizer) {
        dwell?.cancel()
        warming?.cancel()
        stopPlayback()
        isPulling = true
        // An interrupted spring can be grabbed again before it reaches rest.
        // Recover distance before changing the contact point.
        let delta = pan.translation(in: view)
        let touch = pan.location(in: view)
        let oldAnchor = pullAnchor
        pullAnchor = CGPoint(x: touch.x - delta.x - view.bounds.midX, y: touch.y - delta.y - view.bounds.midY)
        pullOffset = .zero
        if let animator = returnAnimator {
            let transform = pager.layer.presentation()?.affineTransform() ?? pager.transform
            animator.stopAnimation(true)
            returnAnimator = nil
            pullAnchor = oldAnchor
            pullOffset = CGPoint(x: (transform.tx - oldAnchor.x * (1 - transform.a)) / 0.84,
                                 y: max(0, transform.ty - oldAnchor.y * (1 - transform.a)))
        }
        if hiddenThumbnail == nil, let tile = thumbnailAt?(index), tile.window != nil {
            hiddenAlpha = tile.alpha
            hiddenThumbnail = tile
            tile.alpha = 0
        }
    }

    @objc private func dragToClose(_ pan: UIPanGestureRecognizer) {
        guard !isClosing else { return }
        if pan.state == .began { beginPull(pan) }
        guard isPulling else { return }
        let reduced = UIAccessibility.isReduceMotionEnabled
        let delta = pan.translation(in: view)
        let offset = CGPoint(x: delta.x + pullOffset.x, y: delta.y + pullOffset.y)
        let motion = ViewerMotion(delta: offset, speed: pan.velocity(in: view).y,
                                  height: view.bounds.height, reducedMotion: reduced, anchor: pullAnchor)
        switch pan.state {
        case .began, .changed:
            pager.transform = CGAffineTransform(translationX: motion.translation.x, y: motion.translation.y)
                .scaledBy(x: motion.scale, y: motion.scale)
            backdrop.alpha = motion.backgroundAlpha
            controls.forEach { $0.alpha = barsVisible ? motion.controlsAlpha : 0 }
        case .ended, .cancelled, .failed:
            isPulling = false
            if pan.state == .ended, motion.shouldClose {
                releaseDuration = motion.finishDuration
                closeViewer()
            } else {
                let timing = UISpringTimingParameters(dampingRatio: 0.94,
                    initialVelocity: CGVector(dx: 0, dy: motion.returnVelocity))
                let animator = reduced
                    ? UIViewPropertyAnimator(duration: 0.12, curve: .easeOut, animations: nil)
                    : UIViewPropertyAnimator(duration: 0.34, timingParameters: timing)
                returnAnimator = animator
                animator.addAnimations { [weak self] in
                    guard let self else { return }
                    self.pager.transform = .identity
                    self.backdrop.alpha = 1
                    self.controls.forEach { $0.alpha = self.barsVisible ? 1 : 0 }
                }
                animator.addCompletion { [weak self] _ in
                    guard let self else { return }
                    self.returnAnimator = nil
                    self.restoreThumbnail()
                    self.scheduleViewDate()
                }
                animator.startAnimation()
            }
        default: break
        }
    }

    @objc private func closeViewer() {
        guard !isClosing, presentedViewController == nil else { return }
        if returnAnimator != nil { resetPull() }
        restoreThumbnail()
        isClosing = true
        dwell?.cancel()
        releasePreviews()
        // Resolve the real target again after rotation, off-screen paging or a grid resize.
        if items.indices.contains(index) { onIndexChange(index) }
        stopPlayback()
        dismiss(animated: true)
    }

    // MARK: Playback

    @objc private func performPrimary() {
        guard !items.isEmpty, !isClosing, !pager.isDragging, !pager.isDecelerating else { return }
        if item.isVideo {
            playVideo()
        } else if item.isLivePhoto {
            currentPage?.playLive()
        } else {
            currentPage?.toggleZoom()
        }
    }

    private func stopPlayback() {
        videoGeneration &+= 1
        if let videoRequest { PHImageManager.default().cancelImageRequest(videoRequest) }
        videoRequest = nil
        fileLoad?.cancel()
        fileLoad = nil
        action.configuration?.showsActivityIndicator = false
        action.isEnabled = !items.isEmpty && (item.isVideo || currentPage?.ready == true)
        currentPage?.stopLive()
    }

    private func playVideo() {
        stopPlayback()
        let token = videoGeneration
        action.configuration?.showsActivityIndicator = true
        action.isEnabled = false
        switch item.origin {
        case .photos(let asset):
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = false
            options.deliveryMode = .automatic
            videoRequest = PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) {
                [weak self] playerItem, _ in
                DispatchQueue.main.async { self?.presentVideo(playerItem, token: token) }
            }
        case .file(let url):
            guard url.isFileURL else { presentVideo(nil, token: token); return }
            let lease = item.accessLease
            fileLoad = Task { [weak self] in
                defer { withExtendedLifetime(lease) {} }
                let available = await Self.isLocalMovie(url)
                guard !Task.isCancelled else { return }
                guard available else { self?.presentVideo(nil, token: token); return }
                let asset = AVURLAsset(url: url, options: [
                    AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
                ])
                let playable = (try? await asset.load(.isPlayable)) == true
                guard !Task.isCancelled else { return }
                self?.presentVideo(playable ? AVPlayerItem(asset: asset) : nil, token: token)
            }
        }
    }

    private nonisolated static func isLocalMovie(_ url: URL) async -> Bool {
        guard url.isFileURL, let values = try? url.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .isReadableKey, .ubiquitousItemDownloadingStatusKey
        ]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true && values.isReadable != false
            && values.ubiquitousItemDownloadingStatus != .notDownloaded
    }

    private func presentVideo(_ playerItem: AVPlayerItem?, token: Int) {
        guard videoGeneration == token, presentedViewController == nil, view.window != nil, !isClosing else { return }
        videoRequest = nil
        fileLoad = nil
        action.configuration?.showsActivityIndicator = false
        action.isEnabled = true
        guard let playerItem else { showUnavailable(); return }
        let player = AVPlayerViewController()
        player.modalPresentationStyle = .fullScreen
        player.allowsPictureInPicturePlayback = false
        player.player = AVPlayer(playerItem: playerItem)
        present(player, animated: !UIAccessibility.isReduceMotionEnabled) { [weak player] in
            player?.player?.play()
        }
    }

    private func showUnavailable() {
        guard presentedViewController == nil, !isClosing, view.window != nil else { return }
        let message: String
        switch item.origin {
        case .photos:
            message = L("Check library access and download the original in Photos.",
                        "Проверьте доступ к медиатеке и загрузите оригинал в «Фото».")
        case .file:
            message = L("Check that the file opens in Files and is available offline.",
                        "Убедитесь, что файл открывается в «Файлах» и доступен без интернета.")
        }
        let alert = UIAlertController(title: L("Playback unavailable", "Не удалось воспроизвести"),
                                      message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L("OK", "ОК"), style: .default))
        present(alert, animated: true)
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}
