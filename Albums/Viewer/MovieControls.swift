import UIKit

/// The transport belongs to the viewer. Only the current cell owns a decoder.
final class MovieControls: UIVisualEffectView {
    private let play = UIButton(type: .system)
    private let mute = UIButton(type: .system)
    private let slider = UISlider()
    private let elapsed = UILabel()
    private var durationSeconds = 0.0
    private var trackingTime = false
    private var targetTime: Double {
        slider.value >= slider.maximumValue ? durationSeconds : Double(slider.value)
    }
    private var playSymbol = ""
    private var lastSecond = -1
    var onToggle: (() -> Void)?
    var onMute: (() -> Void)?
    var onSeek: ((Double, Bool) -> Void)?

    init() {
        super.init(effect: UIBlurEffect(style: .systemThinMaterialDark))
        clipsToBounds = true
        layer.cornerCurve = .continuous
        layer.cornerRadius = 23
        play.accessibilityIdentifier = "viewer.playPause"
        mute.accessibilityIdentifier = "viewer.mute"
        slider.accessibilityIdentifier = "viewer.seek"
        slider.accessibilityLabel = L("Seek", "Перемотка")
        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = .white.withAlphaComponent(0.28)
        slider.semanticContentAttribute = .forceLeftToRight
        elapsed.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        elapsed.textColor = .white
        elapsed.isAccessibilityElement = false
        elapsed.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [play, elapsed, slider, mute])
        row.axis = .horizontal
        row.semanticContentAttribute = .forceLeftToRight
        row.alignment = .center
        row.setCustomSpacing(10, after: elapsed)
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        for button in [play, mute] {
            var config = UIButton.Configuration.plain()
            config.contentInsets = .zero
            config.baseForegroundColor = .white
            config.preferredSymbolConfigurationForImage = .init(pointSize: 16, weight: .semibold)
            button.configuration = config
            button.widthAnchor.constraint(equalToConstant: 46).isActive = true
            button.heightAnchor.constraint(equalToConstant: 46).isActive = true
        }
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            row.topAnchor.constraint(equalTo: contentView.topAnchor),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            slider.heightAnchor.constraint(equalToConstant: 44)
        ])
        play.addTarget(self, action: #selector(toggle), for: .touchUpInside)
        mute.addTarget(self, action: #selector(toggleMute), for: .touchUpInside)
        slider.addTarget(self, action: #selector(began), for: .touchDown)
        slider.addTarget(self, action: #selector(changed), for: .valueChanged)
        slider.addTarget(self, action: #selector(ended), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        setMuted(true)
        reset()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func toggle() { onToggle?() }
    @objc private func toggleMute() { onMute?() }
    @objc private func began() { trackingTime = true }
    @objc private func changed() {
        showTime(Double(slider.value))
        // VoiceOver adjustments don't deliver a touch-up event.
        onSeek?(targetTime, !trackingTime)
    }
    @objc private func ended() {
        guard trackingTime else { return }
        trackingTime = false
        onSeek?(targetTime, true)
    }

    func setMuted(_ muted: Bool) {
        mute.configuration?.image = UIImage(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
        mute.accessibilityLabel = muted ? L("Unmute", "Включить звук") : L("Mute", "Выключить звук")
    }

    func reset(loading: Bool = false) {
        trackingTime = false
        update(playing: false, seconds: 0, duration: 0, waiting: loading)
    }

    private func showTime(_ seconds: Double) {
        let total = Int(max(0, min(seconds, 359_999)))
        guard total != lastSecond else { return }
        lastSecond = total
        let label = total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
        elapsed.text = label
        slider.accessibilityValue = label
    }

    func update(playing: Bool, seconds: Double, duration: Double, waiting: Bool) {
        let symbol = waiting ? "loading" : (playing ? "pause.fill" : "play.fill")
        if symbol != playSymbol {
            playSymbol = symbol
            play.configuration?.image = waiting ? nil : UIImage(systemName: symbol)
            play.configuration?.showsActivityIndicator = waiting
            play.accessibilityLabel = waiting ? L("Stop loading", "Остановить загрузку") :
                (playing ? L("Pause", "Пауза") : L("Play", "Воспроизвести"))
        }
        guard !trackingTime else { return }
        durationSeconds = duration
        slider.isEnabled = duration > 0
        let maximum = Float(duration > 0 ? duration : 1)
        if slider.maximumValue != maximum { slider.maximumValue = maximum }
        slider.value = Float(seconds)
        showTime(seconds)
    }
}
