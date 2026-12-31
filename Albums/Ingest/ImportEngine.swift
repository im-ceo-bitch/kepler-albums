import Foundation

enum ImportStop: Error, Equatable, Sendable {
    case access, space, journal, paused, uncertain, running, scan, failedBatch

    var description: String {
        switch self {
        case .access: return L("Check access to Photos and try again.", "Проверьте доступ к «Фото» и повторите проверку.")
        case .space: return L("Not enough available space, or the estimate is unavailable.", "Недостаточно свободного места или его объём недоступен.")
        case .journal: return L("Could not update local history. Saving has stopped.", "Ошибка локального журнала. Запись остановлена.")
        case .paused: return L("Paused. Check again to continue from the remaining files.", "Пауза. Проверка позволит продолжить с оставшихся файлов.")
        case .uncertain: return L("A save could not be confirmed. Check the last item in Photos.", "Запись не подтверждена. Проверьте последний объект в «Фото».")
        case .running: return L("Another import is active.", "Другой импорт ещё выполняется.")
        case .failedBatch: return L("Photos rejected three consecutive saves. Review the files before retrying.",
                                     "«Фото» отклонило три записи подряд. Проверьте файлы перед повторной попыткой.")
        case .scan: return L("The library could not be checked. Try again.", "Не удалось проверить медиатеку. Повторите попытку.")
        }
    }
}

enum SaveProblem: Error {
    case notCommitted, unknown, permission, changed
}

struct WriteReport: Sendable {
    var saved = 0
    var attempted = 0
    var problems = [ImportHold]()
    var stop: ImportStop?
}

/// Production and isolated tests use the same single-writer state machine.
struct ImportServices: Sendable {
    var history: @Sendable () throws -> ImportJournal
    var inspect: @Sendable (MediaItem) async throws -> ImportFile
    var compare: @Sendable ([ImportUnit], @escaping @Sendable (Int) -> Void) async throws -> KnownOriginals
    var capacity: @Sendable () -> Int64?
    var validate: @Sendable (ImportFile) throws -> Void
    var save: @Sendable (ImportUnit) async throws -> Void
    var authorized: @Sendable () -> Bool
}

enum ImportProgress: Sendable {
    case reading(Int, Int), checking(Int, Int), saving(Int, Int)
}

/// Fast batches publish at most eight intermediate updates a second. A slow
/// video still advances the meter as soon as it finishes, even in a huge batch.
struct ImportMeter {
    private var last: UInt64?

    mutating func due(_ done: Int, of total: Int, now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        if done < total, let previous = last, now >= previous, now - previous < 125_000_000 {
            return false
        }
        last = now
        return true
    }
}

actor ImportEngine {
    let service: ImportServices
    private var busy = false

    init(_ service: ImportServices) { self.service = service }

    func prepare(_ items: [MediaItem], limited: Bool,
                 sameAccess: @escaping @Sendable () -> Bool = { true },
                 progress: @escaping @Sendable (ImportProgress) -> Void) async throws -> ImportPlan {
        guard !busy else { throw ImportStop.running }
        busy = true
        defer { busy = false }
        guard service.authorized(), sameAccess() else { throw ImportStop.access }
        guard let ledger = try? service.history() else { throw ImportStop.journal }
        defer { ledger.close() }
        var files = [ImportFile]()
        var issues = [ImportHold]()
        var reading = ImportMeter()
        progress(.reading(0, items.count))
        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            if index.isMultiple(of: 16) && (!service.authorized() || !sameAccess()) {
                throw ImportStop.access
            }
            do { files.append(try await service.inspect(item)) }
            catch is CancellationError { throw CancellationError() }
            catch { issues.append(ImportHold(item, .unavailable)) }
            if reading.due(index + 1, of: items.count) {
                progress(.reading(index + 1, items.count))
            }
        }
        try Task.checkCancellation()
        guard service.authorized(), sameAccess() else { throw ImportStop.access }
        var result = ImportPlan.assemble(files, unreadable: issues)
        result.limited = limited
        // Pending receipts require examination too. A confirmed library match
        // resolves an interruption without creating a second Photos asset.
        result.exclude { unit in
            let reason = ledger.exclusion(for: unit)
            return reason == .interrupted ? nil : reason
        }
        let count = result.units.count
        if count > 0 {
            progress(.checking(0, count))
            let matches = try await service.compare(result.units) { done in
                progress(.checking(done, count))
            }
            result.excludeExisting(matches)
        }
        result.exclude { ledger.exclusion(for: $0) }
        try Task.checkCancellation()
        guard service.authorized(), sameAccess() else { throw ImportStop.access }
        return result
    }

    func write(_ units: [ImportUnit], sameAccess: @escaping @Sendable () -> Bool = { true },
               progress: @escaping @Sendable (ImportProgress) -> Void) async -> WriteReport {
        guard !busy else { return WriteReport(stop: .running) }
        busy = true
        defer { busy = false }
        guard !units.isEmpty else { return WriteReport() }
        guard var ledger = try? service.history() else { return WriteReport(stop: .journal) }
        defer { ledger.close() }
        var remaining = ImportUnit.totalBytes(units)
        var result = WriteReport()
        var consecutiveFailures = 0
        var saving = ImportMeter()
        progress(.saving(0, units.count))
        for (i, unit) in units.enumerated() {
            if Task.isCancelled { result.stop = .paused; break }
            guard service.authorized(), sameAccess() else { result.stop = .access; break }
            if i.isMultiple(of: 16) || unit.bytes > 80_000_000 {
                guard ImportPlan.fits(remaining, available: service.capacity()) else { result.stop = .space; break }
            }
            var problem: HoldReason?
            if let reason = ledger.exclusion(for: unit) { problem = reason }
            else {
                do { try unit.files.forEach(service.validate) }
                catch is CancellationError { result.stop = .paused; break }
                catch { problem = .altered }
            }
            if problem == nil {
                if Task.isCancelled { result.stop = .paused; break }
                guard sameAccess() else { result.stop = .access; break }
                do { try ledger.append(.started, unit: unit) }
                catch { result.stop = .journal; break }
                do {
                    try await service.save(unit)
                    result.saved += 1
                    consecutiveFailures = 0
                    // Once PhotoKit commits, the receipt must be recorded even
                    // if the user asked to pause while saving this asset.
                    do { try ledger.append(.saved, unit: unit) }
                    catch { result.stop = .journal }
                } catch {
                    switch error {
                    case SaveProblem.permission: result.stop = .access
                    case SaveProblem.notCommitted:
                        problem = .rejected
                        consecutiveFailures += 1
                    case SaveProblem.changed: problem = .altered
                    case is CancellationError: result.stop = .paused
                    default:
                        // A success without a reliable callback is quarantined.
                        problem = .interrupted
                        result.stop = .uncertain
                    }
                    if result.stop != .uncertain {
                        do { try ledger.append(.failed, unit: unit) }
                        catch { result.stop = .journal }
                    }
                }
            }
            if let problem { result.problems += unit.files.map { ImportHold($0.item, problem) } }
            if result.stop != .paused && result.stop != .access { result.attempted += 1 }
            remaining -= unit.bytes
            if saving.due(result.attempted, of: units.count) {
                progress(.saving(result.attempted, units.count))
            }
            if consecutiveFailures >= 3 && result.stop == nil { result.stop = .failedBatch }
            if result.stop != nil { break }
        }
        return result
    }
}
