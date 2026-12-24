import AppKit
import Darwin
import Foundation
import HelperKit
import ProcessKit
import SystemKit

/// Why something wasn't done.
public struct ActionError: Error, Sendable, Equatable, LocalizedError {
    public var message: String
    /// The process that's in the way, if macOS said so.
    public var blocker: Int32?

    public init(_ message: String, blocker: Int32? = nil) {
        self.message = message
        self.blocker = blocker
    }

    public var errorDescription: String? {
        message
    }
}

/// The only code that quits programs, ejects drives and switches startup items.
public struct SystemActions: Sendable {
    /// In test mode nothing may happen to the Mac, except ejecting a test drive.
    public enum Mode: Sendable, Equatable {
        case live
        case test(drives: [String])
    }

    private let mode: Mode

    public init(mode: Mode) {
        self.mode = mode
    }

    public var isTest: Bool {
        mode != .live
    }

    private func requireLive() throws(ActionError) {
        guard mode == .live else { throw ActionError("Test mode doesn't change anything on this Mac.") }
    }

    // MARK: Quitting

    /// Whether the user may end it, and it wouldn't log them out.
    public static func canQuit(_ process: RunningProcess) -> Bool {
        guard process.isMine, process.started != nil, process.pid > 1, process.pid != getpid() else { return false }
        // Preview, Terminal and Safari come with macOS, but are apps like any other.
        let apps = ["/System/Applications/", "/System/Cryptexes/App/System/Applications/"]
        if apps.contains(where: process.path.hasPrefix) { return true }
        return !["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/"].contains(where: process.path.hasPrefix)
    }

    /// What ends a program politely. Shells at a prompt ignore the usual signal, and expect the one
    /// they'd get from a closed window.
    static func signal(for process: RunningProcess) -> Int32 {
        ["zsh", "bash", "sh", "fish", "tcsh", "ksh", "dash"]
            .contains((process.path as NSString).lastPathComponent) ? SIGHUP : SIGTERM
    }

    /// Asks a program to quit. Apps can still ask to save changes. Never forces anything.
    @MainActor
    public func quit(_ process: RunningProcess) throws(ActionError) {
        try requireLive()
        guard Self.canQuit(process) else { throw ActionError("macOS needs this one, or it belongs to someone else.") }
        // Process IDs are used again. This must still be the one the user picked.
        guard let now = ProcessList.process(process.pid), now.started == process.started,
              now.user == process.user
        else {
            throw ActionError("“\(process.displayName)” already quit.")
        }
        if let app = NSRunningApplication(processIdentifier: process.pid), app.activationPolicy == .regular {
            guard app.terminate()
            else { throw ActionError("“\(process.displayName)” didn't accept being asked to quit.") }
            return
        }
        guard kill(process.pid, Self.signal(for: process)) == 0 else {
            throw ActionError("“\(process.displayName)” couldn't be stopped.")
        }
    }

    // MARK: Ejecting

    /// Ejects the whole drive the volume is on, the way Finder does. Never forces it.
    public func eject(_ mount: String) async throws(ActionError) {
        if case let .test(drives) = mode, !drives.contains(mount) {
            throw ActionError("Test mode only ejects the test drives.")
        }
        guard mount.hasPrefix("/Volumes/") else { throw ActionError("This drive can't be ejected.") }
        // A folder on another computer isn't a drive. It's only disconnected.
        var info = statfs()
        let isLocal = statfs(mount, &info) != 0 || info.f_flags & UInt32(MNT_LOCAL) != 0
        let output = await Command.run(
            "/usr/sbin/diskutil",
            isLocal ? ["eject", mount] : ["unmount", mount],
            timeout: 60
        )
        if output.isSuccess { return }
        throw Self.ejectProblem(output.text + output.errors, didTimeOut: output.didTimeOut)
    }

    /// "… failed to unmount: dissented by PID 78304 (/bin/sleep)"
    static func ejectProblem(_ text: String, didTimeOut: Bool = false) -> ActionError {
        if didTimeOut { return ActionError("macOS is still trying to eject it.") }
        guard let match = text.firstMatch(of: /dissented by PID ([0-9]+) \(([^\n]*)\)/) else {
            return ActionError("macOS couldn't eject it.")
        }
        let name = (String(match.2) as NSString).lastPathComponent
        // The kernel refuses for others, and then says nothing about who.
        guard let pid = Int32(match.1),
              pid > 0 else { return ActionError("macOS says it's still in use, but not by what.") }
        return ActionError("macOS says “\(name)” is still using it.", blocker: pid)
    }

    // MARK: Startup items

    /// Turns an item off or back on. Its file isn't changed.
    public func setStartupItem(_ item: StartupItem, isOn: Bool, helper: HelperClient?) async throws(ActionError) {
        try requireLive()
        guard item.canSwitch else { throw ActionError("This one can't be switched here.") }
        if item.scope == .system {
            guard let helper else { throw ActionError("Items for the whole Mac need the helper.") }
            do {
                _ = try await helper.run(.setDaemon(label: item.label, isOn: isOn), as: Bool.self)
            } catch {
                throw ActionError(error.localizedDescription)
            }
            return
        }
        let domain = "gui/\(getuid())", target = domain + "/" + item.label
        let result = await Command.run("/bin/launchctl", [isOn ? "enable" : "disable", target])
        guard result.isSuccess else { throw ActionError("macOS didn't accept the change.") }
        // Fails if it's already in the wanted state, which is fine.
        _ = isOn
            ? await Command.run("/bin/launchctl", ["bootstrap", domain, item.file])
            : await Command.run("/bin/launchctl", ["bootout", target])
    }

    public func deleteSnapshot(_ snapshot: LocalSnapshot, helper: HelperClient?) async throws(ActionError) {
        try requireLive()
        guard let helper else { throw ActionError("Deleting snapshots needs the helper.") }
        do {
            _ = try await helper.run(.deleteSnapshot(date: snapshot.id), as: Bool.self)
        } catch {
            throw ActionError(error.localizedDescription)
        }
    }
}
