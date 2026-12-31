// AlbumsLiveIcon.swift
// A self-contained SwiftUI symbol for iOS. No bundle resources or third-party code.
import Foundation

/// Continuous phase in revolutions, in the local time of the animated layer.
struct AlbumsSpinClock {
    private(set) var rate: Double = 0
    private(set) var origin: TimeInterval = 0
    private(set) var phase: Double = 0

    static func rate(secondsPerTurn: TimeInterval, clockwise: Bool,
                     playing: Bool, active: Bool, reduceMotion: Bool) -> Double {
        guard playing, active, !reduceMotion else { return 0 }
        let valid = secondsPerTurn.isFinite && secondsPerTurn > 0 ? secondsPerTurn : 4
        let duration = min(3600, max(0.25, valid))
        return (clockwise ? 1 : -1) / duration
    }

    func turns(at now: TimeInterval) -> Double {
        let t = phase + max(0, now - origin) * rate
        return t - floor(t)
    }

    /// Preserve the displayed angle on pause, resume, direction and speed changes.
    mutating func setRate(_ next: Double, at now: TimeInterval) {
        guard next != rate else { return }
        phase = turns(at: now)
        origin = now
        rate = next
    }
}

enum AlbumsLavenderGeometry {
    // Master coordinates from the 4K artwork, centered on (0, 0).
    static let side: CGFloat = 1254
    static let radius: CGFloat = 150.7
    static let nearCenter: CGFloat = 179.35
    static let farCenter: CGFloat = 339.3
    static let capsule = CGRect(x: -radius, y: -farCenter - radius,
                                width: 2 * radius, height: farCenter - nearCenter + 2 * radius)

    // Positions along each gradient axis, in master coordinates.
    static let stops: [[CGFloat]] = [
        [35, 51, 205, 235, 365, 468],
        [65, 175, 260, 358],
        [65, 119, 181]
    ]

    // Eight petals, eight two-way intersections and eight three-way lenses.
    // Baking the original translucent colors keeps the hues stable on dark surfaces.
    static let colors: [[UInt32]] = [
        [0xE9DCFD, 0xE9DCFD, 0xEBDEFD, 0xEBDEFD, 0xEBDDFD, 0xEBDCFD],
        [0xDFB5F6, 0xDFB5F6, 0xE3BCF9, 0xE3BCF9, 0xE4BCF9, 0xE3BAF9],
        [0xDAA1F2, 0xDAA1F2, 0xD489EB, 0xD489EB, 0xD487EB, 0xD487EA],
        [0xBD61DA, 0xBD61DA, 0xBE4BD7, 0xBE4BD7, 0xBF4AD8, 0xBD48D6],
        [0xAB4FDB, 0xAB4FDB, 0x912BCB, 0x912BCB, 0x902ACA, 0x9029CA],
        [0xA45CE5, 0xA45CE5, 0x8A41EA, 0x8A41EA, 0x893FEB, 0x873DE9],
        [0xC49DFB, 0xC49DFB, 0xB083FB, 0xB083FB, 0xAF82FB, 0xAD7FFB],
        [0xD6C0FD, 0xD6C0FD, 0xD2BEFD, 0xD2BEFD, 0xD2BEFD, 0xD1BEFD],
        [0xD9A7F8, 0xD9A6F8, 0xDAA6F8, 0xDAA5F7],
        [0xC368E7, 0xC66DE9, 0xC66CE9, 0xC56BE7],
        [0xA62CC3, 0xA930C5, 0xA82FC3, 0xA62CC0],
        [0x8510BA, 0x8511BA, 0x8310B9, 0x810EB6],
        [0x6E15B6, 0x6D14B4, 0x6912B1, 0x6510AC],
        [0x782AD1, 0x772BD5, 0x762AD6, 0x7227D2],
        [0xA55DE9, 0xA45DEC, 0xA35BEC, 0xA25AEC],
        [0xC698F9, 0xC79DFA, 0xC79CFA, 0xC79CFA],
        [0xB770ED, 0xB66EED, 0xB66CEC],
        [0xB64BDD, 0xB74DDD, 0xB74BDD],
        [0x810FAA, 0x8210AA, 0x8410AA],
        [0x690495, 0x6A0595, 0x680393],
        [0x51028D, 0x51028C, 0x4E028A],
        [0x490593, 0x490593, 0x460592],
        [0x6517B6, 0x6516B8, 0x6415B8],
        [0x9C46DC, 0x9B46DC, 0x9943DC]
    ]
}

#if canImport(UIKit) && canImport(SwiftUI)
import SwiftUI
import UIKit
import QuartzCore

/// A decorative flower. Label the enclosing button or progress indicator for VoiceOver.
/// `size` includes the same optical margins as the square master. Outside is transparent.
@available(iOS 15.0, *)
@MainActor
public struct AlbumsLiveIcon: View {
    private let size: CGFloat
    private let isSpinning: Bool
    private let secondsPerTurn: TimeInterval
    private let clockwise: Bool
    private let pulse: Int?
    @State private var angle: Double = 0
    @State private var lastPulse: Int?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    public init(size: CGFloat = 44, isSpinning: Bool = true,
                secondsPerTurn: TimeInterval = 4, clockwise: Bool = true) {
        self.size = size.isFinite ? max(0, size) : 44
        self.isSpinning = isSpinning
        self.secondsPerTurn = secondsPerTurn
        self.clockwise = clockwise
        self.pulse = nil
    }

    /// One turn on demand, separate from the constant-speed progress clock.
    init(size: CGFloat, pulse: Int) {
        self.size = size
        self.clockwise = true
        self.isSpinning = false
        self.secondsPerTurn = 4
        self.pulse = pulse
    }

    public var body: some View {
        let rate = AlbumsSpinClock.rate(secondsPerTurn: secondsPerTurn, clockwise: clockwise,
                                        playing: isSpinning, active: scenePhase == .active,
                                        reduceMotion: reduceMotion)
        AlbumsRotorHost(rate: rate, scale: displayScale)
            .frame(width: size, height: size)
            .rotationEffect(.degrees(angle))
            .onChange(of: pulse, initial: true) { _, value in
                guard let value, value > 0, lastPulse != value else { return }
                lastPulse = value
                guard !reduceMotion, scenePhase == .active else { return }
                withAnimation(.timingCurve(0.25, 0.05, 0.12, 1, duration: size > 80 ? 1.9 : 0.95)) {
                    angle += 360
                }
            }
            .onChange(of: reduceMotion) { _, reduced in
                if reduced { angle = 0 }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

@available(iOS 15.0, *)
@MainActor
private struct AlbumsRotorHost: UIViewRepresentable {
    let rate: Double
    let scale: CGFloat

    func makeUIView(context: Context) -> AlbumsRotorView {
        AlbumsRotorView(frame: .zero)
    }

    func updateUIView(_ view: AlbumsRotorView, context: Context) {
        view.configure(rate: rate, scale: scale)
    }

    static func dismantleUIView(_ view: AlbumsRotorView, coordinator: ()) {
        view.configure(rate: 0, scale: view.contentScaleFactor)
    }
}

/// The backing image changes only with the display size. Core Animation owns all
/// intervening frames, including the wrap from 360 degrees back to zero.
@MainActor
private final class AlbumsRotorView: UIView {
    private let rotor = CALayer()
    private let spinKey = "albums.lavender.rotation"
    private var clock = AlbumsSpinClock()
    private var requestedRate = 0.0
    private var displayScale: CGFloat = 1
    private var lastPixels = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        rotor.contentsGravity = .resize
        rotor.minificationFilter = .trilinear
        rotor.magnificationFilter = .linear
        layer.addSublayer(rotor)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }

    func configure(rate: Double, scale: CGFloat) {
        if displayScale != scale {
            displayScale = scale
            setNeedsLayout()
        }
        requestedRate = rate
        updateSpin()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateSpin()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height)
        guard side > 0, side.isFinite else {
            updateSpin()
            return
        }
        // Extra samples keep the rotating diagonal edges sharp at icon sizes.
        let pixels = Int(ceil(min(4096, side * max(1, displayScale) * 2)))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rotor.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        rotor.position = CGPoint(x: bounds.midX, y: bounds.midY)
        if lastPixels != pixels {
            rotor.contents = AlbumsLavenderRenderer.render(pixels: pixels)
            lastPixels = pixels
        }
        CATransaction.commit()
        updateSpin()
    }

    private func updateSpin() {
        let rate = window != nil && !bounds.isEmpty && lastPixels > 0 ? requestedRate : 0
        guard rate != clock.rate || (rate != 0 && rotor.animation(forKey: spinKey) == nil) else { return }

        let now = rotor.convertTime(CACurrentMediaTime(), from: nil)
        clock.setRate(rate, at: now)
        let radians = clock.turns(at: now) * 2 * Double.pi
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rotor.removeAnimation(forKey: spinKey)
        rotor.transform = CATransform3DMakeRotation(CGFloat(radians), 0, 0, 1)
        if rate != 0 {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = radians
            spin.toValue = radians + (rate > 0 ? 2 : -2) * Double.pi
            spin.beginTime = now
            spin.duration = 1 / abs(rate)
            spin.timingFunction = CAMediaTimingFunction(name: .linear)
            spin.repeatCount = .infinity
            rotor.add(spin, forKey: spinKey)
        }
        CATransaction.commit()
    }
}

@MainActor
enum AlbumsLavenderRenderer {
    typealias Art = AlbumsLavenderGeometry

    private static let masks: [CGPath] = (0..<8).map { i in
        let mask = CGMutablePath()
        mask.addRoundedRect(in: Art.capsule, cornerWidth: Art.radius, cornerHeight: Art.radius,
                            transform: CGAffineTransform(rotationAngle: CGFloat(i) * .pi / 4))
        return mask
    }

    private static let gradients: [CGGradient?] = Art.colors.enumerated().map { index, colors in
        let positions = Art.stops[index / 8]
        let start = positions[0]
        let span = positions[positions.count - 1] - start
        let locations = positions.map { ($0 - start) / span }
        let shades: [CGColor] = colors.map { rgb in
            let red = CGFloat((rgb >> 16) & 255) / 255
            let green = CGFloat((rgb >> 8) & 255) / 255
            let blue = CGFloat(rgb & 255) / 255
            return CGColor(srgbRed: red, green: green, blue: blue, alpha: 1)
        }
        return CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                          colors: shades as CFArray, locations: locations)
    }

    static func render(pixels: Int) -> CGImage? {
        let edge = CGFloat(pixels)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        format.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: edge, height: edge), format: format)
        return renderer.image { output in
            let ctx = output.cgContext
            ctx.translateBy(x: edge / 2, y: edge / 2)
            ctx.scaleBy(x: edge / Art.side, y: edge / Art.side)
            ctx.setShouldAntialias(true)
            // The small white opening stays white even when the parent is dark.
            ctx.setFillColor(UIColor.white.cgColor)
            ctx.fillEllipse(in: CGRect(x: -36, y: -36, width: 72, height: 72))
            for (index, gradient) in gradients.enumerated() {
                guard let gradient else { continue }
                let band = index / 8
                let i = index % 8
                ctx.saveGState()
                ctx.addPath(masks[i])
                ctx.clip()
                if band >= 1 {
                    ctx.addPath(masks[(i + 1) % 8])
                    ctx.clip()
                }
                if band == 2 {
                    ctx.addPath(masks[(i + 7) % 8])
                    ctx.clip()
                }
                let angle = (CGFloat(i) + (band == 1 ? 0.5 : 0)) * .pi / 4
                ctx.rotate(by: angle)
                let stops = Art.stops[band]
                ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: -stops[0]),
                                       end: CGPoint(x: 0, y: -stops[stops.count - 1]),
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                ctx.restoreGState()
            }
        }.cgImage
    }
}

#if DEBUG
@available(iOS 15.0, *)
private struct AlbumsLiveIconPreviews: PreviewProvider {
    static var previews: some View {
        AlbumsLiveIcon(size: 240)
            .background(Color.white)
            .previewDisplayName("Albums · Lavender")
            .previewLayout(.sizeThatFits)
    }
}
#endif
#endif
