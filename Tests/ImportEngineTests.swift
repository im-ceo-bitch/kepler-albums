import Foundation
import XCTest
@testable import Albums

/// Drives the production planner, writer and durable receipt log. The source
/// and destination are synthetic; these tests must never ask for Photos access.
final class ImportEngineTests: XCTestCase {
    private func file(_ n: Int, bytes: Int64 = 10, video: Bool = false,
                      liveID: String? = nil, copyOf: Int? = nil) -> ImportFile {
        let url = URL(fileURLWithPath: "/fixtures/private-name-\(n).\(video ? "mov" : "heic")")
        let item = MediaItem(id: "source-\(n)", origin: .file(url), date: nil, isVideo: video)
        let hex = String(copyOf ?? n, radix: 16)
        let digest = String(repeating: "0", count: 64 - hex.count) + hex
        return ImportFile(item: item, url: url, bytes: bytes, digest: digest, captured: nil, liveID: liveID)
    }

    private func receiptURL() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("receipts.jsonl")
    }

    private func services(_ url: URL, files: [ImportFile] = []) -> ImportServices {
        let lookup = Dictionary(uniqueKeysWithValues: files.map { ($0.item.id, $0) })
        return ImportServices(
            history: { try ImportJournal(url: url) },
            inspect: { item in
                guard let value = lookup[item.id] else { throw ImportStop.scan }
                return value
            },
            compare: { _, _ in KnownOriginals() },
            capacity: { Int64.max },
            validate: { _ in },
            save: { _ in XCTFail("Unexpected Photos write") },
            authorized: { true }
        )
    }

    func testPairedVideoMayAppearFirstAndDuplicatesDoNotBreakThePair() {
        let clip = file(0, bytes: 40, video: true, liveID: "a")
        let photo = file(1, liveID: "a")
        let extra = file(2, liveID: "a", copyOf: 1)
        let single = file(3, video: true)
        let plan = ImportPlan.assemble([clip, single, extra, photo])
        XCTAssertEqual(plan.units.count, 2)
        XCTAssertEqual(plan.liveCount, 1)
        XCTAssertEqual(plan.videoCount, 1)
        XCTAssertEqual(plan.fileCount, 3)
        XCTAssertEqual(plan.bytes, 60)
        XCTAssertEqual(plan.units.first?.primary.item, extra.item)
        XCTAssertEqual(plan.units.first?.pairedVideo?.item, clip.item)
        XCTAssertEqual(plan.units.last?.primary.item, single.item)
        XCTAssertEqual(plan.holds.map(\.reason), [.repeated])
        XCTAssertEqual(plan.holds.first?.id, photo.item.id)
    }

    func testAmbiguousMissingAndEmptyIdentifiersHoldAllComponents() {
        let files = [
            file(1, liveID: "missing"),
            file(2, liveID: "triple"), file(3, video: true, liveID: "triple"), file(4, liveID: "triple"),
            file(5, video: true, liveID: "both"), file(6, video: true, liveID: "both"),
            file(7, liveID: ""), file(8, video: true, liveID: "")
        ]
        let plan = ImportPlan.assemble(files)
        XCTAssertTrue(plan.units.isEmpty)
        XCTAssertEqual(plan.holds.map(\.id), files.map(\.item.id))
        XCTAssertTrue(plan.holds.allSatisfy { $0.reason == .unpaired })
    }

    func testScopeChangeSinceReviewStopsBeforeWriting() async throws {
        let url = try receiptURL()
        let engine = ImportEngine(services(url))
        let report = await engine.write([ImportUnit(primary: file(1))],
                                        sameAccess: { false }, progress: { _ in })
        XCTAssertEqual(report.stop, .access)
        XCTAssertEqual(report.saved, 0)
        XCTAssertEqual(try Data(contentsOf: url).count, 0)
    }

    func testCancellationDuringValidationIsNotAChangedFile() async throws {
        let url = try receiptURL()
        var service = services(url)
        service.validate = { _ in throw CancellationError() }
        let report = await ImportEngine(service).write([ImportUnit(primary: file(1))], progress: { _ in })
        XCTAssertEqual(report.stop, .paused)
        XCTAssertTrue(report.problems.isEmpty)
        XCTAssertEqual(report.attempted, 0)
    }

    func testWholeArchiveAccountingAndSelectionOrder() {
        let files = (0..<8663).map { file($0, video: $0.isMultiple(of: 5), copyOf: $0 % 8500) }
        let plan = ImportPlan.assemble(files)
        XCTAssertEqual(plan.fileCount, 8500)
        XCTAssertEqual(plan.videoCount, 1700)
        XCTAssertEqual(plan.units.map(\.primary.item.id), files.prefix(8500).map(\.item.id))
        XCTAssertEqual(plan.holds.count + plan.fileCount, files.count)
        XCTAssertEqual(plan.holds.count, 163)
    }

    func testCapacityConservativeAtBoundaryAndWhenUnavailable() {
        let margin = ImportPlan.margin
        XCTAssertFalse(ImportPlan.fits(1, available: nil))
        XCTAssertFalse(ImportPlan.fits(0, available: .max))
        XCTAssertFalse(ImportPlan.fits(1, available: margin))
        XCTAssertFalse(ImportPlan.fits(10, available: margin + 9))
        XCTAssertTrue(ImportPlan.fits(10, available: margin + 10))
        XCTAssertFalse(ImportPlan.fits(.max, available: .max))
    }

    func testDurableJournalReplayTornTailAndNoSourcePaths() throws {
        let url = try receiptURL()
        let saved = ImportUnit(primary: file(1))
        let pending = ImportUnit(primary: file(2))
        let failed = ImportUnit(primary: file(3))
        var journal = try ImportJournal(url: url)
        try journal.append(.started, unit: saved)
        try journal.append(.saved, unit: saved)
        try journal.append(.started, unit: pending)
        try journal.append(.started, unit: failed)
        try journal.append(.failed, unit: failed)
        journal.close()

        let bytes = try Data(contentsOf: url)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("private-name"))
        try (bytes + Data("{\"event\":\"sav".utf8)).write(to: url)
        let replay = try ImportJournal(url: url)
        defer { replay.close() }
        XCTAssertEqual(replay.exclusion(for: saved), .alreadyAdded)
        XCTAssertEqual(replay.exclusion(for: pending), .interrupted)
        XCTAssertNil(replay.exclusion(for: failed))
        let partial = ImportUnit(primary: saved.primary, pairedVideo: file(4, video: true))
        XCTAssertEqual(replay.exclusion(for: partial), .uncertain)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testCorruptCompleteReceiptBlocksInspectionAndSaving() async throws {
        let url = try receiptURL()
        let bytes = Data("{\"event\":\"saved\",\"keys\":[\"bad\"]}\n".utf8)
        try bytes.write(to: url)
        let item = file(1)
        let engine = ImportEngine(services(url))
        do {
            _ = try await engine.prepare([item.item], limited: false, progress: { _ in })
            XCTFail("Invalid ledger must fail closed")
        } catch ImportStop.journal {}
        let report = await engine.write([ImportUnit(primary: item)], progress: { _ in })
        XCTAssertEqual(report.stop, .journal)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testPreparationReconcilesInterruptedHoldsAndUnavailableFiles() async throws {
        let url = try receiptURL()
        let files = (0..<5).map { file($0) }
        let units = files.map { ImportUnit(primary: $0) }
        var ledger = try ImportJournal(url: url)
        try ledger.append(.saved, unit: units[0])
        try ledger.append(.started, unit: units[1])
        try ledger.append(.started, unit: units[2])
        ledger.close()
        var service = services(url, files: files)
        service.compare = { candidates, progress in
            XCTAssertEqual(candidates.map(\.id), units.dropFirst().map(\.id))
            progress(candidates.count)
            return KnownOriginals(matches: [units[1].id], uncertain: [units[3].id])
        }
        let engine = ImportEngine(service)
        let selected = files.map(\.item) + [file(99).item]
        let plan = try await engine.prepare(selected, limited: true, progress: { _ in })
        XCTAssertTrue(plan.limited)
        XCTAssertEqual(plan.units.map(\.id), [units[4].id])
        XCTAssertEqual(Set(plan.holds.map(\.reason)),
                       [.unavailable, .alreadyAdded, .visibleCopy, .interrupted, .uncertain])
        XCTAssertEqual(plan.holds.count + plan.fileCount, selected.count)
    }

    func testAmbiguousLivePhotoHoldsBothOriginals() {
        var plan = ImportPlan.assemble([file(0, liveID: "x"), file(1, video: true, liveID: "x")])
        guard let pair = plan.units.first else { return XCTFail("Expected a pair") }
        plan.excludeExisting(KnownOriginals(uncertain: [pair.id]))
        XCTAssertEqual(plan.holds.map(\.reason), [.uncertain, .uncertain])
        XCTAssertEqual(plan.fileCount, 0)
        XCTAssertEqual(plan.bytes, 0)
    }

    func testDeniedAccessAndLowCapacityCannotReachSave() async throws {
        let url = try receiptURL()
        let unit = ImportUnit(primary: file(1))
        var service = services(url)
        service.authorized = { false }
        let denied = ImportEngine(service)
        do {
            _ = try await denied.prepare([unit.primary.item], limited: false, progress: { _ in })
            XCTFail("Denied access should block inspection")
        } catch ImportStop.access {}
        let blocked = await denied.write([unit], progress: { _ in })
        XCTAssertEqual(blocked.stop, .access)
        XCTAssertEqual(blocked.saved, 0)
        service.authorized = { true }
        service.capacity = { ImportPlan.margin + 9 }
        let report = await ImportEngine(service).write([unit], progress: { _ in })
        XCTAssertEqual(report.stop, .space)
        XCTAssertEqual(report.attempted, 0)
        XCTAssertEqual(try Data(contentsOf: url).count, 0)
    }

    func testSourceChangingBeforeCommitBlocksTheEntirePair() async throws {
        let url = try receiptURL()
        let pair = ImportUnit(primary: file(1, liveID: "x"), pairedVideo: file(2, video: true, liveID: "x"))
        var service = services(url)
        service.validate = { original in if original.item.isVideo { throw SaveProblem.changed } }
        let report = await ImportEngine(service).write([pair], progress: { _ in })
        XCTAssertNil(report.stop)
        XCTAssertEqual(report.saved, 0)
        XCTAssertEqual(report.attempted, 1)
        XCTAssertEqual(report.problems.map(\.reason), [.altered, .altered])
        XCTAssertEqual(try Data(contentsOf: url).count, 0)
    }

    func testConfirmedSaveIsDurableDespiteLateCancellationAndResume() async throws {
        let url = try receiptURL()
        let units = [ImportUnit(primary: file(1)), ImportUnit(primary: file(2))]
        var service = services(url)
        service.save = { unit in
            XCTAssertEqual(unit.id, units[0].id)
            // The system commits just as the user taps pause.
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let first = ImportEngine(service)
        let report = await Task { await first.write(units, progress: { _ in }) }.value
        XCTAssertEqual(report.stop, .paused)
        XCTAssertEqual(report.saved, 1)
        XCTAssertEqual(report.attempted, 1)

        service.save = { unit in XCTAssertEqual(unit.id, units[1].id) }
        let resumed = await ImportEngine(service).write(units, progress: { _ in })
        XCTAssertNil(resumed.stop)
        XCTAssertEqual(resumed.saved, 1)
        XCTAssertEqual(resumed.problems.map(\.reason), [.alreadyAdded])
        let ledger = try ImportJournal(url: url)
        defer { ledger.close() }
        XCTAssertTrue(units.allSatisfy { ledger.exclusion(for: $0) == .alreadyAdded })
    }

    func testEarlyCancellationAndPermissionLossLeaveRetryableReceipts() async throws {
        let url = try receiptURL()
        let unit = ImportUnit(primary: file(1))
        var service = services(url)
        service.save = { _ in throw CancellationError() }
        let cancelled = await ImportEngine(service).write([unit], progress: { _ in })
        XCTAssertEqual(cancelled.stop, .paused)
        XCTAssertEqual(cancelled.attempted, 0)
        service.save = { _ in throw SaveProblem.permission }
        let denied = await ImportEngine(service).write([unit], progress: { _ in })
        XCTAssertEqual(denied.stop, .access)
        XCTAssertEqual(denied.attempted, 0)
        service.save = { _ in }
        let final = await ImportEngine(service).write([unit], progress: { _ in })
        XCTAssertEqual(final.saved, 1)
    }

    func testUnknownCommitQuarantinedAcrossRelaunch() async throws {
        let url = try receiptURL()
        let units = [ImportUnit(primary: file(1)), ImportUnit(primary: file(2))]
        var service = services(url)
        service.save = { _ in throw SaveProblem.unknown }
        let report = await ImportEngine(service).write(units, progress: { _ in })
        XCTAssertEqual(report.stop, .uncertain)
        XCTAssertEqual(report.saved, 0)
        XCTAssertEqual(report.problems.map(\.reason), [.interrupted])
        let check = try ImportJournal(url: url)
        XCTAssertEqual(check.exclusion(for: units[0]), .interrupted)
        XCTAssertNil(check.exclusion(for: units[1]))
        check.close()
        let retry = await ImportEngine(services(url)).write([units[0]], progress: { _ in })
        XCTAssertEqual(retry.problems.map(\.reason), [.interrupted])
        XCTAssertEqual(retry.saved, 0)
    }

    func testThreeConsecutiveFailuresStopButOneSuccessResetsCounter() async throws {
        let url = try receiptURL()
        let units = (0..<7).map { ImportUnit(primary: file($0)) }
        var service = services(url)
        service.save = { unit in
            if unit.id != units[2].id { throw SaveProblem.notCommitted }
        }
        let report = await ImportEngine(service).write(units, progress: { _ in })
        XCTAssertEqual(report.stop, .failedBatch)
        XCTAssertEqual(report.attempted, 6)
        XCTAssertEqual(report.saved, 1)
        XCTAssertEqual(report.problems.map(\.reason), Array(repeating: .rejected, count: 5))
        let check = try ImportJournal(url: url)
        defer { check.close() }
        XCTAssertNil(check.exclusion(for: units[0]))
        XCTAssertEqual(check.exclusion(for: units[2]), .alreadyAdded)
        XCTAssertNil(check.exclusion(for: units[6]))
    }

    func testSecondWriterCannotEnterDuringSuspensionAtCommit() async throws {
        actor Reference {
            weak var engine: ImportEngine?
            func bind(_ value: ImportEngine) { engine = value }
            func verify(_ unit: ImportUnit) async {
                guard let engine else { return XCTFail("Missing writer") }
                let nested = await engine.write([unit], progress: { _ in })
                XCTAssertEqual(nested.stop, .running)
                XCTAssertEqual(nested.saved, 0)
            }
        }
        let reference = Reference()
        var service = services(try receiptURL())
        service.save = { unit in await reference.verify(unit) }
        let engine = ImportEngine(service)
        await reference.bind(engine)
        let report = await engine.write([ImportUnit(primary: file(1))], progress: { _ in })
        XCTAssertEqual(report.saved, 1)
        XCTAssertNil(report.stop)
    }
}

extension ImportEngineTests {
    func testRenamedCopiesRemainSearchableDuringDuplicateComparison() async throws {
        let files = [file(1), file(2, copyOf: 1), file(3, copyOf: 1), file(4)]
        var service = services(try receiptURL(), files: files)
        service.compare = { candidates, _ in
            XCTAssertEqual(candidates.count, 2)
            let candidate = try XCTUnwrap(candidates.first)
            XCTAssertEqual(candidate.primary.name, files[0].name)
            XCTAssertEqual(candidate.primary.comparisonNames, files.prefix(3).map(\.name))
            XCTAssertEqual(candidates.last?.primary.comparisonNames, [files[3].name])
            // The visible original in Photos uses the suppressed third name.
            let known = candidates.filter { $0.primary.comparisonNames.contains(files[2].name) }
            return KnownOriginals(matches: Set(known.map(\.id)))
        }
        let result = try await ImportEngine(service).prepare(files.map(\.item), limited: false, progress: { _ in })
        XCTAssertEqual(result.units.map(\.primary.item.id), [files[3].item.id])
        XCTAssertEqual(result.holds.map(\.reason), [.repeated, .repeated, .visibleCopy])
    }

    func testLivePhotoAliasesStayWithTheCorrectResource() throws {
        let files = [file(1, liveID: "pair"), file(2, video: true, liveID: "pair"),
                     file(3, liveID: "pair", copyOf: 1), file(4, video: true, liveID: "pair", copyOf: 2)]
        let plan = ImportPlan.assemble(files)
        let unit = try XCTUnwrap(plan.units.first)
        XCTAssertEqual(plan.liveCount, 1)
        XCTAssertEqual(unit.primary.comparisonNames, [files[0].name, files[2].name])
        XCTAssertEqual(unit.pairedVideo?.comparisonNames, [files[1].name, files[3].name])
        XCTAssertEqual(unit.bytes, 20)
        XCTAssertEqual(plan.holds.count, 2)
    }

    func testImpossibleCapacityCannotWrapOrReachWriter() async throws {
        let left = file(1, bytes: Int64.max - 3, liveID: "pair")
        let right = file(2, bytes: 4, video: true, liveID: "pair")
        let pair = ImportPlan.assemble([left, right])
        XCTAssertEqual(pair.bytes, .max)
        let engine = ImportEngine(services(try receiptURL()))
        for units in [pair.units, [ImportUnit(primary: left), ImportUnit(primary: right)],
                      [ImportUnit(primary: file(3, bytes: -1))]] {
            let report = await engine.write(units, progress: { _ in })
            XCTAssertEqual(report.stop, .space)
            XCTAssertEqual(report.attempted, 0)
        }
    }

    func testLosingScopeWhileInspectingAbortsBeforePhotoComparison() async throws {
        final class Access: @unchecked Sendable {
            private let lock = NSLock()
            private var allowed = true
            func revoke() { lock.withLock { allowed = false } }
            func check() -> Bool { lock.withLock { allowed } }
        }
        let access = Access()
        let files = (0..<128).map { file($0) }
        var service = services(try receiptURL(), files: files)
        let inspect = service.inspect
        service.inspect = { item in
            if item.id == files[0].item.id { access.revoke() }
            if item.id == files[16].item.id { XCTFail("Reading continued after scope change") }
            return try await inspect(item)
        }
        service.compare = { _, _ in
            XCTFail("A stale permission scope must block library comparisons")
            return KnownOriginals()
        }
        do {
            _ = try await ImportEngine(service).prepare(files.map(\.item), limited: false,
                                                       sameAccess: { access.check() }, progress: { _ in })
            XCTFail("Expected a stop due to permission scope change")
        } catch ImportStop.access {}
    }

    func testCancelledComparisonDoesNotRequireAPhotoKitCompletion() async throws {
        let gate = ImportReadGate()
        let stopped = expectation(description: "Cancel a request whose identifier arrived late")
        let task = Task {
            try await gate.read {
                withUnsafeCurrentTask { $0?.cancel() }
                return { stopped.fulfill() }
            }
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled read must not appear to be an absent copy")
        } catch is CancellationError {}
        await fulfillment(of: [stopped], timeout: 2)
        gate.complete("late")
    }

    func testStalledComparisonIsInconclusiveAndCancelsUnderlyingRequest() async throws {
        let gate = ImportReadGate(inactivity: .milliseconds(25))
        let stopped = expectation(description: "Cancel an unresponsive request")
        let result = try await gate.read {
            gate.receivedChunk()
            return { stopped.fulfill() }
        }
        XCTAssertNil(result)
        await fulfillment(of: [stopped], timeout: 2)
        gate.complete("late completion")
    }

    func testImmediateComparisonOnlyCompletesOnce() async throws {
        let gate = ImportReadGate()
        let result = try await gate.read {
            gate.receivedChunk()
            gate.complete("first")
            gate.complete("second")
            return { XCTFail("A completed request must not be cancelled") }
        }
        XCTAssertEqual(result, "first")
    }

    func testLargeImportThrottlesBurstsButReportsSlowAndFinalItemsImmediately() {
        var meter = ImportMeter()
        XCTAssertTrue(meter.due(1, of: 8663, now: 0))
        let updates = (2...8660).filter { meter.due($0, of: 8663, now: UInt64($0) * 100_000) }
        XCTAssertEqual(updates, [1250, 2500, 3750, 5000, 6250, 7500])
        XCTAssertTrue(meter.due(8661, of: 8663, now: 10_000_000_000))
        XCTAssertFalse(meter.due(8662, of: 8663, now: 10_000_000_001))
        XCTAssertTrue(meter.due(8663, of: 8663, now: 10_000_000_002))
    }
}
