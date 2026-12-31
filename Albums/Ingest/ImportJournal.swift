import Foundation

/// Append-only local receipts. Serialize intent before publishing to PhotoKit;
/// an interrupted transaction is never assumed to have failed. A record contains
/// only fixed-size content digests and an event kind, never a source path.
struct ImportJournal {
    enum Event: String, Codable { case started, saved, failed }
    private struct Record: Codable {
        var event: Event
        var keys: [String]
    }
    enum Failure: Error { case invalid, unavailable }
    private let handle: FileHandle
    private var states = [String: Event]()

    static func open() throws -> Self {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
        var folder = support.appendingPathComponent("ImportReceipts", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #if os(iOS)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try folder.setResourceValues(attributes)
        #endif
        return try Self(url: folder.appendingPathComponent("receipts-v1.jsonl"))
    }

    init(url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            #if os(iOS)
            try Data().write(to: url, options: [.withoutOverwriting, .completeFileProtection])
            #else
            try Data().write(to: url, options: .withoutOverwriting)
            #endif
        }
        handle = try FileHandle(forUpdating: url)
        let data = try handle.readToEnd() ?? Data()
        let decoder = JSONDecoder()
        // A torn final line cannot be a committed intent. If it was the ending
        // receipt instead, the previous started record remains quarantined.
        let end = data.lastIndex(of: 10).map { data.index(after: $0) } ?? data.startIndex
        for line in data[..<end].split(separator: 10) {
            let record = try decoder.decode(Record.self, from: Data(line))
            guard Self.valid(record.keys) else { throw Failure.invalid }
            apply(record)
        }
        if end < data.endIndex {
            try handle.truncate(atOffset: UInt64(end - data.startIndex))
            try handle.synchronize()
        }
        try handle.seekToEnd()
    }

    func close() { try? handle.close() }

    func exclusion(for unit: ImportUnit) -> HoldReason? {
        let values = unit.files.map { states[$0.digest] }
        if values.contains(.started) { return .interrupted }
        if values.allSatisfy({ $0 == .saved }) { return .alreadyAdded }
        return values.contains(.saved) ? .uncertain : nil
    }

    mutating func append(_ event: Event, unit: ImportUnit) throws {
        let record = Record(event: event, keys: unit.files.map(\.digest))
        guard Self.valid(record.keys) else { throw Failure.invalid }
        var data = try JSONEncoder().encode(record)
        data.append(10)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        apply(record)
    }

    private static func valid(_ keys: [String]) -> Bool {
        (1...2).contains(keys.count) && keys.allSatisfy { $0.utf8.count == 64 && $0.allSatisfy(\.isHexDigit) }
    }

    private mutating func apply(_ record: Record) {
        for key in record.keys { states[key] = record.event }
    }
}
