import Foundation

/// Distances are points. UIKit supplies velocity in points per second. The caller
/// handles recognizer cancellation independently from whether a release would commit.
struct ViewerMotion {
    static func accepts(_ velocity: CGPoint) -> Bool {
        velocity.y.isFinite && velocity.y > abs(velocity.x) * 1.2
    }

    let translation: CGPoint
    let scale: CGFloat
    let backgroundAlpha: CGFloat
    let controlsAlpha: CGFloat
    let shouldClose: Bool

    init(delta: CGPoint, speed: CGFloat, height: CGFloat, reducedMotion: Bool) {
        let distance = max(0, delta.y)
        let fraction = min(1, distance / max(1, height * 0.42))
        translation = reducedMotion ? .zero : CGPoint(x: delta.x * 0.6, y: distance)
        scale = reducedMotion ? 1 : 1 - fraction * 0.19
        backgroundAlpha = 1 - fraction * 0.9
        controlsAlpha = max(0, 1 - fraction * 3)

        // A deliberate flick can finish early. An upward reversal cancels even a
        // deep pull. A few points of jitter alone must never throw the page away.
        let projected = distance + max(-900, min(1500, speed)) * 0.13
        shouldClose = height > 0 && distance > 12 && speed > -220 && projected > min(155, height * 0.22)
    }
}
