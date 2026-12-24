import Foundation

/// Reads which processors a program is made for.
public enum MachO {
    public struct Architectures: OptionSet, Codable, Sendable, Hashable {
        public let rawValue: Int
        public init(rawValue: Int) {
            self.rawValue = rawValue
        }

        public static let appleSilicon = Architectures(rawValue: 1)
        public static let intel = Architectures(rawValue: 2)
        /// 32-bit Intel or PowerPC, which macOS stopped running long ago.
        public static let obsolete = Architectures(rawValue: 4)

        /// Needs Rosetta, which goes away for most programs in macOS 28.
        public var isIntelOnly: Bool {
            contains(.intel) && !contains(.appleSilicon)
        }
    }

    /// Nil if it isn't a program or library.
    public static func architectures(of path: String) -> Architectures? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var header = [UInt8](repeating: 0, count: 4096)
        let count = pread(descriptor, &header, header.count, 0)
        return count >= 8 ? architectures(in: header[..<count]) : nil
    }

    static func architectures(in header: ArraySlice<UInt8>) -> Architectures? {
        let bytes = Array(header)
        func big(_ offset: Int) -> UInt32 {
            bytes[offset ..< offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }
        guard bytes.count >= 8 else { return nil }
        switch big(0) {
        case 0xCFFA_EDFE, 0xCEFA_EDFE: return kind(big(4).byteSwapped)
        case 0xFEED_FACE, 0xFEED_FACF: return kind(big(4))
        case 0xCAFE_BABE, 0xCAFE_BABF:
            // Java files start with the same four bytes, followed by a version of at least 45.
            let count = Int(big(4)), size = big(0) == 0xCAFE_BABF ? 32 : 20
            guard count > 0, count < 30 else { return nil }
            var result: Architectures = []
            for index in 0 ..< count where 8 + index * size + 4 <= bytes.count {
                result.formUnion(kind(big(8 + index * size)))
            }
            return result.isEmpty ? nil : result
        default: return nil
        }
    }

    private static func kind(_ processor: UInt32) -> Architectures {
        switch processor {
        case 0x0100_000C, 0x0200_000C: .appleSilicon
        case 0x0100_0007: .intel
        default: .obsolete
        }
    }
}
