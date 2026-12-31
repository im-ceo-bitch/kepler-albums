import UIKit
import SwiftUI
import Photos
import AVFoundation

/// Keep the original grid order until dismissal. Allocate a lightweight offset table
/// only after the first deletion, so removing a page never creates a second copy of
/// the entire library or makes a transition land on another asset.
private struct ViewerItems: RandomAccessCollection {
    private let snapshot: [MediaItem]
    private var offsets: [Int]?

    init(_ items: [MediaItem]) { snapshot = items }

    var startIndex: Int { 0 }
    var endIndex: Int { offsets?.count ?? snapshot.count }
    func gridIndex(_ page: Int) -> Int { offsets?[page] ?? page }
    subscript(position: Int) -> MediaItem { snapshot[gridIndex(position)] }

    mutating func remove(at position: Int) {
        if offsets == nil { offsets = Array(snapshot.indices) }
        offsets?.remove(at: position)
    }
}

/// A snapshot of one visible album, including its access lease. No new permissions are
/// requested here. Reordering the library cannot move the page under the user's finger.
final class MediaViewerController: UIViewController, UICollectionViewDataSource,
    UICollectionViewDelegate, UIGestureRecognizerDelegate {

    var onDismissed: (() -> Void)?
    var thumbnailAt: ((Int) -> UIImageView?)?
    var onDelete: ((MediaItem) async throws -> Bool)?
    var onSetFavorite: ((Bool, MediaItem) async throws -> Bool)?
    private var favoriteOverrides = [String: Bool]()
    private var items: ViewerItems
    private let onIndexChange: (Int) -> Void
    private(set) var index: Int
    private var item: MediaItem {
        var media = items[index]
        if let value = favoriteOverrides[media.id] { media.isFavorite = value }
        return media
    }
    private var viewport = CGSize.zero
    private var sizing = false
    private var isClosing = false
    private var barsVisible = true
    private var lastReportedIndex: Int
    private var isChangingLibrary = false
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
    private let trash = UIButton(type: .system)
    private let favorite = UIButton(type: .system)
    private let datePill = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
    private let dateLabel = UILabel()
    private let pagePill = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
    private let position = UILabel()
    private let previousButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private let filmstrip = ViewerFilmstrip()
    private let transport = MovieControls()
    private var controls: [UIView] { [close, action, datePill, pagePill, favorite, trash, filmstrip, transport] }
    private var muted = true
    private weak var moviePage: ViewerPage?
    private var playing = false
    private var resumeAfterDrag = false
    private var autoplay: Task<Void, Never>?
    private var loadingVideo: Bool { videoRequest != nil || fileLoad != nil }
    private var videoRequest: PHImageRequestID?
    private var videoTimeout: PlaybackDeadline?
    private var fileLoad: Task<Void, Never>?
    private var videoGeneration = 0

    var currentPage: ViewerPage? {
        guard items.indices.contains(index) else { return nil }
        return pager.cellForItem(at: IndexPath(item: index, section: 0)) as? ViewerPage
    }

    func thumbnailForPage(_ offset: Int) -> UIImageView? {
        guard items.indices.contains(offset) else { return nil }
        return thumbnailAt?(items.gridIndex(offset))
    }

    init(items: [MediaItem], initialIndex: Int, onIndexChange: @escaping (Int) -> Void) {
        self.items = ViewerItems(items)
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
        filmstrip.reload(count: items.count, index: index)
        refreshLabels()
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted(_:)),
            name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(routeChanged(_:)),
            name: AVAudioSession.routeChangeNotification, object: nil)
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
        updateMediaInsets()
        let size = view.bounds.size
        guard viewport != size, size.width > 0, size.height > 0, !sizing else { return }
        sizing = true
        viewport = size
        if isPulling || returnAnimator != nil {
            resetPull()
            primeNeighbors()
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
        scheduleMovie()
        primeNeighbors()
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
        return isOnscreen && !isClosing && !isChangingLibrary && !isPulling && !pager.isDragging && !pager.isDecelerating &&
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
            for other in targets where self.items.indices.contains(other) && !self.items[other].isVideo {
                guard self.warmTickets[other] == nil, self.previews[other] == nil,
                      self.thumbnailForPage(other)?.image == nil else { continue }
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

    override func viewDidDisappear(_ animated: Bool) {
        isOnscreen = false
        releasePreviews()
        resetPull()
        super.viewDidDisappear(animated)
        stopPlayback()
        if isBeingDismissed || isClosing {
            notifyDismissed()
            for case let page as ViewerPage in pager.visibleCells { page.clearPage() }
        }
    }

    func notifyDismissed() {
        let callback = onDismissed
        onDismissed = nil
        callback?()
    }

    // MARK: Controls

    private func installControls() {
        close.accessibilityIdentifier = "viewer.close"
        action.accessibilityIdentifier = "viewer.primary"
        favorite.accessibilityIdentifier = "viewer.favorite"
        favorite.addTarget(self, action: #selector(toggleFavorite), for: .touchUpInside)
        favorite.isHidden = true
        trash.accessibilityIdentifier = "viewer.delete"
        configure(trash, symbol: "trash", label: L("Delete from Photos", "Удалить из медиатеки «Фото»"), glass: true)
        trash.addTarget(self, action: #selector(deleteCurrent), for: .touchUpInside)
        trash.isHidden = true
        previousButton.accessibilityIdentifier = "viewer.previous"
        nextButton.accessibilityIdentifier = "viewer.next"
        configure(close, symbol: "xmark", label: L("Close", "Закрыть"), glass: true)
        configure(previousButton, symbol: "chevron.backward", label: L("Previous", "Назад"), glass: false)
        configure(nextButton, symbol: "chevron.forward", label: L("Next", "Вперёд"), glass: false)
        close.addTarget(self, action: #selector(closeViewer), for: .touchUpInside)
        previousButton.addTarget(self, action: #selector(previousPage), for: .touchUpInside)
        nextButton.addTarget(self, action: #selector(nextPage), for: .touchUpInside)
        action.addTarget(self, action: #selector(performPrimary), for: .touchUpInside)
        filmstrip.mediaAt = { [weak self] offset in
            guard let self, self.items.indices.contains(offset) else { return nil }
            return self.items[offset]
        }
        filmstrip.onSelect = { [weak self] offset in
            guard let self else { return }
            guard self.canChangeCurrentPage else {
                self.filmstrip.select(index: self.index, animated: false)
                return
            }
            self.move(to: offset)
        }
        transport.onToggle = { [weak self] in self?.toggleMovie() }
        transport.onMute = { [weak self] in
            guard let self, self.canChangeCurrentPage, self.item.isVideo else { return }
            self.muted.toggle()
            self.configureSound()
            self.currentPage?.setMovieMuted(self.muted)
            self.transport.setMuted(self.muted)
        }
        transport.onSeek = { [weak self] seconds, final in
            guard let self, self.canChangeCurrentPage, self.item.isVideo else { return }
            self.currentPage?.scrubMovie(to: seconds, final: final)
        }

        for control in controls {
            control.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(control)
        }
        for button in [close, action, previousButton, nextButton, favorite, trash] {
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
        let clearance = pagePill.trailingAnchor.constraint(lessThanOrEqualTo: trash.leadingAnchor, constant: -8)
        clearance.priority = .init(999)
        let preferredWidth = transport.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -32)
        preferredWidth.priority = .defaultHigh
        preferredWidth.isActive = true
        NSLayoutConstraint.activate([
            filmstrip.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 6),
            filmstrip.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -6),
            filmstrip.bottomAnchor.constraint(equalTo: pagePill.topAnchor, constant: -7),
            filmstrip.heightAnchor.constraint(equalToConstant: 46),
            transport.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            transport.bottomAnchor.constraint(equalTo: filmstrip.topAnchor, constant: -7),
            transport.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
            transport.widthAnchor.constraint(lessThanOrEqualTo: safe.widthAnchor, constant: -32),
            transport.heightAnchor.constraint(equalToConstant: 46),
            favorite.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            favorite.centerYAnchor.constraint(equalTo: pagePill.centerYAnchor),
            trash.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            trash.centerYAnchor.constraint(equalTo: pagePill.centerYAnchor),
            clearance,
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
        filmstrip.isHidden = items.count < 2
        filmstrip.select(index: index, animated: isOnscreen && !sizing)
        transport.isHidden = !item.isVideo
        action.isHidden = item.isVideo
        if case .photos(let asset) = item.origin {
            trash.isHidden = onDelete == nil
            trash.isEnabled = asset.canPerform(.delete)
            favorite.isHidden = onSetFavorite == nil
            favorite.isEnabled = asset.canPerform(.properties)
            refreshFavorite()
        } else {
            trash.isHidden = true
            favorite.isHidden = true
        }
        refreshAction(zoomed: currentPage?.isMagnified == true)
    }

    private func refreshFavorite() {
        let selected = item.isFavorite
        let label = selected ? L("Remove from Favorites", "Убрать из избранного")
                             : L("Add to Favorites", "Добавить в избранное")
        configure(favorite, symbol: selected ? "heart.fill" : "heart", label: label, glass: true)
        favorite.configuration?.baseForegroundColor = selected ? UIColor(Style.accent) : .white
    }

    private func refreshAction(zoomed: Bool) {
        guard !items.isEmpty else { return }
        guard !item.isVideo else { return }
        action.isEnabled = currentPage?.ready == true
        if item.isLivePhoto {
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
        pauseForInterruption()
    }

    private nonisolated static func currentFavorite(_ identifier: String) async -> Bool? {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }
        let options = PHFetchOptions()
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeiTunesSynced, .typeCloudShared]
        options.includeAllBurstAssets = true
        options.includeHiddenAssets = false
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: options)
        guard let current = assets.firstObject, !current.isHidden else { return nil }
        return current.isFavorite
    }

    @objc private func appDidBecomeActive(_ notification: Notification) {
        guard !isClosing, !isChangingLibrary, !items.isEmpty else { return }
        guard case .photos(let asset) = item.origin else { primeNeighbors(); return }
        let identifier = asset.localIdentifier
        let visibleID = item.id
        Task { [weak self] in
            let value = await Self.currentFavorite(identifier)
            guard let self, !self.isClosing, !self.isChangingLibrary, !self.items.isEmpty,
                  self.item.id == visibleID else { return }
            guard let value else { self.closeForLibraryChange(); return }
            if self.item.isFavorite != value {
                self.favoriteOverrides[visibleID] = value
                self.refreshFavorite()
            }
            self.primeNeighbors()
        }
    }

    func closeForLibraryChange() {
        guard !isClosing else { return }
        isClosing = true
        releasePreviews()
        stopPlayback()
        resetPull()
        for case let page as ViewerPage in pager.visibleCells { page.clearPage() }
        // Dismiss the whole presentation chain, including a playback error alert.
        guard let presenter = presentingViewController else { notifyDismissed(); return }
        presenter.dismiss(animated: false) { [weak self] in self?.notifyDismissed() }
    }

    @objc private func voiceOverChanged(_ notification: Notification) {
        if UIAccessibility.isVoiceOverRunning { setBarsVisible(true) }
    }

    // Portrait screenshots and tall movies must remain fully readable between
    // the top date and the strip. In landscape, controls float over the image.
    private func insets(for media: MediaItem) -> UIEdgeInsets {
        guard barsVisible, view.bounds.height > view.bounds.width, view.bounds.height >= 520 else { return .zero }
        let safe = view.safeAreaInsets
        let top = max(safe.top + 64, min(safe.top + 100, datePill.frame.maxY + 8))
        let stripHeight: CGFloat = items.count > 1 || media.isVideo ? 53 : 0
        let bottom = safe.bottom + 68 + stripHeight + (media.isVideo ? 53 : 0)
        return UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
    }

    private func updateMediaInsets() {
        for case let page as ViewerPage in pager.visibleCells {
            guard let offset = pager.indexPath(for: page)?.item, items.indices.contains(offset) else { continue }
            page.mediaInsets = insets(for: items[offset])
            page.layoutIfNeeded()
        }
    }

    private func setBarsVisible(_ visible: Bool) {
        barsVisible = visible || UIAccessibility.isVoiceOverRunning
        let duration = UIAccessibility.isReduceMotionEnabled ? 0.0 : 0.18
        UIView.animate(withDuration: duration, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.controls.forEach { $0.alpha = self.barsVisible ? 1 : 0 }
            self.updateMediaInsets()
            self.setNeedsStatusBarAppearanceUpdate()
            self.setNeedsUpdateOfHomeIndicatorAutoHidden()
        }
    }

    @objc private func previousPage() { move(to: index - 1) }
    @objc private func nextPage() { move(to: index + 1) }

    private func move(to target: Int) {
        guard items.indices.contains(target), !isClosing, !isChangingLibrary, !isPulling, !pager.isDragging, !pager.isDecelerating else { return }
        pauseForDrag()
        pager.isScrollEnabled = true
        let animate = abs(target - index) == 1 && !UIAccessibility.isReduceMotionEnabled && !UIAccessibility.isVoiceOverRunning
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
        guard items.indices.contains(nextIndex), !isClosing, !isChangingLibrary, !isPulling,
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
        guard let page = cell as? ViewerPage, items.indices.contains(indexPath.item) else { return }
        let offset = indexPath.item
        warmTickets.removeValue(forKey: offset)?.cancel()
        let primer = previews.removeValue(forKey: offset) ?? thumbnailForPage(offset)?.image
        page.mediaInsets = insets(for: items[offset])
        page.show(items[offset], initialPreview: primer)
        page.onMovieUpdate = { [weak self, weak page] playing, time, duration, waiting in
            guard let self, let page, self.currentPage === page, !self.isClosing else { return }
            self.playing = playing
            self.transport.update(playing: playing, seconds: time, duration: duration, waiting: waiting)
        }
        page.onMovieFailure = { [weak self, weak page] in
            guard let self, let page, self.currentPage === page else { return }
            self.unavailableMovie()
        }
        page.onPreviewLoaded = { [weak self] in
            guard let self, !self.isClosing, self.items.indices.contains(indexPath.item), self.index == indexPath.item else { return }
            self.primeNeighbors()
            if !self.item.isVideo { self.action.isEnabled = true }
        }
        page.onToggleBars = { [weak self] in
            guard let self else { return }
            self.setBarsVisible(!self.barsVisible)
        }
        page.onZoom = { [weak self] zoomed in
            guard let self, !self.isClosing, self.items.indices.contains(indexPath.item), self.index == indexPath.item else { return }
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
        pauseForDrag()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !sizing, viewport.width > 0, !items.isEmpty, !isClosing, !isChangingLibrary else { return }
        let nearest = Int((scrollView.contentOffset.x / viewport.width).rounded())
        guard items.indices.contains(nearest), nearest != index else { return }
        // The nearest page is provisional. Keep the paused frame alive so a
        // drag that crosses the midpoint and reverses retains its playhead.
        if loadingVideo || playing { pauseForDrag() }
        movingForward = nearest > index
        index = nearest
        refreshLabels()
        if let page = currentPage, page.hasMovie {
            page.refreshMovieState()
        } else {
            transport.reset()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settlePage() }
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { settlePage() }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settlePage() }
    }

    private func settlePage() {
        resumeIfNeeded()
        primeNeighbors()
        guard items.indices.contains(index), lastReportedIndex != index else { return }
        lastReportedIndex = index
        onIndexChange(items.gridIndex(index))
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .pageScrolled, argument: position.accessibilityLabel)
        }
    }

    // MARK: Drag down

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer, isOnscreen, !isClosing, !isChangingLibrary,
              presentedViewController == nil, !pager.isDecelerating, !pager.isDragging,
              abs(pager.contentOffset.x - CGFloat(index) * viewport.width) < 1,
              currentPage?.isMagnified == false else { return false }
        return ViewerMotion.accepts(pan.velocity(in: view))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var ancestor = touch.view
        while let child = ancestor {
            if child is UIControl || child === filmstrip || child === transport { return false }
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
        warming?.cancel()
        pauseForDrag()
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
        if hiddenThumbnail == nil, let tile = thumbnailForPage(index), tile.window != nil {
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
                    self.resumeIfNeeded()
                    self.primeNeighbors()
                }
                animator.startAnimation()
            }
        default: break
        }
    }

    @objc private func closeViewer() {
        guard !isClosing, !isChangingLibrary, presentedViewController == nil else { return }
        if returnAnimator != nil { resetPull() }
        restoreThumbnail()
        isClosing = true
        releasePreviews()
        // Resolve the real target again after rotation, off-screen paging or a grid resize.
        if items.indices.contains(index) { onIndexChange(items.gridIndex(index)) }
        stopPlayback()
        dismiss(animated: true)
    }

    // MARK: Library changes

    private var canChangeCurrentPage: Bool { pageIsSettled && !pager.isTracking }

    private var pageIsSettled: Bool {
        isOnscreen && !isClosing && !isChangingLibrary && !isPulling && returnAnimator == nil &&
            !sizing && presentedViewController == nil && !pager.isDragging &&
            !pager.isDecelerating && !pager.isScrollAnimating && viewport.width > 0 &&
            abs(pager.contentOffset.x - CGFloat(index) * viewport.width) < 1 && items.indices.contains(index)
    }

    @objc private func deleteCurrent() {
        guard canChangeCurrentPage, let onDelete, case .photos(let asset) = item.origin,
              asset.canPerform(.delete) else { return }
        let target = item
        let failure = L("Could not delete from Photos", "Не удалось удалить из «Фото»")
        changeLibrary(button: trash, failure: failure, operation: { try await onDelete(target) }) { viewer in
            viewer.removeDeletedItem(id: target.id)
        }
    }

    @objc private func toggleFavorite() {
        guard canChangeCurrentPage, let onSetFavorite, case .photos(let asset) = item.origin,
              asset.canPerform(.properties) else { return }
        let target = item
        let value = !target.isFavorite
        let failure = L("Could not update Favorites", "Не удалось изменить избранное")
        changeLibrary(button: favorite, failure: failure, operation: { try await onSetFavorite(value, target) }) { viewer in
            viewer.favoriteOverrides[target.id] = value
            viewer.refreshFavorite()
            UISelectionFeedbackGenerator().selectionChanged()
            viewer.primeNeighbors()
        }
    }

    // PhotoKit presents the system confirmation. Freeze paging during a write
    // and keep both the original page and its zoom intact on cancellation.
    private func changeLibrary(button: UIButton, failure: String,
                               operation: @escaping @MainActor () async throws -> Bool,
                               success: @escaping @MainActor (MediaViewerController) -> Void) {
        isChangingLibrary = true
        releasePreviews()
        pauseForDrag()
        pager.isUserInteractionEnabled = false
        filmstrip.isUserInteractionEnabled = false
        transport.isUserInteractionEnabled = false
        button.configuration?.showsActivityIndicator = true
        Task { [weak self] in
            let result: Result<Bool, Error>
            do { result = .success(try await operation()) }
            catch { result = .failure(error) }
            guard let self else { return }
            button.configuration?.showsActivityIndicator = false
            self.pager.isUserInteractionEnabled = true
            self.filmstrip.isUserInteractionEnabled = true
            self.transport.isUserInteractionEnabled = true
            self.isChangingLibrary = false
            guard !self.isClosing, !self.isBeingDismissed else { return }
            switch result {
            case .success(true):
                success(self)
                if self.resumeAfterDrag { self.resumeIfNeeded() }
            case .success(false):
                self.resumeIfNeeded()
                self.primeNeighbors()
            case .failure(let error):
                self.resumeAfterDrag = false
                self.primeNeighbors()
                guard self.presentedViewController == nil, self.view.window != nil else { return }
                let alert = UIAlertController(title: failure, message: error.localizedDescription, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: L("OK", "ОК"), style: .default))
                self.present(alert, animated: true)
            }
        }
    }

    /// Invoked only for a confirmed deletion. Preserve the next photo when
    /// available, fall back to the previous one, and dismiss an empty viewer.
    func removeDeletedItem(id: String) {
        guard items.indices.contains(index), item.id == id, !isClosing else { return }
        releasePreviews()
        stopPlayback()
        sizing = true
        for case let page as ViewerPage in pager.visibleCells { page.clearPage() }
        favoriteOverrides.removeValue(forKey: id)
        items.remove(at: index)
        index = max(0, min(index, items.count - 1))
        filmstrip.reload(count: items.count, index: index)
        lastReportedIndex = index
        pager.isScrollEnabled = true
        UIView.performWithoutAnimation {
            pager.reloadData()
            pager.setContentOffset(CGPoint(x: CGFloat(index) * viewport.width, y: 0), animated: false)
            pager.layoutIfNeeded()
        }
        sizing = false
        guard !items.isEmpty else {
            controls.forEach { $0.isHidden = true }
            closeViewer()
            return
        }
        refreshLabels()
        scheduleMovie()
        onIndexChange(items.gridIndex(index))
        primeNeighbors()
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .layoutChanged, argument: dateLabel)
        }
    }

    // MARK: Playback

    @objc private func performPrimary() {
        guard canChangeCurrentPage, !item.isVideo else { return }
        if item.isLivePhoto { currentPage?.playLive() }
        else { currentPage?.toggleZoom() }
    }

    private func configureSound() {
        // Muted autoplay must not cut off music already playing on the phone.
        let audio = AVAudioSession.sharedInstance()
        let category: AVAudioSession.Category = muted ? .ambient : .playback
        if audio.category != category {
            if muted { try? audio.setCategory(.ambient) }
            else { try? audio.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers]) }
        }
    }

    @objc private func interrupted(_ note: Notification) {
        guard (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue ==
                AVAudioSession.InterruptionType.began.rawValue else { return }
        DispatchQueue.main.async { [weak self] in self?.pauseForInterruption() }
    }

    @objc private func routeChanged(_ note: Notification) {
        guard (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue ==
                AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
        DispatchQueue.main.async { [weak self] in self?.pauseForInterruption() }
    }

    private func pauseForInterruption() {
        resumeAfterDrag = false
        cancelVideoRequest()
        moviePage?.pauseMovie()
        currentPage?.stopLive()
    }

    private func pauseForDrag() {
        resumeAfterDrag = resumeAfterDrag || playing || loadingVideo
        cancelVideoRequest()
        moviePage?.pauseMovie()
        currentPage?.stopLive()
    }

    private func resumeIfNeeded() {
        if let page = moviePage, page !== currentPage {
            page.stopMovie()
            moviePage = nil
            playing = false
        }
        let resume = resumeAfterDrag
        resumeAfterDrag = false
        guard items.indices.contains(index), item.isVideo, !isClosing, isOnscreen,
              UIApplication.shared.applicationState == .active else { return }
        if let page = currentPage, page.hasMovie {
            if resume && !playing { page.toggleMovie() }
        } else {
            scheduleMovie()
        }
    }

    private func scheduleMovie() {
        autoplay?.cancel()
        guard items.indices.contains(index), item.isVideo, isOnscreen, !isClosing else { return }
        let expected = item.id
        autoplay = Task { [weak self] in
            // Let a fast swipe pass by without allocating a decoder for each page.
            do { try await Task.sleep(for: .milliseconds(110)) } catch { return }
            guard let self, self.pageIsSettled, self.item.id == expected,
                  UIApplication.shared.applicationState == .active,
                  self.currentPage?.hasMovie == false, !self.loadingVideo else { return }
            self.playVideo(automatic: true)
        }
    }

    private func toggleMovie() {
        guard canChangeCurrentPage, item.isVideo, let page = currentPage else { return }
        if loadingVideo { cancelVideoRequest() }
        else if page.hasMovie { page.toggleMovie() }
        else { playVideo(automatic: false) }
    }

    private func cancelVideoRequest() {
        autoplay?.cancel()
        autoplay = nil
        videoGeneration &+= 1
        videoTimeout = nil
        if let videoRequest { PHImageManager.default().cancelImageRequest(videoRequest) }
        videoRequest = nil
        fileLoad?.cancel()
        fileLoad = nil
        if currentPage?.hasMovie != true { transport.reset() }
    }

    private func stopPlayback() {
        resumeAfterDrag = false
        playing = false
        cancelVideoRequest()
        moviePage?.stopMovie()
        moviePage = nil
        currentPage?.stopLive()
        transport.reset()
    }

    private func unavailableMovie() {
        playing = false
        transport.reset()
        if !barsVisible { setBarsVisible(true) }
        showUnavailable()
    }

    private func playVideo(automatic: Bool) {
        stopPlayback()
        let token = videoGeneration
        transport.reset(loading: true)
        switch item.origin {
        case .photos(let asset):
            let options = PHVideoRequestOptions()
            // Don't download entire iCloud movies while browsing. An explicit
            // play request can stream/download the selected asset via PhotoKit.
            options.isNetworkAccessAllowed = !automatic
            options.deliveryMode = .automatic
            let deadline = PlaybackDeadline { [weak self] in
                guard let self, self.videoGeneration == token, self.videoRequest != nil else { return }
                self.stopPlayback()
                if !automatic { self.showUnavailable() }
            }
            videoTimeout = deadline
            options.progressHandler = { [weak deadline] progress, _, _, _ in
                DispatchQueue.main.async { deadline?.update(progress) }
            }
            videoRequest = PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) {
                [weak self] playerItem, _ in
                DispatchQueue.main.async { self?.presentVideo(playerItem, token: token, automatic: automatic) }
            }
        case .file(let url):
            guard url.isFileURL else { presentVideo(nil, token: token, automatic: automatic); return }
            let lease = item.accessLease
            fileLoad = Task { [weak self] in
                defer { withExtendedLifetime(lease) {} }
                let available = await Self.isLocalMovie(url)
                guard !Task.isCancelled else { return }
                guard available else { self?.presentVideo(nil, token: token, automatic: automatic); return }
                let asset = AVURLAsset(url: url, options: [
                    AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
                ])
                let playable = (try? await asset.load(.isPlayable)) == true
                guard !Task.isCancelled else { return }
                self?.presentVideo(playable ? AVPlayerItem(asset: asset) : nil, token: token, automatic: automatic)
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

    private func presentVideo(_ playerItem: AVPlayerItem?, token: Int, automatic: Bool) {
        guard videoGeneration == token else { return }
        videoGeneration &+= 1
        videoTimeout = nil
        videoRequest = nil
        fileLoad = nil
        transport.reset()
        guard pageIsSettled, item.isVideo, let page = currentPage, view.window != nil,
              UIApplication.shared.applicationState == .active else { return }
        guard let playerItem else {
            if !automatic { unavailableMovie() }
            return
        }
        configureSound()
        moviePage = page
        page.startMovie(playerItem, muted: muted)
    }

    private func showUnavailable() {
        guard !items.isEmpty, presentedViewController == nil, !isClosing, view.window != nil else { return }
        let message: String
        switch item.origin {
        case .photos:
            message = L("Check Photos access and your internet connection, then try again.",
                        "Проверьте доступ к «Фото» и подключение к интернету, затем повторите попытку.")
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
