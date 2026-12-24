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
        let string = String(line)
        let added = string.utf8.withContiguousStorageIfAvailable { buffer -> Bool in
            add(buffer)
            return true
        }
        if added == nil {
            let copy = Array(string.utf8)
            copy.withUnsafeBufferPointer { add($0) }
        }
    }

    /// Parses directly from raw UTF-8 bytes so lines that aren't writes allocate nothing.
    public mutating func add(_ line: UnsafeBufferPointer<UInt8>) {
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

    static func parse(_ line: some StringProtocol) -> WriteTrace.Entry? {
        let string = String(line)
        if let parsed = string.utf8.withContiguousStorageIfAvailable({ parse($0) }) { return parsed }
        return Array(string.utf8).withUnsafeBufferPointer { parse($0) }
    }

    /// Lines look like
    /// `13:07:37.284406  open   F=4  (RWC_T__________)  file.bin   0.000076   dd.1090880`
    /// `13:07:51.004638    WrData[A]   D=0x041a1e90  B=0x100000 /dev/disk3s1  file.bin   0.000468 W dd.1091300`
    static func parse(_ bytes: UnsafeBufferPointer<UInt8>) -> WriteTrace.Entry? {
        let count = bytes.count
        guard count > 0 else { return nil }
        let space = UInt8(ascii: " ")
        func skipSpaces(_ index: Int) -> Int {
            var idx = index
            while idx < count, bytes[idx] == space {
                idx += 1
            }
            return idx
        }
        func wordEnd(_ index: Int) -> Int {
            var idx = index
            while idx < count, bytes[idx] != space {
                idx += 1
            }
            return idx
        }

        let callStart = skipSpaces(wordEnd(0))
        let callEnd = wordEnd(callStart)
        guard callEnd > callStart, callEnd < count else { return nil }
        let isData = hasPrefix(bytes, at: callStart, end: callEnd, "WrData")
        guard isData || isOpenCall(bytes, start: callStart, end: callEnd) else { return nil }

        guard let (index, size) = scanFields(bytes, from: skipSpaces(callEnd), isData: isData) else { return nil }

        // From the end: "process.thread", maybe "W", and the time it took.
        var dot = count - 1
        while dot > index, bytes[dot] != UInt8(ascii: ".") {
            let ch = bytes[dot]
            guard (ch >= 48 && ch <= 57) || ch == space else { return nil }
            dot -= 1
        }
        guard dot > index, bytes[dot] == UInt8(ascii: ".") else { return nil }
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
        var nameStart = index
        // "[-2]//private/…" is a name relative to the working folder; "[5]/x" to an open folder.
        if bytes[nameStart] == UInt8(ascii: "[") {
            var close = nameStart + 1
            while close < nameEnd, bytes[close] != UInt8(ascii: "]") {
                close += 1
            }
            if close < nameEnd {
                nameStart = close + 1
                if nameStart < nameEnd, bytes[nameStart] == UInt8(ascii: "/") {
                    nameStart += 1
                }
            }
        }
        guard nameStart < nameEnd else { return nil }
        let process = String(decoding: bytes[processStart ..< dot], as: UTF8.self)
        let name = String(decoding: bytes[nameStart ..< nameEnd], as: UTF8.self)
        return WriteTrace.Entry(process: process, name: name, bytes: size)
    }

    private static func scanFields(
        _ bytes: UnsafeBufferPointer<UInt8>, from start: Int, isData: Bool
    ) -> (index: Int, size: Int64)? {
        let count = bytes.count, space = UInt8(ascii: " ")
        var index = start, size: Int64 = 0, isWriting = isData
        while index < count {
            var end = index
            while end < count, bytes[end] != space {
                end += 1
            }
            if hasPrefix(bytes, at: index, end: end, "F=")
                || hasPrefix(bytes, at: index, end: end, "D=0x")
                || hasPrefix(bytes, at: index, end: end, "O=0x")
                || hasPrefix(bytes, at: index, end: end, "/dev/disk")
            {
                index = end
            } else if hasPrefix(bytes, at: index, end: end, "B=0x") {
                size = parseHex(bytes, start: index + 4, end: end)
                index = end
            } else if bytes[index] == UInt8(ascii: "["), !containsCloseSlash(bytes, start: index, end: end) {
                // "[  2]" is an error: the file wasn't opened.
                return nil
            } else if !isData, bytes[index] == UInt8(ascii: "("), end - index >= 3,
                      bytes[end - 1] == UInt8(ascii: ")"),
                      containsByte(bytes, start: index, end: end, UInt8(ascii: "_"))
            {
                isWriting = bytes[index + 1] == UInt8(ascii: "W")
                    || (index + 2 < end - 1 && bytes[index + 2] == UInt8(ascii: "W"))
                index = end
            } else {
                break
            }
            while index < count, bytes[index] == space {
                index += 1
            }
        }
        return isWriting && index < count ? (index, size) : nil
    }

    private static func isOpenCall(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        switch end - start {
        case 4: equals(bytes, start: start, "open")
        case 6: equals(bytes, start: start, "openat")
        case 13: equals(bytes, start: start, "open_nocancel")
        case 15: equals(bytes, start: start, "openat_nocancel")
        default: false
        }
    }

    private static func hasPrefix(
        _ bytes: UnsafeBufferPointer<UInt8>, at start: Int, end: Int, _ prefix: StaticString
    ) -> Bool {
        let len = prefix.utf8CodeUnitCount
        guard end - start >= len else { return false }
        return prefix.withUTF8Buffer { needle in
            for i in 0 ..< len where bytes[start + i] != needle[i] {
                return false
            }
            return true
        }
    }

    private static func equals(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, _ target: StaticString) -> Bool {
        let len = target.utf8CodeUnitCount
        return target.withUTF8Buffer { needle in
            for i in 0 ..< len where bytes[start + i] != needle[i] {
                return false
            }
            return true
        }
    }

    private static func containsByte(
        _ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int, _ target: UInt8
    ) -> Bool {
        for i in start ..< end where bytes[i] == target {
            return true
        }
        return false
    }

    private static func containsCloseSlash(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        guard end - start >= 2 else { return false }
        for i in start ..< (end - 1) where bytes[i] == UInt8(ascii: "]") && bytes[i + 1] == UInt8(ascii: "/") {
            return true
        }
        return false
    }

    private static func parseHex(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Int64 {
        guard start < end else { return 0 }
        var value: UInt64 = 0
        for i in start ..< end {
            let b = bytes[i]
            let digit: UInt64
            if b >= 48, b <= 57 {
                digit = UInt64(b - 48)
            } else if b >= 97, b <= 102 {
                digit = UInt64(b - 87)
            } else if b >= 65, b <= 70 {
                digit = UInt64(b - 55)
            } else {
                return 0
            }
            let (shifted, overflow) = value.multipliedReportingOverflow(by: 16)
            if overflow { return 0 }
            value = shifted | digit
        }
        return Int64(exactly: value) ?? 0
    }

    /// The last thing shaped like " 0.000076 ". File names and process names can contain dots too.
    private static func durationRange(
        in bytes: UnsafeBufferPointer<UInt8>,
        from start: Int,
        to end: Int
    ) -> Range<Int>? {
        let count = bytes.count
        func isDigit(_ index: Int) -> Bool {
            index < count && bytes[index] >= 48 && bytes[index] <= 57
        }
        var index = end - 1
        while index > start {
            // Six digits behind the dot, a space after them, digits before.
            if bytes[index] == UInt8(ascii: "."), index + 7 < count, bytes[index + 7] == UInt8(ascii: " "),
               isDigit(index - 1),
               isDigit(index + 1), isDigit(index + 2), isDigit(index + 3),
               isDigit(index + 4), isDigit(index + 5), isDigit(index + 6)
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
