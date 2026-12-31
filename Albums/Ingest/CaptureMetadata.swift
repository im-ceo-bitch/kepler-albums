import Foundation

enum CaptureMetadata {
    static func normalizedID(_ value: String?) -> String? {
        guard let id = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty, id.utf8.count <= 128, id != "00000000-0000-0000-0000-000000000000",
              id.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              id.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return id.lowercased()
    }

    /// EXIF without an offset denotes local wall-clock time. Missing or malformed
    /// metadata stays nil so a filesystem copy date never becomes a capture date.
    static func exifDate(_ value: String?, offset: String?, fraction: String?) -> Date? {
        guard let value, value.utf8.count == 19 else { return nil }
        let bytes = Array(value.utf8)
        guard bytes[4] == 58, bytes[7] == 58, bytes[10] == 32, bytes[13] == 58, bytes[16] == 58 else {
            return nil
        }
        let parts = value.split(whereSeparator: { $0 == " " || $0 == ":" })
        guard parts.map(\.count) == [4, 2, 2, 2, 2, 2] else { return nil }
        guard parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return nil }
        let fields = parts.compactMap { Int($0) }
        guard fields.count == 6, fields[0] > 0 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        if let offset, !offset.trimmingCharacters(in: .whitespaces).isEmpty {
            guard offset.utf8.count == 6 else { return nil }
            let values = offset.dropFirst().split(separator: ":")
            guard offset.first == "+" || offset.first == "-", values.map(\.count) == [2, 2],
                  values.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
                  let h = Int(values[0]), let m = Int(values[1]), (0...59).contains(m), (0...14).contains(h),
                  h != 14 || m == 0,
                  let zone = TimeZone(secondsFromGMT: (offset.first == "-" ? -1 : 1) * (h * 3600 + m * 60))
            else { return nil }
            calendar.timeZone = zone
        } else {
            calendar.timeZone = .current
        }
        let components = DateComponents(year: fields[0], month: fields[1], day: fields[2],
                                        hour: fields[3], minute: fields[4], second: fields[5])
        guard components.isValidDate(in: calendar), let date = calendar.date(from: components) else { return nil }
        let digits = fraction?.prefix(9).prefix { $0.isASCII && $0.isNumber } ?? ""
        let residual = Double("0." + digits) ?? 0
        return date.addingTimeInterval(residual)
    }
}
