import Foundation

/// Which process wrote to which file, from what `fs_usage` prints.
///
/// The names it prints are as the process gave them: often relative to a folder that isn't shown,
/// and cut off at the front when long. So a name is only ever compared with the end of a full path.
public struct WriteTrace: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Hashable {
        public var process: String
        /// Full, relative, or missing its beginning.
        public var name: String
        /// Bytes sent to the drive. Zero if it was only opened for writing.
        public var bytes: Int64

        public init(process: String, name: String, bytes: Int64) {
            self.process = process
            self.name = name
            self.bytes = bytes
        }
    }

    public var entries: [Entry]
    /// Too much happened to keep track of all of it.
    public var isTruncated: Bool

    public init(entries: [Entry] = [], isTruncated: Bool = false) {
        self.entries = entries
        self.isTruncated = isTruncated
    }
}

/// Adds up `fs_usage` lines as they arrive.
public struct WriteTally: Sendable {
    private struct Key: Hashable {
        var process: String
        var name: String
    }

    private var bytes: [Key: Int64] = [:]
    private var isTruncated = false
    private let limit: Int

    public init(limit: Int = 200_000) {
        self.limit = limit
    }

    public mutating func add(_ line: some StringProtocol) {
        guard let write = Self.parse(line) else { return }
        let key = Key(process: write.process, name: write.name)
        if bytes[key] == nil, bytes.count >= limit {
            isTruncated = true
            return
        }
        bytes[key, default: 0] += write.bytes
    }

    public var trace: WriteTrace {
        WriteTrace(
            entries: bytes.map { WriteTrace.Entry(process: $0.key.process, name: $0.key.name, bytes: $0.value) }
                .sorted { ($0.bytes, $1.name, $1.process) > ($1.bytes, $0.name, $0.process) },
            isTruncated: isTruncated
        )
    }

    /// Lines look like
    /// `13:07:37.284406  open   F=4  (RWC_T__________)  file.bin   0.000076   dd.1090880`
    /// `13:07:51.004638    WrData[A]   D=0x041a1e90  B=0x100000 /dev/disk3s1  file.bin   0.000468 W dd.1091300`
    static func parse(_ line: some StringProtocol) -> WriteTrace.Entry? {
        let bytes = Array(line.utf8)
        let space = UInt8(ascii: " ")
        func skipSpaces(_ index: Int) -> Int {
            var index = index
            while index < bytes.count, bytes[index] == space {
                index += 1
            }
            return index
        }
        func wordEnd(_ index: Int) -> Int {
            var index = index
            while index < bytes.count, bytes[index] != space {
                index += 1
            }
            return index
        }
        func word(_ range: Range<Int>) -> String {
            String(decoding: bytes[range], as: UTF8.self)
        }

        let callStart = skipSpaces(wordEnd(0))
        let callEnd = wordEnd(callStart)
        guard callEnd > callStart, callEnd < bytes.count else { return nil }
        let call = word(callStart ..< callEnd)
        let isData = call.hasPrefix("WrData")
        guard isData || call == "open" || call == "openat" || call == "open_nocancel" || call == "openat_nocancel"
        else { return nil }

        var index = skipSpaces(callEnd)
        var size: Int64 = 0
        var isWriting = isData
        // Fields before the name each start with something a name practically never does.
        fields: while index < bytes.count {
            let end = wordEnd(index)
            let field = word(index ..< end)
            if field.hasPrefix("F=") || field.hasPrefix("D=0x") || field.hasPrefix("O=0x") || field
                .hasPrefix("/dev/disk")
            {
                index = skipSpaces(end)
            } else if field.hasPrefix("B=0x") {
                size = Int64(field.dropFirst(4), radix: 16) ?? 0
                index = skipSpaces(end)
            } else if field.hasPrefix("["), !field.contains("]/") {
                // "[  2]" is an error: the file wasn't opened.
                return nil
            } else if !isData, field.hasPrefix("("), field.hasSuffix(")"), field.contains("_") {
                isWriting = field.dropFirst().prefix(2).contains("W")
                index = skipSpaces(end)
            } else {
                break fields
            }
        }
        guard isWriting, index < bytes.count else { return nil }

        // From the end: "process.thread", maybe "W", and the time it took.
        guard let dot = bytes.lastIndex(of: UInt8(ascii: ".")), dot > index,
              bytes[(dot + 1)...].allSatisfy({ $0 >= 48 && $0 <= 57 || $0 == space })
        else { return nil }
        guard let time = durationRange(in: bytes, from: index, to: dot) else { return nil }
        var processStart = skipSpaces(time.upperBound)
        if processStart + 1 < dot, bytes[processStart] == UInt8(ascii: "W"), bytes[processStart + 1] == space {
            processStart = skipSpaces(processStart + 1)
        }
        var nameEnd = time.lowerBound
        while nameEnd > index, bytes[nameEnd - 1] == space {
            nameEnd -= 1
        }
        guard processStart < dot, nameEnd > index else { return nil }
        var name = word(index ..< nameEnd)
        // "[-2]//private/…" is a name relative to the working folder; "[5]/x" to an open folder.
        if name.hasPrefix("["), let close = name.firstIndex(of: "]") {
            name = String(name[name.index(after: close)...])
            if name.hasPrefix("//") { name.removeFirst() } else if name.hasPrefix("/") { name.removeFirst() }
        }
        guard !name.isEmpty else { return nil }
        return WriteTrace.Entry(process: word(processStart ..< dot), name: name, bytes: size)
    }

    /// The last thing shaped like " 0.000076 ". File names and process names can contain dots too.
    private static func durationRange(in bytes: [UInt8], from start: Int, to end: Int) -> Range<Int>? {
        func isDigit(_ index: Int) -> Bool {
            index < bytes.count && bytes[index] >= 48 && bytes[index] <= 57
        }
        var index = end - 1
        while index > start {
            // Six digits behind the dot, a space after them, digits before.
            if bytes[index] == UInt8(ascii: "."), (1 ... 6).allSatisfy({ isDigit(index + $0) }),
               index + 7 < bytes.count, bytes[index + 7] == UInt8(ascii: " "), isDigit(index - 1)
            {
                var first = index - 1
                while first > start, isDigit(first - 1) {
                    first -= 1
                }
                if bytes[first - 1] == UInt8(ascii: " ") { return first ..< index + 7 }
            }
            index -= 1
        }
        return nil
    }
}
