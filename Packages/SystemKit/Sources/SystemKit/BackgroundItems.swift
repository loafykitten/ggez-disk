import Foundation

/// An entry in Apple's own list of things that may run in the background.
public struct BackgroundItem: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable {
        case app, loginItem, agent, daemon, extensionPart, other
    }

    public var id: String
    public var name: String
    public var developer: String?
    public var team: String?
    public var kind: Kind
    public var identifier: String
    public var place: String?
    public var isOn: Bool
    /// The user switched it off in System Settings.
    public var isBlocked: Bool
    public var lastUse: Date?
    /// Zero for items of the whole Mac.
    public var user: Int

    public init(
        id: String, name: String, developer: String?, team: String? = nil, kind: Kind, identifier: String,
        place: String? = nil, isOn: Bool, isBlocked: Bool = false, lastUse: Date? = nil, user: Int
    ) {
        self.id = id
        self.name = name
        self.developer = developer
        self.team = team
        self.kind = kind
        self.identifier = identifier
        self.place = place
        self.isOn = isOn
        self.isBlocked = isBlocked
        self.lastUse = lastUse
        self.user = user
    }

    /// From `sfltool dumpbtm`. Nil if it doesn't look like it used to.
    public static func parse(_ text: String) -> [BackgroundItem]? {
        guard text.contains("Records for UID") else { return nil }
        var items: [BackgroundItem] = [], fields: [String: String] = [:], user = 0
        func finish() {
            defer { fields.removeAll(keepingCapacity: true) }
            guard let id = fields["UUID"], let identifier = fields["Identifier"] else { return }
            func value(_ key: String) -> String? {
                fields[key].flatMap { $0.isEmpty || $0 == "(null)" ? nil : $0 }
            }
            let state = fields["Disposition"] ?? ""
            items.append(BackgroundItem(
                id: "\(user):\(id)", name: value("Name") ?? identifier, developer: value("Developer Name"),
                team: value("Team Identifier"), kind: kind(fields["Type"] ?? ""),
                // "16.dev.example.helper": the number is a kind.
                identifier: stripNumericPrefix(identifier),
                place: value("Executable Path") ?? value("URL").flatMap(path),
                isOn: state.contains("[enabled"), isBlocked: state.contains("disallowed"),
                lastUse: value("Last Use").flatMap(date), user: user
            ))
        }
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = trimSpaces(rawLine)
            if let uid = parseUIDHeader(line) {
                finish()
                user = uid
            } else if isItemHeader(line) {
                finish()
            } else if let colon = line.range(of: ": ") {
                let keySlice = line[..<colon.lowerBound]
                // Lists inside an entry look like "#1: …" and aren't about the entry itself.
                if !keySlice.hasPrefix("#") {
                    let key = String(keySlice)
                    if fields[key] == nil {
                        fields[key] = String(trimSpaces(line[colon.upperBound...]))
                    }
                }
            }
        }
        finish()
        return items
    }

    private static func trimSpaces(_ text: Substring) -> Substring {
        var start = text.startIndex, end = text.endIndex
        while start < end, text[start] == " " || text[start] == "\t" {
            start = text.index(after: start)
        }
        while end > start {
            let prev = text.index(before: end)
            if text[prev] == " " || text[prev] == "\t" { end = prev } else { break }
        }
        return text[start ..< end]
    }

    private static func parseUIDHeader(_ line: Substring) -> Int? {
        guard line.hasPrefix("Records for UID ") else { return nil }
        let rest = line.dropFirst("Records for UID ".count)
        guard let space = rest.firstIndex(of: " "), rest[space...].hasPrefix(" :") else { return nil }
        return Int(rest[..<space])
    }

    private static func isItemHeader(_ line: Substring) -> Bool {
        let utf8 = line.utf8
        guard utf8.count >= 3, utf8.first == UInt8(ascii: "#"), utf8.last == UInt8(ascii: ":") else { return false }
        let digits = utf8.dropFirst().dropLast()
        return digits.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    private static func stripNumericPrefix(_ identifier: String) -> String {
        let utf8 = identifier.utf8
        var idx = utf8.startIndex
        while idx < utf8.endIndex, utf8[idx] >= 48, utf8[idx] <= 57 {
            idx = utf8.index(after: idx)
        }
        guard idx > utf8.startIndex, idx < utf8.endIndex, utf8[idx] == UInt8(ascii: ".") else { return identifier }
        return String(decoding: utf8[utf8.index(after: idx)...], as: UTF8.self)
    }

    private static func kind(_ text: String) -> Kind {
        if text.contains("daemon") { return .daemon }
        if text.contains("agent") { return .agent }
        if text.hasPrefix("login item") { return .loginItem }
        if text.hasPrefix("app") { return .app }
        for word in ["dock tile", "quicklook", "spotlight", "background tasks"] where text.hasPrefix(word) {
            return .extensionPart
        }
        return .other
    }

    private static func path(_ text: String) -> String? {
        if text.hasPrefix("file://") { return URL(string: text)?.path(percentEncoded: false) }
        return text.hasPrefix("/") ? text : nil
    }

    /// Parses `"yyyy-MM-dd HH:mm:ss+HH:MM"`, `"...+HHMM"`, or `"...Z"` without allocating a DateFormatter.
    static func date(_ text: String) -> Date? {
        DateParsing.parsePOSIXTimestamp(text, allowFractionalAndSpaceBeforeZone: false)
    }
}

/// Fast ASCII parser for macOS POSIX timestamps (`yyyy-MM-dd HH:mm:ss[.fff][ ]{Z|±HH[:]MM}`),
/// avoiding per-item `DateFormatter` construction.
enum DateParsing {
    static func parsePOSIXTimestamp(_ text: String, allowFractionalAndSpaceBeforeZone: Bool) -> Date? {
        let bytes = Array(text.utf8)
        let n = bytes.count
        guard n >= 20 else { return nil }
        func digits(_ start: Int, _ count: Int) -> Int? {
            guard start + count <= n else { return nil }
            var value = 0
            for i in start ..< (start + count) {
                let b = bytes[i]
                guard b >= 48, b <= 57 else { return nil }
                value = value * 10 + Int(b - 48)
            }
            return value
        }
        guard bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"),
              bytes[10] == UInt8(ascii: " "), bytes[13] == UInt8(ascii: ":"), bytes[16] == UInt8(ascii: ":"),
              let year = digits(0, 4), let month = digits(5, 2), let day = digits(8, 2),
              let hour = digits(11, 2), let minute = digits(14, 2), let second = digits(17, 2),
              (1 ... 12).contains(month), (1 ... 31).contains(day),
              (0 ... 23).contains(hour), (0 ... 59).contains(minute), (0 ... 59).contains(second)
        else { return nil }

        var idx = 19
        if allowFractionalAndSpaceBeforeZone {
            if idx < n, bytes[idx] == UInt8(ascii: ".") {
                idx += 1
                let fracStart = idx
                while idx < n, bytes[idx] >= 48, bytes[idx] <= 57 {
                    idx += 1
                }
                guard idx > fracStart else { return nil }
            }
            guard idx < n, bytes[idx] == UInt8(ascii: " ") else { return nil }
            idx += 1
        }

        let offsetSeconds: Int
        guard idx < n else { return nil }
        if bytes[idx] == UInt8(ascii: "Z"), idx + 1 == n {
            offsetSeconds = 0
        } else if bytes[idx] == UInt8(ascii: "+") || bytes[idx] == UInt8(ascii: "-") {
            let sign = bytes[idx] == UInt8(ascii: "+") ? 1 : -1
            idx += 1
            guard let tzHour = digits(idx, 2) else { return nil }
            idx += 2
            if idx < n, bytes[idx] == UInt8(ascii: ":") { idx += 1 }
            guard let tzMin = digits(idx, 2), idx + 2 == n, tzHour <= 23, tzMin <= 59 else { return nil }
            offsetSeconds = sign * (tzHour * 3600 + tzMin * 60)
        } else {
            return nil
        }

        guard let days = daysSinceUnixEpoch(year: year, month: month, day: day) else { return nil }
        let totalSeconds = days * 86400 + Int64(hour * 3600 + minute * 60 + second - offsetSeconds)
        return Date(timeIntervalSince1970: TimeInterval(totalSeconds))
    }

    /// Howard Hinnant's civil-from-days inverse, exact for the proleptic Gregorian calendar.
    private static func daysSinceUnixEpoch(year: Int, month: Int, day: Int) -> Int64? {
        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDay = switch month {
        case 2: isLeap ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
        guard day <= maxDay else { return nil }
        let y = Int64(year - (month <= 2 ? 1 : 0))
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = Int64(month)
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}
