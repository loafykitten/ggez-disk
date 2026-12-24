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
            defer { fields = [:] }
            guard let id = fields["UUID"], let identifier = fields["Identifier"] else { return }
            func value(_ key: String) -> String? {
                fields[key].flatMap { $0.isEmpty || $0 == "(null)" ? nil : $0 }
            }
            let state = fields["Disposition"] ?? ""
            items.append(BackgroundItem(
                id: "\(user):\(id)", name: value("Name") ?? identifier, developer: value("Developer Name"),
                team: value("Team Identifier"), kind: kind(fields["Type"] ?? ""),
                // "16.dev.example.helper": the number is a kind.
                identifier: identifier.replacing(/^[0-9]+\./, with: ""),
                place: value("Executable Path") ?? value("URL").flatMap(path),
                isOn: state.contains("[enabled"), isBlocked: state.contains("disallowed"),
                lastUse: value("Last Use").flatMap(date), user: user
            ))
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = line.trimmingCharacters(in: .whitespaces)
            if let match = line.wholeMatch(of: /Records for UID (-?[0-9]+) :.*/) {
                finish()
                user = Int(match.1) ?? 0
            } else if line.wholeMatch(of: /#[0-9]+:/) != nil {
                finish()
            } else if let colon = line.range(of: ": ") {
                let key = String(line[..<colon.lowerBound])
                // Lists inside an entry look like "#1: …" and aren't about the entry itself.
                if !key.hasPrefix("#"), fields[key] == nil {
                    fields[key] = String(line[colon.upperBound...]).trimmingCharacters(in: .whitespaces)
                }
            }
        }
        finish()
        return items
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

    private static func date(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ssxxx"
        return formatter.date(from: text)
    }
}
