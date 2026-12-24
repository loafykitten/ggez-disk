import Foundation
import IOKit.pwr_mgt

/// Something that keeps the Mac or its display from going to sleep.
public struct SleepBlocker: Sendable, Hashable, Identifiable {
    public enum Effect: Sendable {
        case display, system
    }

    public var id: UInt64
    /// Who is behind it. When a system service asks on an app's behalf, that's the app.
    public var pid: Int32
    /// The service that asked, if it did so for someone else.
    public var through: String?
    public var effect: Effect
    /// In the program's own words, such as "Playing audio".
    public var reason: String
    public var since: Date?

    public init(id: UInt64, pid: Int32, through: String?, effect: Effect, reason: String, since: Date?) {
        self.id = id
        self.pid = pid
        self.through = through
        self.effect = effect
        self.reason = reason
        self.since = since
    }

    public static func current() -> [SleepBlocker] {
        var result: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&result) == kIOReturnSuccess,
              let list = result?.takeRetainedValue() as? [NSNumber: [[String: Any]]]
        else { return [] }
        return list.flatMap { pid, entries in entries.compactMap { SleepBlocker($0, pid: pid.int32Value) } }
            .sorted { ($0.since ?? .distantPast, $0.id) < ($1.since ?? .distantPast, $1.id) }
    }

    init?(_ entry: [String: Any], pid: Int32) {
        let type = entry["AssertionTrueType"] as? String ?? entry["AssertType"] as? String ?? ""
        switch type {
        case "PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion": effect = .display
        case "PreventUserIdleSystemSleep", "PreventSystemSleep", "NoIdleSleepAssertion": effect = .system
        default: return nil
        }
        if let level = entry["AssertLevel"] as? NSNumber, level.intValue == 0 { return nil }
        let name = entry["AssertName"] as? String ?? ""
        // macOS holds this one whenever the display is on. It's a result, not a cause.
        if entry["Process Name"] as? String == "powerd", name.contains("while display is on") { return nil }
        let behalf = (entry["AssertionOnBehalfOfPID"] as? NSNumber)?.int32Value
        id = (entry["GlobalUniqueID"] as? NSNumber)?.uint64Value ?? 0
        self.pid = behalf ?? pid
        through = behalf == nil || behalf == pid ? nil : entry["Process Name"] as? String
        reason = name
        since = entry["AssertStartWhen"] as? Date
    }
}
