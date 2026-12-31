import Foundation

/// Points and points/sec. Keep the gesture decision independent of decoration
/// so that Reduce Motion and regular mode have the same release threshold.
struct ViewerMotion {
    static func accepts(_ velocity: CGPoint) -> Bool {
        velocity.x.isFinite && velocity.y.isFinite && velocity.y > abs(velocity.x) * 1.2
    }

    let translation: CGPoint
    let scale: CGFloat
    let backgroundAlpha: CGFloat
    let controlsAlpha: CGFloat
    let shouldClose: Bool
    let returnVelocity: CGFloat
    let finishDuration: TimeInterval

    init(delta: CGPoint, speed: CGFloat, height: CGFloat, reducedMotion: Bool, anchor: CGPoint = .zero) {
        let valid = height.isFinite && height > 0 && speed.isFinite &&
            delta.x.isFinite && delta.y.isFinite && anchor.x.isFinite && anchor.y.isFinite
        let distance = valid ? max(0, delta.y) : 0
        let fraction = valid ? min(1, distance / max(1, height * 0.46)) : 0
        let shrink = reducedMotion ? 0 : 0.2 * fraction * (2 - fraction)
        scale = 1 - shrink
        // A shrink around the viewport center would slip out from beneath the
        // finger. Compensate relative to the actual initial contact instead.
        if valid && !reducedMotion {
            translation = CGPoint(x: delta.x * 0.84 + anchor.x * shrink,
                                  y: distance + anchor.y * shrink)
        } else {
            translation = .zero
        }
        backgroundAlpha = 1 - fraction * 0.94
        controlsAlpha = max(0, 1 - fraction * 3)
        let velocity = valid ? max(-1400, min(1600, speed)) : 0
        let projected = distance + velocity * 0.135
        shouldClose = valid && distance > 12 && speed > -220 && projected >= min(155, height * 0.22)
        returnVelocity = max(-2.5, min(7, -velocity / max(50, distance)))
        finishDuration = reducedMotion ? 0.15 : 0.285 - 0.085 * Double(max(0, velocity) / 1600)
    }

    /// Clamp a desired viewport to the image. A short axis must stay centered
    /// even when the other axis is zoomed sufficiently to pan.
    static func viewportOrigin(center: CGPoint, extent: CGSize, viewport: CGSize) -> CGPoint {
        func origin(_ middle: CGFloat, _ length: CGFloat, _ visible: CGFloat) -> CGFloat {
            guard middle.isFinite, length.isFinite, length > 0, visible.isFinite, visible > 0 else { return 0 }
            if length <= visible { return (length - visible) / 2 }
            return max(0, min(length - visible, middle - visible / 2))
        }
        return CGPoint(x: origin(center.x, extent.width, viewport.width),
                       y: origin(center.y, extent.height, viewport.height))
    }

    /// Endpoint of a clipped transition. Interpolate two *uniform* image
    /// scales inside a moving mask rather than stretching the image itself.
    static func aspectFill(_ image: CGSize, in frame: CGRect) -> CGRect {
        guard frame.width > 0, frame.height > 0, image.width > 0, image.height > 0,
              frame.width.isFinite, frame.height.isFinite, image.width.isFinite,
              image.height.isFinite else { return .zero }
        let scale = max(frame.width / image.width, frame.height / image.height)
        let w = image.width * scale
        let h = image.height * scale
        return CGRect(x: frame.midX - w / 2, y: frame.midY - h / 2, width: w, height: h)
    }

    static func neighbors(index: Int, count: Int, forward: Bool) -> [Int] {
        guard index >= 0, index < count else { return [] }
        var result = [Int]()
        if forward && index + 1 < count { result.append(index + 1) }
        if index > 0 { result.append(index - 1) }
        if !forward && index + 1 < count { result.append(index + 1) }
        return result
    }
}
