import Foundation

/// Clip the first, brief accent to a fixed length on slow frames, then
/// always settle in the orientation of the artwork.
enum FlowerMotion {
    static let frameCount = 24
    static let duration = 0.4

    static func frame(elapsed: Double) -> Int {
        guard elapsed.isFinite else { return frameCount }
        return Int(min(1, max(0, elapsed / duration)) * Double(frameCount))
    }

    static func angle(frame: Int) -> Double {
        let t = Double(max(0, min(frame, frameCount))) / Double(frameCount)
        return -Double.pi / 4 * pow(1 - t, 3)
    }
}
