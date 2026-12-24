import Foundation
import HelperKit
import Observation
import Synchronization
import SystemActions
import SystemKit

/// Holds what the tools found, so switching between them doesn't start over.
@Observable
final class SystemModel {
    let helper: HelperModel
    let actions: SystemActions
    @ObservationIgnored let source: any SystemSource

    @ObservationIgnored private(set) lazy var using = UsingModel(system: self)
    @ObservationIgnored private(set) lazy var recorder = RecorderModel(system: self)
    @ObservationIgnored private(set) lazy var startup = StartupModel(system: self)
    @ObservationIgnored private(set) lazy var timeline = TimelineModel(system: self)
    @ObservationIgnored private(set) lazy var performance = PerformanceModel(system: self)
    @ObservationIgnored private(set) lazy var crashes = CrashesModel(system: self)
    @ObservationIgnored private(set) lazy var drives = DriveHealthModel(system: self)
    @ObservationIgnored private(set) lazy var permissions = PermissionsModel(system: self)
    @ObservationIgnored private(set) lazy var apps = AppsModel(system: self)
    @ObservationIgnored private(set) lazy var archives = ArchivesModel()

    init(options: LaunchOptions = .current) {
        let mode: SystemActions.Mode = options.confinement.map { .test(drives: $0) } ?? .live
        let helper = HelperModel(mode: mode, demo: options.isDemo ? !options.hidesHelper : nil)
        self.helper = helper
        actions = SystemActions(mode: mode)
        source = options.isDemo ? DemoSource(hasHelper: !options.hidesHelper) : LiveSource(
            helper: helper.link,
            storage: options.storage
        )
    }
}

/// Lets background work reach the helper while it's there.
final nonisolated class HelperLink: Sendable {
    private let current = Mutex<HelperClient?>(nil)

    var client: HelperClient? {
        current.withLock(\.self)
    }

    func set(_ client: HelperClient?) {
        let old = current.withLock { current in
            defer { current = client }
            return current
        }
        if old !== client { old?.close() }
    }
}

/// Whether the part that runs as administrator is there and answers.
@Observable
final class HelperModel {
    enum State: Equatable {
        case checking
        case missing
        /// Installed, but from another version of the app.
        case outdated
        case ready
        case silent(String)
        /// This copy of the app can't use one.
        case unavailable(String)
    }

    private(set) var state = State.checking
    var isSheetShown = false
    var problem: String?
    private(set) var isWorking = false

    @ObservationIgnored let link = HelperLink()
    /// Doesn't change while the app runs; resolved off the main thread on first check.
    private nonisolated static let cachedRequirement = Mutex<String??>(nil)

    private nonisolated static func resolveRequirement() -> String? {
        if let known = cachedRequirement.withLock(\.self) { return known }
        let computed = CodeIdentity.team().flatMap {
            CodeIdentity.requirement(identifier: Helper.label, team: $0)
        }
        cachedRequirement.withLock { $0 = computed }
        return computed
    }

    @ObservationIgnored private let mode: SystemActions.Mode
    @ObservationIgnored private let demo: Bool?
    @ObservationIgnored private var refreshing: Task<Void, Never>?

    init(mode: SystemActions.Mode, demo: Bool?) {
        self.mode = mode
        self.demo = demo
        if let demo { state = demo ? .ready : .missing }
    }

    var isReady: Bool {
        state == .ready
    }

    /// Worth mentioning that it could be set up.
    var isOffered: Bool {
        switch state {
        case .missing, .outdated, .silent: true
        case .checking, .ready, .unavailable: false
        }
    }

    func refresh() async {
        // Asking twice at once would open two connections.
        if let refreshing { return await refreshing.value }
        let task = Task { await check() }
        refreshing = task
        await task.value
        refreshing = nil
    }

    private func check() async {
        guard demo == nil else { return }
        guard mode == .live else {
            state = .unavailable("Only the installed app, signed with your developer certificate, can use the helper.")
            return
        }
        let requirement = await inBackground { _ in Self.resolveRequirement() }
        guard let requirement else {
            state = .unavailable("Only the installed app, signed with your developer certificate, can use the helper.")
            return
        }
        guard HelperInstaller.isInstalled else {
            link.set(nil)
            state = .missing
            return
        }
        if state == .ready, let client = link.client, await version(client) == Helper.version { return }
        let client = HelperClient(requirement: requirement)
        switch await version(client) {
        case Helper.version:
            link.set(client)
            state = .ready
        case nil:
            client.close()
            link.set(nil)
            state = .silent("The helper is installed but doesn't answer. Setting it up again usually helps.")
        default:
            client.close()
            link.set(nil)
            state = .outdated
        }
    }

    private func version(_ client: HelperClient) async -> Int? {
        try? await client.run(.version, as: Int.self)
    }

    func install() async {
        await perform { mode throws(ActionError) in try HelperInstaller.install(mode: mode) }
    }

    func remove() async {
        link.set(nil)
        await perform { mode throws(ActionError) in try HelperInstaller.remove(mode: mode) }
    }

    private func perform(_ work: (SystemActions.Mode) throws(ActionError) -> Void) async {
        isWorking = true
        defer { isWorking = false }
        problem = nil
        do throws(ActionError) {
            try work(mode)
        } catch {
            // Empty when the user pressed Cancel.
            problem = error.message.isEmpty ? nil : error.message
        }
        state = demo == nil ? .checking : state
        await refresh()
    }

    /// Lets the helper quit right away.
    func disconnect() {
        link.set(nil)
    }
}
