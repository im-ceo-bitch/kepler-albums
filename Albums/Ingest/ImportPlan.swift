import Foundation

enum HoldReason: String, Hashable, Sendable {
    case unavailable, repeated, unpaired, alreadyAdded, interrupted, visibleCopy, uncertain, altered, rejected

    var title: String {
        switch self {
        case .unavailable: return L("Could not inspect", "Не удалось прочитать")
        case .repeated: return L("Exact copies in selection", "Точные повторы в выборе")
        case .unpaired: return L("Check Live Photo pair", "Проверить пару Live Photo")
        case .alreadyAdded: return L("Previously added by Albums", "Ранее добавлены через «Альбомы»")
        case .interrupted: return L("Previous save unconfirmed", "Запись не подтверждена")
        case .visibleCopy: return L("Identical originals in Photos", "Совпадения в «Фото»")
        case .uncertain: return L("Cannot rule out a copy", "Возможны дубликаты")
        case .altered: return L("Source changed or unavailable", "Источник изменился или недоступен")
        case .rejected: return L("Photos could not save", "«Фото» не удалось сохранить")
        }
    }
}

struct ImportHold: Identifiable, Sendable {
    let name: String
    let reason: HoldReason
    let id: String
    init(_ item: MediaItem, _ reason: HoldReason) {
        if case .file(let url) = item.origin { name = url.lastPathComponent }
        else { name = L("Media", "Медиафайл") }
        self.reason = reason
        self.id = item.id
    }
}

struct ImportPlan: Sendable {
    var units: [ImportUnit] = []
    var holds: [ImportHold] = []
    var limited = false
    var bytes: Int64 { ImportUnit.totalBytes(units) }
    var liveCount: Int { units.filter { $0.pairedVideo != nil }.count }
    var videoCount: Int { units.filter { $0.primary.item.isVideo }.count }
    var fileCount: Int { units.count + liveCount }

    // Planning is deterministic in selection order. Copied resources are removed
    // before pairing so two copies of the same Live Photo still yield one asset.
    static func assemble(_ files: [ImportFile], unreadable: [ImportHold] = []) -> Self {
        var plan = Self(holds: unreadable)
        var resources = Set<String>()
        var aliases = [String: Set<String>]()
        var byIdentifier = [String: [ImportFile]]()
        var unique = [ImportFile]()
        for file in files {
            guard resources.insert(file.digest).inserted else {
                aliases[file.digest, default: []].insert(file.name)
                plan.holds.append(ImportHold(file.item, .repeated))
                continue
            }
            unique.append(file)
            if let key = file.liveID { byIdentifier[key, default: []].append(file) }
        }
        func includingAliases(_ source: ImportFile) -> ImportFile {
            guard var names = aliases[source.digest] else { return source }
            names.remove(source.name)
            var result = source
            result.comparisonAliases = names.sorted()
            return result
        }
        for file in unique {
            guard let key = file.liveID else {
                plan.units.append(ImportUnit(primary: includingAliases(file)))
                continue
            }
            guard let components = byIdentifier.removeValue(forKey: key) else { continue }
            guard !key.isEmpty, components.count == 2,
                  let still = components.first(where: { !$0.item.isVideo }),
                  let motion = components.first(where: { $0.item.isVideo }) else {
                plan.holds += components.map { ImportHold($0.item, .unpaired) }
                continue
            }
            plan.units.append(ImportUnit(primary: includingAliases(still), pairedVideo: includingAliases(motion)))
        }
        return plan
    }

    mutating func exclude(_ reason: (ImportUnit) -> HoldReason?) {
        var keep = [ImportUnit]()
        for unit in units {
            if let issue = reason(unit) {
                holds += unit.files.map { ImportHold($0.item, issue) }
            } else { keep.append(unit) }
        }
        units = keep
    }

    mutating func excludeExisting(_ known: KnownOriginals) {
        exclude {
            if known.matches.contains($0.id) { return .visibleCopy }
            return known.uncertain.contains($0.id) ? .uncertain : nil
        }
    }

    // Additional working room for PhotoKit and its database. No reservation is
    // implied. Capacity is measured again immediately before committing.
    static let margin: Int64 = 512 * 1_024 * 1_024
    static func fits(_ bytes: Int64, available: Int64?) -> Bool {
        guard bytes > 0, let available, available > margin else { return false }
        return bytes <= available - margin
    }
}
