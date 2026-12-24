import Foundation

/// One report macOS wrote when something went wrong.
public struct ProblemReport: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable, CaseIterable {
        case crash, hang, memory, panic, overuse
    }

    public var file: String
    public var kind: Kind
    /// The app, or the program if it isn't part of one.
    public var name: String
    public var bundleID: String?
    public var version: String
    public var date: Date
    /// In plain words.
    public var reason: String
    /// For developers: the raw kind and the place it happened.
    public var detail: String
    public var isFromApple: Bool

    public var id: String {
        file
    }

    public init(
        file: String, kind: Kind, name: String, bundleID: String? = nil, version: String, date: Date, reason: String,
        detail: String, isFromApple: Bool
    ) {
        self.file = file
        self.kind = kind
        self.name = name
        self.bundleID = bundleID
        self.version = version
        self.date = date
        self.reason = reason
        self.detail = detail
        self.isFromApple = isFromApple
    }
}

public enum CrashReports {
    public static let folders = [
        NSHomeDirectory() + "/Library/Logs/DiagnosticReports", "/Library/Logs/DiagnosticReports",
    ]

    public static func all(in folders: [String] = folders) -> [ProblemReport] {
        var reports: [ProblemReport] = []
        for folder in folders {
            for place in [folder, folder + "/Retired"] {
                for name in AppInventory.contents(place) {
                    let ext = fileExtension(of: name)
                    guard ext == "ips" || ext == "diag" || ext == "panic" || ext == "hang" else { continue }
                    let path = place + "/" + name
                    guard let data = readReport(at: path) else { continue }
                    if let report = parse(data, file: path) { reports.append(report) }
                }
            }
        }
        return reports.sorted { $0.date > $1.date }
    }

    private static func fileExtension(of name: String) -> Substring {
        guard let dot = name.lastIndex(of: ".") else { return "" }
        return name[name.index(after: dot)...]
    }

    /// Checks file size before reading, and reads only the first 64 KB of plain-text reports.
    private static func readReport(at path: String) -> Data? {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0, info.st_size < 64 << 20 else { return nil }
        var first: UInt8 = 0
        guard pread(fd, &first, 1, 0) == 1 else { return nil }
        let limit = first == UInt8(ascii: "{") ? Int(info.st_size) : min(Int(info.st_size), 1 << 16)
        var data = Data(count: limit)
        let readCount = data.withUnsafeMutableBytes { buf -> Int in
            guard let base = buf.baseAddress else { return -1 }
            var total = 0
            while total < limit {
                let n = pread(fd, base + total, limit - total, off_t(total))
                if n < 0, errno == EINTR { continue }
                if n <= 0 { break }
                total += n
            }
            return total
        }
        guard readCount > 0 else { return nil }
        if readCount < limit { data.removeSubrange(readCount...) }
        return data
    }

    static func parse(_ data: Data, file: String) -> ProblemReport? {
        data.first == UInt8(ascii: "{") ? parseJSON(data, file: file) : parseText(data, file: file)
    }

    // MARK: .ips

    /// Two JSON objects: a line about the report, then the report.
    private static func parseJSON(_ data: Data, file: String) -> ProblemReport? {
        guard let end = data.firstIndex(of: 10),
              let header = try? JSONSerialization.jsonObject(with: data[..<end]) as? [String: Any],
              let date = (header["timestamp"] as? String).flatMap(date)
        else { return nil }
        let body = (try? JSONSerialization.jsonObject(with: data[(end + 1)...])) as? [String: Any] ?? [:]
        // A report on request, while the program kept running.
        if header["is_simulated"] as? Int == 1 || body["isSimulated"] as? Int == 1 { return nil }
        let program = header["app_name"] as? String ?? header["name"] as? String ?? body["procName"] as? String ?? ""
        let path = body["procPath"] as? String ?? ""
        var report = ProblemReport(
            file: file, kind: .crash, name: appName(program: program, path: path),
            bundleID: header["bundleID"] as? String, version: header["app_version"] as? String ?? "", date: date,
            reason: "", detail: "", isFromApple: header["is_first_party"] as? Int == 1
        )
        switch header["bug_type"] as? String {
        case "309", "109", "308", "385":
            (report.reason, report.detail) = explain(crash: body)
        case "298":
            report.kind = .memory
            report.name = body["largestProcess"] as? String ?? "macOS"
            report.reason = "The Mac ran out of memory while this was using the most"
            report.detail = "Memory pressure"
            report.isFromApple = false
        case "210", "110":
            report.kind = .panic
            report.name = "macOS"
            report.reason = "The whole Mac stopped and restarted"
            report.detail = String((body["panicString"] as? String ?? "").prefix(200))
            report.isFromApple = true
        case "288", "228":
            report.kind = .hang
            report.reason = "Stopped responding"
        default: return nil
        }
        return report
    }

    /// The app someone would recognise, rather than one of its helpers.
    private static func appName(program: String, path: String) -> String {
        guard let app = StartupItems.appPath(of: path) else { return program.isEmpty ? "Unknown" : program }
        return ((app as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    static func explain(crash body: [String: Any]) -> (reason: String, detail: String) {
        let exception = body["exception"] as? [String: Any] ?? [:]
        let termination = body["termination"] as? [String: Any] ?? [:]
        let type = exception["type"] as? String ?? ""
        let signal = exception["signal"] as? String ?? ""
        let space = termination["namespace"] as? String ?? ""
        let indicator = termination["indicator"] as? String ?? ""
        let reason = switch (type, signal, space) {
        case (_, _, "CODESIGNING"): "macOS stopped it because its signature isn't valid"
        case (_, _, "DYLD"): "A part it needs is missing or doesn't fit"
        case (_, _, "TCC"): "It used something private without asking first"
        case ("EXC_BAD_ACCESS", _, _): "It used memory that wasn't its own"
        case ("EXC_BREAKPOINT", _, _), ("EXC_BAD_INSTRUCTION", _, _): "It noticed something was wrong and stopped"
        case ("EXC_CRASH", "SIGABRT", _): "It gave up after an error"
        case ("EXC_GUARD", _, _): "It misused something macOS protects"
        case ("EXC_RESOURCE", _, _): "It used more than macOS allows"
        case ("EXC_CRASH", "SIGKILL", _): "macOS ended it"
        case ("EXC_ARITHMETIC", _, _): "It made an impossible calculation"
        default: "It stopped unexpectedly"
        }
        let place = faultingImage(in: body).map { "in \($0)" }
        return (reason, [type, signal, indicator, place ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
    }

    /// The part of the program that was running, skipping the system's own error handling.
    private static func faultingImage(in body: [String: Any]) -> String? {
        guard let threads = body["threads"] as? [[String: Any]], let images = body["usedImages"] as? [[String: Any]],
              let number = body["faultingThread"] as? Int, threads.indices.contains(number),
              let frames = threads[number]["frames"] as? [[String: Any]]
        else { return nil }
        let names = frames.compactMap { frame -> String? in
            guard let index = frame["imageIndex"] as? Int, images.indices.contains(index) else { return nil }
            return images[index]["name"] as? String
        }
        return names
            .first { !$0.hasPrefix("libsystem_") && !$0.hasPrefix("libc++") && $0 != "libobjc.A.dylib" && $0 != "dyld" }
            ?? names.first
    }

    // MARK: .diag

    /// Lines like "Event:            disk writes".
    private static func parseText(_ data: Data, file: String) -> ProblemReport? {
        var fields: [String: String] = [:]
        for line in String(decoding: data.prefix(1 << 16), as: UTF8.self).split(separator: "\n").prefix(80) {
            guard let colon = line.firstIndex(of: ":"), !line.hasPrefix(" ") else { continue }
            let key = String(line[..<colon])
            if fields[key] ==
                nil { fields[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) }
        }
        guard let command = fields["Command"], let event = fields["Event"],
              let date = fields["Date/Time"].flatMap(date)
        else { return nil }
        let path = fields["Path"] ?? ""
        let (kind, reason): (ProblemReport.Kind, String) = switch event {
        case "disk writes": (.overuse, "Wrote an unusual amount to the drive")
        case "cpu usage": (.overuse, "Kept the processor busy for a long time")
        case "wakeups": (.overuse, "Woke the processor unusually often")
        case "hang": (.hang, "Stopped responding for a while")
        default: (.overuse, "Used more than usual (\(event))")
        }
        let detail = ["Writes", "CPU", "Wakeups", "Duration"].compactMap { key in fields[key].map { "\(key): \($0)" } }
        return ProblemReport(
            file: file, kind: kind, name: appName(program: command, path: path), bundleID: fields["Identifier"],
            version: (fields["Version"] ?? "").replacing(/\s\(.*/, with: "").replacing("???", with: ""), date: date,
            reason: reason, detail: detail.first ?? event,
            isFromApple: path.hasPrefix("/System/") || path.hasPrefix("/usr/") && !path.hasPrefix("/usr/local/")
        )
    }

    /// "2026-12-23 18:27:46.00 -0600"
    static func date(_ text: String) -> Date? {
        DateParsing.parsePOSIXTimestamp(text, allowFractionalAndSpaceBeforeZone: true)
    }
}
