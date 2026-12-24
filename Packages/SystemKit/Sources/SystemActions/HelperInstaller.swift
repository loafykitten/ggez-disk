import AppKit
import Foundation
import HelperKit

/// Installs and removes the helper, once, with the administrator password.
///
/// Apple's newer way needs a notarised app. This is the older one: a file in
/// `/Library/PrivilegedHelperTools` and one that tells launchd about it.
public enum HelperInstaller {
    static let tool = "/Library/PrivilegedHelperTools/" + Helper.label
    static let daemon = "/Library/LaunchDaemons/" + Helper.label + ".plist"

    public static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: tool) && FileManager.default.fileExists(atPath: daemon)
    }

    /// The copy inside the app.
    public static var bundled: String {
        Bundle.main.bundlePath + "/Contents/Library/HelperTools/" + Helper.label
    }

    static let daemonFile = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
    <key>Label</key><string>\(Helper.label)</string>
    <key>Program</key><string>\(tool)</string>
    <key>ProgramArguments</key><array><string>\(tool)</string></array>
    <key>MachServices</key><dict><key>\(Helper.label)</key><true/></dict>
    <key>AssociatedBundleIdentifiers</key><string>\(Helper.appIdentifier)</string>
    </dict>
    </plist>
    """

    /// Runs as root. The app's folder can be changed by other programs of the user, so the helper is
    /// copied to a place only root can write to first, and it's that copy that is checked and used.
    static func installScript(source: String, requirement: String) -> String {
        """
        set -eu
        export PATH=/usr/bin:/bin:/usr/sbin:/sbin
        umask 022
        work=$(mktemp -d /private/var/root/ggez-helper.XXXXXXXX)
        trap 'rm -rf "$work"' EXIT
        cp \(quoted(source)) "$work/helper"
        codesign --verify --strict -R=\(quoted(requirement)) "$work/helper"
        cat > "$work/daemon.plist" <<'GGEZ_END'
        \(daemonFile)
        GGEZ_END
        plutil -lint -s "$work/daemon.plist"
        launchctl bootout system/\(Helper.label) 2>/dev/null || true
        mkdir -p /Library/PrivilegedHelperTools
        install -o root -g wheel -m 755 "$work/helper" \(quoted(tool))
        install -o root -g wheel -m 644 "$work/daemon.plist" \(quoted(daemon))
        launchctl enable system/\(Helper.label)
        launchctl bootstrap system \(quoted(daemon))
        """
    }

    static var removeScript: String {
        """
        export PATH=/usr/bin:/bin:/usr/sbin:/sbin
        launchctl bootout system/\(Helper.label) 2>/dev/null
        rm -f \(quoted(daemon)) \(quoted(tool))
        """
    }

    /// For the shell: nothing inside single quotes has a meaning, except the quote itself.
    static func quoted(_ text: String) -> String {
        "'" + text.replacing("'", with: "'\\''") + "'"
    }

    /// For AppleScript.
    static func literal(_ text: String) -> String {
        "\"" + text.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"") + "\""
    }

    @MainActor
    public static func install(mode: SystemActions.Mode) throws(ActionError) {
        guard mode == .live else { throw ActionError("Test mode doesn't change anything on this Mac.") }
        guard let team = CodeIdentity.team(),
              let requirement = CodeIdentity.requirement(identifier: Helper.label, team: team)
        else { throw ActionError("The helper needs an app that's signed with your developer certificate.") }
        guard FileManager.default.fileExists(atPath: bundled)
        else { throw ActionError("The helper is missing from the app.") }
        try run(
            installScript(source: bundled, requirement: requirement),
            prompt: "GGEZ System wants to set up its helper."
        )
    }

    @MainActor
    public static func remove(mode: SystemActions.Mode) throws(ActionError) {
        guard mode == .live else { throw ActionError("Test mode doesn't change anything on this Mac.") }
        try run(removeScript, prompt: "GGEZ System wants to remove its helper.")
    }

    /// Shows macOS's own password window.
    @MainActor
    private static func run(_ script: String, prompt: String) throws(ActionError) {
        let source = "do shell script \(literal(script)) with prompt \(literal(prompt)) with administrator privileges"
        var problem: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&problem)
        guard let problem else { return }
        // -128: the user pressed Cancel.
        if problem[NSAppleScript.errorNumber] as? Int == -128 { throw ActionError("") }
        throw ActionError(problem[NSAppleScript.errorMessage] as? String ?? "macOS didn't allow it.")
    }
}
