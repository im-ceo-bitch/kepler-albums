import Foundation

/// Pinch distances always refer to the start of a single gesture. The same
/// item, even in a partial last row, remains the reference at every detent.
struct GridPinch {
    let index: Int
    let rowFraction: CGFloat
    let startColumns: Int
    private(set) var columns: Int

    init?(count: Int, columns: Int, pitch: CGFloat, point: CGPoint, hit: Int?, rightToLeft: Bool) {
        guard count > 0, GridMath.densities.contains(columns),
              pitch > 0, pitch.isFinite, point.x.isFinite, point.y.isFinite else { return nil }
        let boundedRow = min(CGFloat((count - 1) / columns), max(0, floor(point.y / pitch)))
        let column = Int(min(CGFloat(columns - 1), max(0, floor(point.x / pitch))))
        let fallback = Int(boundedRow) * columns + (rightToLeft ? columns - 1 - column : column)
        index = min(count - 1, max(0, hit ?? fallback))
        rowFraction = min(1, max(0, point.y / pitch - CGFloat(index / columns)))
        self.columns = columns
        startColumns = columns
    }

    /// A 4% dead band around each geometric midpoint prevents oscillation when
    /// two fingers linger near the boundary. Large jumps skip intermediate work.
    mutating func move(scale: CGFloat) -> Int {
        guard scale.isFinite, scale > 0 else { return columns }
        let target = CGFloat(startColumns) / scale
        let values = GridMath.densities
        var slot = values.firstIndex(of: columns) ?? 1
        while slot > 0, target < sqrt(CGFloat(values[slot] * values[slot - 1])) / 1.04 {
            slot -= 1
        }
        while slot + 1 < values.count, target > sqrt(CGFloat(values[slot] * values[slot + 1])) * 1.04 {
            slot += 1
        }
        columns = values[slot]
        return columns
    }
}

enum SweepScroll {
    /// Ease into a sustained scroll only near an edge. An elapsed time cap keeps
    /// the selection from jumping after a dropped frame or a system interruption.
    static func velocity(y: CGFloat, height: CGFloat) -> CGFloat {
        guard height.isFinite, height > 0, y.isFinite else { return 0 }
        let zone = min(84, height * 0.21)
        let strength = min(1, max(0, 1 - min(y, height - y) / zone))
        return (y < height / 2 ? -1 : 1) * strength * strength * min(920, height * 1.6)
    }

    static func offset(from start: CGFloat, velocity: CGFloat, seconds: TimeInterval,
                       contentHeight: CGFloat, height: CGFloat) -> CGFloat {
        let delta = velocity * CGFloat(min(1.0 / 24, max(0, seconds)))
        return max(0, min(contentHeight - height, start + delta))
    }

    static func nearest(point: CGPoint, columns: Int, stride: CGFloat,
                        count: Int, rightToLeft: Bool) -> Int? {
        guard stride > 0, stride.isFinite, point.x.isFinite, point.y.isFinite,
              columns > 0, count > 0 else { return nil }
        let row = Int(min(CGFloat((count - 1) / columns), max(0, floor(point.y / stride))))
        let column = Int(min(CGFloat(columns - 1), max(0, floor(point.x / stride))))
        return min(count - 1, row * columns + (rightToLeft ? columns - 1 - column : column))
    }
}
