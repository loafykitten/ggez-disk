import Foundation
import Security

/// Who vouches for a program.
public enum Signature: Codable, Sendable, Hashable {
    case apple
    case developer(name: String, team: String)
    /// Signed, but by nobody in particular. Common for tools built on this Mac.
    case unnamed
    case none
    case unknown

    public var name: String {
        switch self {
        case .apple: "Apple"
        case let .developer(name, _): name
        case .unnamed: "No named developer"
        case .none: "Not signed"
        case .unknown: "Unknown"
        }
    }

    public var team: String? {
        if case let .developer(_, team) = self { team } else { nil }
    }

    /// Never changes once made.
    private nonisolated(unsafe) static let appleRequirement: SecRequirement? = {
        var requirement: SecRequirement?
        SecRequirementCreateWithString("anchor apple" as CFString, [], &requirement)
        return requirement
    }()

    /// Faster than `of(_:)` when only checking whether Apple signed it: skips copying certificates.
    public static func isApple(_ path: String) -> Bool {
        var code: SecStaticCode?
        guard let appleRequirement,
              SecStaticCodeCreateWithPath(URL(filePath: path) as CFURL, [], &code) == errSecSuccess, let code
        else { return false }
        let flags = SecCSFlags(rawValue: kSecCSDoNotValidateResources | kSecCSDoNotValidateExecutable)
        return SecStaticCodeCheckValidity(code, flags, appleRequirement) == errSecSuccess
    }

    /// Says who signed it. Doesn't check every file inside an app, which would take very long.
    public static func of(_ path: String) -> Signature {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(filePath: path) as CFURL, [], &code) == errSecSuccess, let code
        else { return .unknown }
        let flags = SecCSFlags(rawValue: kSecCSDoNotValidateResources | kSecCSDoNotValidateExecutable)
        let status = SecStaticCodeCheckValidity(code, flags, nil)
        if status == errSecCSUnsigned { return .none }
        guard status == errSecSuccess else { return .unknown }
        if let appleRequirement,
           SecStaticCodeCheckValidity(code, flags, appleRequirement) == errSecSuccess { return .apple }
        var info: CFDictionary?
        let details = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, details, &info) == errSecSuccess, let info = info as? [CFString: Any]
        else { return .unknown }
        guard let certificate = (info[kSecCodeInfoCertificates] as? [SecCertificate])?.first else { return .unnamed }
        let subject = SecCertificateCopySubjectSummary(certificate) as String? ?? ""
        return .developer(name: developerName(subject), team: info[kSecCodeInfoTeamIdentifier] as? String ?? "")
    }

    /// "Developer ID Application: Some Company (ABCDE12345)" is about some company.
    static func developerName(_ subject: String) -> String {
        var name = subject
        if let colon = name.range(of: ": ") { name = String(name[colon.upperBound...]) }
        if let open = name.range(of: " (", options: .backwards), name.hasSuffix(")") {
            name = String(name[..<open.lowerBound])
        }
        return name
    }
}
