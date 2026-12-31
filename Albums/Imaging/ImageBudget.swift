import Foundation

/// Admission control for image requests. The byte counts are estimates for
/// decoded RGBA output. The actual cache uses the stride of each bitmap.
struct ImageBudget {
    enum Lane { case files, photos }
    enum Priority: Int {
        case viewer, visible, neighbor, preheat
        var speculative: Bool { self == .neighbor || self == .preheat }
    }

    struct Job {
        let key: String
        let lane: Lane
        var priority: Priority
        let bytes: Int

        init(key: String, lane: Lane, priority: Priority, size: CGSize) {
            self.key = key
            self.lane = lane
            self.priority = priority
            let bounded = ImageSizing.target(size, mode: priority == .viewer || priority == .neighbor ? .full : .thumbnail)
            let pixels = Int(bounded.width) * Int(bounded.height)
            // An aspect-fill file decode can retain a long edge beyond the tile.
            let multiplier = lane == .files && (priority == .visible || priority == .preheat) ? 2 : 1
            bytes = pixels * 4 * multiplier
        }
    }

    static let fileSlots = 2
    static let cacheBytes = 32 * 1024 * 1024
    static let decodeBytes = 40 * 1024 * 1024
    static let pressureBytes = 16 * 1024 * 1024

    static func photoWindow(_ pixels: CGSize) -> Int {
        let size = ImageSizing.target(pixels, mode: .thumbnail)
        return min(72, max(1, (10 * 1024 * 1024) / (Int(size.width * size.height) * 4)))
    }

    private var waiting: [Job] = []
    private var running: [String: Job] = [:]

    mutating func enqueue(_ job: Job) {
        guard running[job.key] == nil, !waiting.contains(where: { $0.key == job.key }) else { return }
        waiting.append(job)
    }

    mutating func promote(_ key: String, to priority: Priority) {
        if let job = running[key] {
            if job.priority.rawValue > priority.rawValue { running[key]?.priority = priority }
        } else if let i = waiting.firstIndex(where: { $0.key == key }),
                  waiting[i].priority.rawValue > priority.rawValue {
            waiting[i].priority = priority
        }
    }

    mutating func remove(_ key: String) {
        if running.removeValue(forKey: key) == nil { waiting.removeAll { $0.key == key } }
    }

    /// Stable order inside a class. A pending zoom must not starve behind
    /// an endless stream of smaller thumbnails. One file slot stays available
    /// for an on-screen request when neighboring pages are being warmed.
    mutating func takeNext(constrained: Bool) -> String? {
        guard !waiting.isEmpty else { return nil }
        let occupied = running.values
        let files = occupied.filter { $0.lane == .files }.count
        let photos = occupied.count - files
        let available = (constrained ? Self.pressureBytes : Self.decodeBytes) -
            occupied.reduce(0) { $0 + $1.bytes }
        let fileBusy = occupied.contains { $0.lane == .files && $0.priority.speculative }
        let photoBusy = occupied.contains { $0.lane == .photos && $0.priority.speculative }

        var choice: Int?
        for i in waiting.indices {
            let job = waiting[i]
            if let choice, waiting[choice].priority.rawValue <= job.priority.rawValue { continue }
            if job.priority.speculative, constrained || (job.lane == .files ? fileBusy : photoBusy) { continue }
            if job.bytes > available && !running.isEmpty {
                if job.priority == .viewer { return nil }
                continue
            }
            if job.lane == .files {
                guard files < (constrained ? 1 : Self.fileSlots) else { continue }
            } else {
                guard photos < (constrained ? 3 : 8) else { continue }
            }
            choice = i
            if job.priority == .viewer { break }
        }
        guard let choice else { return nil }
        let next = waiting.remove(at: choice)
        running[next.key] = next
        return next.key
    }
}
