import Combine
import Foundation
import Photos

struct ImportSelection: Identifiable {
    let id = UUID()
    let items: [MediaItem]
}

extension ImportServices {
    static let device = ImportServices(
        history: { try ImportJournal.open() },
        inspect: { try await FileInspector.inspect($0) },
        compare: { units, progress in
            do { return try await PhotoBridge.check(units, progress: progress) }
            catch PhotoBridgeError.accessChanged { throw ImportStop.access }
        },
        capacity: {
            guard let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
                  let values = try? folder.resourceValues(forKeys: [
                    .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey
                  ]) else { return nil }
            return values.volumeAvailableCapacityForImportantUsage ?? values.volumeAvailableCapacity.map { Int64($0) }
        },
        validate: { try FileInspector.validate($0) },
        save: { unit in
            do { _ = try await PhotoBridge.save(unit) }
            catch PhotoBridgeError.accessChanged { throw SaveProblem.permission }
            catch PhotoBridgeError.invalidSource { throw SaveProblem.changed }
            catch PhotoBridgeError.unsupportedCombination, PhotoBridgeError.creationFailed {
                throw SaveProblem.notCommitted
            }
            catch is CancellationError { throw CancellationError() }
            catch { throw SaveProblem.unknown }
        },
        authorized: {
            let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            return access == .authorized || access == .limited
        }
    )
}

@MainActor
final class ImportSession: ObservableObject {
    enum Phase { case idle, reading, review, writing, finished }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var progress: ImportProgress?
    @Published private(set) var stopping = false
    @Published private(set) var plan: ImportPlan?
    @Published private(set) var available: Int64?
    @Published private(set) var result: WriteReport?
    @Published private(set) var issue: ImportStop?
    private static let engine = ImportEngine(.device)
    private var work: Task<Void, Never>?
    private var ticket = UUID()

    var busy: Bool { phase == .reading || phase == .writing }
    var canSave: Bool {
        guard phase == .review, let plan else { return false }
        return ImportPlan.fits(plan.bytes, available: available)
    }

    private func updates() -> @Sendable (ImportProgress) -> Void {
        let current = UUID()
        ticket = current
        return { [weak self] value in
            Task { @MainActor [weak self] in
                guard let self, current == self.ticket, self.busy else { return }
                self.progress = value
            }
        }
    }

    private func end(_ next: Phase, issue: ImportStop? = nil) {
        ticket = UUID()
        work = nil
        progress = nil
        stopping = false
        self.issue = issue
        phase = next
    }

    private nonisolated static func measure() async -> Int64? {
        ImportServices.device.capacity()
    }

    func check(_ items: [MediaItem]) {
        guard !busy, !items.isEmpty else { return }
        phase = .reading
        issue = nil
        plan = nil
        result = nil
        available = nil
        let update = updates()
        work = Task {
            var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if authorization == .notDetermined {
                authorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            }
            do {
                try Task.checkCancellation()
                guard authorization == .authorized || authorization == .limited else { throw ImportStop.access }
                let expected = authorization
                let prepared = try await Self.engine.prepare(items, limited: expected == .limited, sameAccess: {
                    PHPhotoLibrary.authorizationStatus(for: .readWrite) == expected
                }, progress: update)
                let capacity = await Self.measure()
                try Task.checkCancellation()
                guard authorization == PHPhotoLibrary.authorizationStatus(for: .readWrite) else { throw ImportStop.access }
                plan = prepared
                available = capacity
                end(.review)
            } catch is CancellationError {
                end(.idle, issue: .paused)
            } catch {
                end(.idle, issue: (error as? ImportStop) ?? .scan)
            }
        }
    }

    func save() {
        guard canSave, let plan else { return }
        let expected: PHAuthorizationStatus = plan.limited ? .limited : .authorized
        guard expected == PHPhotoLibrary.authorizationStatus(for: .readWrite) else {
            invalidate(.access)
            return
        }
        phase = .writing
        let update = updates()
        work = Task {
            let report = await Self.engine.write(plan.units, sameAccess: {
                PHPhotoLibrary.authorizationStatus(for: .readWrite) == expected
            }, progress: update)
            result = report
            end(.finished, issue: report.stop)
        }
    }

    func pause() {
        guard busy else { return }
        stopping = true
        work?.cancel()
    }

    func didEnterBackground() {
        if phase == .review { invalidate(.paused) }
        else { pause() }
    }

    private func invalidate(_ reason: ImportStop) {
        plan = nil
        available = nil
        end(.idle, issue: reason)
    }
}
