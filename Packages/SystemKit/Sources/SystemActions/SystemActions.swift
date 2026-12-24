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

    /// What asking for "Quit" would really end.
    public struct QuitTarget: Sendable, Equatable {
        public var processes: [RunningProcess]
        /// The app as a whole, rather than single programs.
        public var isApp: Bool
        public var name: String
    }

    /// A helper of an app often holds the file or port. Ending just that could lose work or look like a
    /// crash, so it's the app that gets asked, if it's open.
    @MainActor
    public static func quitTarget(for processes: [RunningProcess]) -> QuitTarget? {
        // What was on screen may be gone by now, and its place taken by another copy of the same app.
        guard !processes.isEmpty, processes.allSatisfy({ ProcessList.process($0.pid)?.isSame(as: $0) == true })
        else { return nil }
        if let path = processes.first?.appPath, processes.allSatisfy({ $0.appPath == path }) {
            let copies = NSWorkspace.shared.runningApplications
                .filter { $0.bundleURL?.path == path && $0.activationPolicy != .prohibited }.map(\.processIdentifier)
            let owners = Set(processes.map { owner(of: $0, among: copies) })
            guard owners.count == 1 else { return nil }
            if let pid = owners.first ?? nil {
                guard let main = ProcessList.process(pid), canQuit(main) else { return nil }
                return QuitTarget(processes: [main], isApp: true, name: main.displayName)
            }
            // Nobody knows which copy they belong to. Then only they themselves are meant.
        }
        // Whoever started the others ends them too.
        let able = processes.filter(canQuit), ids = Set(able.map(\.pid))
        let leaders = able.filter { !ids.contains($0.parent) }
        let chosen = leaders.isEmpty ? able : leaders
        guard !chosen.isEmpty else { return nil }
        let names = Array(Set(chosen.map(\.name))).sorted()
        return QuitTarget(processes: chosen, isApp: false, name: names.formatted(.list(type: .and)))
    }

    /// The copy of the app that a process is, or was started by.
    private static func owner(of process: RunningProcess, among copies: [Int32]) -> Int32? {
        var current: RunningProcess? = process, steps = 0
        while let candidate = current, steps < 20 {
            if copies.contains(candidate.pid) { return candidate.pid }
            current = candidate.parent > 1 ? ProcessList.process(candidate.parent) : nil
            steps += 1
        }
        return nil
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
        if let app = NSRunningApplication(processIdentifier: process.pid), app.activationPolicy != .prohibited {
            guard app.terminate()
            else { throw ActionError("“\(process.displayName)” didn't accept being asked to quit.") }
            return
        }
        guard kill(process.pid, Self.signal(for: process)) == 0 else {
            throw ActionError("“\(process.displayName)” couldn't be stopped.")
        }
    }

    // MARK: Ejecting

    /// What tells one connected drive from the next. macOS gives a new number at every connection.
    public struct DriveIdentity: Sendable, Equatable {
        public var first: Int32
        public var second: Int32

        public init(first: Int32, second: Int32) {
            self.first = first
            self.second = second
        }
    }

    /// Ejects the whole drive the volume is on, the way Finder does. Never forces it.
    /// `expected`: the drive the user was looking at. Another one can appear in the same place.
    /// Between checking that and macOS acting on it there's a moment nobody can close. Ejecting loses
    /// nothing, so that's acceptable here.
    public func eject(_ mount: String, expected: DriveIdentity) async throws(ActionError) {
        if case let .test(drives) = mode, !drives.contains(mount) {
            throw ActionError("Test mode only ejects the test drives.")
        }
        guard mount.hasPrefix("/Volumes/") else { throw ActionError("This drive can't be ejected.") }
        var info = statfs()
        guard statfs(mount, &info) == 0, Self.text(info.f_mntonname) == mount,
              DriveIdentity(first: info.f_fsid.val.0, second: info.f_fsid.val.1) == expected
        else { throw ActionError("This drive was disconnected or replaced.") }
        // A folder on another computer isn't a drive. It's only disconnected. A drive is named by its
        // device, which can't come to mean another one the way a place can.
        let isLocal = info.f_flags & UInt32(MNT_LOCAL) != 0, device = Self.text(info.f_mntfromname)
        guard !isLocal || device.hasPrefix("/dev/disk") else { throw ActionError("This drive can't be ejected.") }
        let output = await Command.run(
            "/usr/sbin/diskutil",
            isLocal ? ["eject", device] : ["unmount", mount],
            timeout: 60
        )
        if output.isSuccess { return }
        throw Self.ejectProblem(output.text + output.errors, didTimeOut: output.didTimeOut)
    }

    private static func text(_ tuple: some BitwiseCopyable) -> String {
        withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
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
        let problem = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    returning: LaunchControl.apply(isOn: isOn, domain: domain, label: item.label, file: item.file)
                )
            }
        }
        if let problem { throw ActionError(problem) }
    }

    public func deleteSnapshot(_ snapshot: LocalSnapshot, helper: HelperClient?) async throws(ActionError) {
        try requireLive()
        guard let helper else { throw ActionError("Deleting snapshots needs the helper.") }
        do {
            _ = try await helper.run(.deleteSnapshot(id: snapshot.id), as: Bool.self)
        } catch {
            throw ActionError(error.localizedDescription)
        }
    }
}
