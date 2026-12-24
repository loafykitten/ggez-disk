import Foundation
import Security

/// Who signed the running program, and what to demand from the one at the other end.
public enum CodeIdentity {
    /// The team of the running program. Nil when it's signed "to run locally", and then there is no
    /// way to recognise anyone.
    public static func team() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var fixed: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &fixed) == errSecSuccess, let fixed else { return nil }
        return team(of: fixed)
    }

    public static func team(of code: SecStaticCode) -> String? {
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, flags, &info) == errSecSuccess,
              let team = (info as? [CFString: Any])?[kSecCodeInfoTeamIdentifier] as? String, isValid(team: team)
        else { return nil }
        return team
    }

    /// It ends up inside a requirement, so it must be nothing but letters and digits.
    static func isValid(team: String) -> Bool {
        team.utf8.count == 10 && team.utf8.allSatisfy { (48 ... 57).contains($0) || (65 ... 90).contains($0) }
    }

    /// Signed by Apple's chain, by this team, under exactly this name, and not open to debuggers. The
    /// app's first version was, and still has the same name and team: another program could attach to
    /// an old copy and speak in its name.
    public static func requirement(identifier: String, team: String) -> String? {
        guard isValid(team: team) else { return nil }
        return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
            + " and !(entitlement[\"com.apple.security.get-task-allow\"] exists)"
    }
}
