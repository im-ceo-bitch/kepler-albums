import Foundation

/// A bounded, immutable description of the original. Neither paths nor the
/// contents of user media are written to the import journal.
struct ImportFile: Sendable {
    let item: MediaItem
    let url: URL
    let bytes: Int64
    let digest: String
    let captured: Date?
    let liveID: String?
    var fileIdentity: String? = nil
    var typeIdentifier: String? = nil
    var name: String { url.lastPathComponent }
    // An exact copy in the selection can have the name used by Photos even
    // when the first file in the group has been renamed. Never persist these.
    var comparisonAliases: [String] = []
    var comparisonNames: [String] { [name] + comparisonAliases }
}

struct ImportUnit: Identifiable, Sendable {
    let primary: ImportFile
    var pairedVideo: ImportFile? = nil
    var id: String {
        if let video = pairedVideo { return "live-" + primary.digest + "-" + video.digest }
        return (primary.item.isVideo ? "video-" : "photo-") + primary.digest
    }
    var files: [ImportFile] { [primary] + (pairedVideo.map { [$0] } ?? []) }
    var bytes: Int64 {
        guard primary.bytes > 0 else { return .max }
        guard let companion = pairedVideo else { return primary.bytes }
        return Self.add(primary.bytes, companion.bytes)
    }

    // If an external provider reports impossible sizes, fail the capacity
    // check rather than wrapping, crashing, or accepting a partial estimate.
    static func totalBytes(_ units: [ImportUnit]) -> Int64 {
        units.reduce(0) { add($0, $1.bytes) }
    }

    private static func add(_ total: Int64, _ next: Int64) -> Int64 {
        let (sum, overflow) = total.addingReportingOverflow(next)
        return overflow || next <= 0 ? .max : sum
    }
}

struct KnownOriginals: Sendable {
    var matches: Set<String> = []
    var uncertain: Set<String> = []
}

/// A one-shot gate between PhotoKit's callback API and the cancellable import
/// task. A stalled local read becomes uncertain, never a verified miss. Late
/// callbacks and cancellation while a request ID is being issued are harmless.
final class ImportReadGate: @unchecked Sendable {
    typealias Stop = @Sendable () -> Void
    private let lock = NSLock()
    private var reply: CheckedContinuation<String?, Never>?
    private var stop: Stop?
    private var timer: DispatchSourceTimer?
    private var finished = false
    private var cancelled = false
    private let inactivity: DispatchTimeInterval

    init(inactivity: DispatchTimeInterval = .seconds(30)) {
        self.inactivity = inactivity
    }

    func read(start: () -> Stop) async throws -> String? {
        let value: String? = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return await withCheckedContinuation { continuation in
                let ready = lock.withLock {
                    guard !finished, reply == nil else { return false }
                    reply = continuation
                    let source = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                    source.setEventHandler { [weak self] in self?.end(nil, cancelling: true) }
                    source.schedule(deadline: .now() + inactivity)
                    timer = source
                    source.activate()
                    return true
                }
                guard ready else { continuation.resume(returning: nil); return }
                let action = start()
                let shouldStop = lock.withLock {
                    if !finished { stop = action }
                    return cancelled
                }
                if shouldStop { action() }
            }
        } onCancel: {
            self.end(nil, cancelling: true)
        }
        try Task.checkCancellation()
        return value
    }

    /// Large videos can be active for much longer than the inactivity limit.
    func receivedChunk() {
        lock.withLock { timer?.schedule(deadline: .now() + inactivity) }
    }

    func complete(_ value: String?) {
        end(value, cancelling: false)
    }

    private func end(_ value: String?, cancelling: Bool) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        cancelled = cancelling
        timer?.cancel()
        timer = nil
        let continuation = reply
        let action = stop
        reply = nil
        stop = nil
        lock.unlock()
        continuation?.resume(returning: value)
        if cancelling { action?() }
    }
}
