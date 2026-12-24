import DiskKit
import SwiftUI

/// Everything right of the sidebar, for one drive or folder.
struct TargetView: View {
    @Environment(AppModel.self) private var model
    let session: ScanSession

    var body: some View {
        VStack(spacing: 0) {
            banners
            Group {
                switch session.phase {
                case .idle: ReadyView(session: session)
                case .scanning: ScanningView(session: session)
                case let .failed(message): failure(message)
                case .finished: ResultsView(session: session)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(.smooth(duration: 0.3), value: session.phase)
        .navigationTitle(session.name)
    }

    @ViewBuilder private var banners: some View {
        if LaunchOptions.current.isTestMode {
            Banner(
                symbol: "testtube.2",
                tint: .purple,
                text: "Test mode: files can only be changed on the test drives."
            )
        }
        if model.trashReminder.isVisible {
            Banner(
                symbol: "trash",
                tint: .blue,
                text: model.trashReminder.text,
                onDismiss: { model.trashReminder.dismiss() }
            ) {
                Button("Open Trash") { TrashReminder.openTrash() }
            }
        }
        if !model.basket.interruptedDeletes.isEmpty {
            let count = model.basket.interruptedDeletes.count.counted("item")
            Banner(
                symbol: "arrow.uturn.backward.circle", tint: .orange,
                text: "A delete was interrupted last time. \(count) can be put back where they were."
            ) {
                Button("Put Back") { model.basket.putBackInterrupted() }
            }
        }
        if !model.basket.interruptedCopies.isEmpty {
            Banner(
                symbol: "doc.on.doc", tint: .orange,
                text: "A move was interrupted last time. The originals are safe, but an unfinished copy was left behind."
            ) {
                Button("Move Copy to Trash") { model.basket.discardInterruptedCopies() }
            }
        }
        if let drive = model.basket.waitingDrives.first {
            Banner(
                symbol: "externaldrive.badge.questionmark",
                tint: .orange,
                text: "An interrupted delete left something hidden on “\(drive)”. Connect that drive to put it back."
            )
        }
        if !model.isConnected(session.target) {
            Banner(
                symbol: "externaldrive.badge.xmark",
                tint: .orange,
                text: "This drive is disconnected. You're looking at the last scan."
            )
        }
        if model.needsNewScan(session) {
            Banner(
                symbol: "externaldrive", tint: .orange,
                text: "This drive was reconnected since the scan. Scan it again before changing anything."
            ) { rescanButton }
        }
        if case let .finished(outcome) = session.phase {
            switch outcome {
            case .cancelled:
                Banner(
                    symbol: "exclamationmark.circle",
                    tint: .orange,
                    text: "The scan was stopped early, so sizes are incomplete."
                ) { rescanButton }
            case .tooLarge:
                Banner(
                    symbol: "exclamationmark.circle",
                    tint: .orange,
                    text: "There are too many items to show at once. Scan a single folder instead."
                )
            case .disconnected:
                Banner(
                    symbol: "exclamationmark.circle",
                    tint: .orange,
                    text: "The drive went away during the scan, so sizes are incomplete."
                )
            case .complete:
                if !session.hidesUnreadableNotice { unreadableBanner }
            }
        }
        if let notice = session.notice {
            Banner(symbol: "info.circle", text: notice, onDismiss: { session.notice = nil })
        }
    }

    private var rescanButton: some View {
        Button("Scan Again") { session.startScan() }
    }

    @ViewBuilder private var unreadableBanner: some View {
        let isStartup = session.volume?.kind == .startup
        if session.privateCount > 0, model.access != .granted {
            Banner(
                symbol: "lock", tint: .orange,
                text: "macOS kept \(session.privateCount.counted("folder")) private, so sizes are too low. "
                    + "Full Disk Access lets GGEZ System measure them.",
                onDismiss: { session.hidesUnreadableNotice = true }
            ) {
                Button("Give Access…") { model.showsAccessGuide = true }
            }
        } else if session.failedCount > 0 || (session.unreadableCount > 0 && !isStartup) {
            // On the startup drive, what's left belongs to macOS itself. That's normal, and only
            // mentioned where the unaccounted space is explained.
            let count = isStartup ? session.failedCount : session.unreadableCount
            Banner(
                symbol: "lock",
                text: "Couldn't read \(count.counted("folder")), so sizes may be a little low.",
                onDismiss: { session.hidesUnreadableNotice = true }
            )
        }
    }

    private func failure(_ message: String) -> some View {
        ContentUnavailableView {
            Label("Couldn't scan \(session.name)", systemImage: "externaldrive.badge.exclamationmark")
        } description: {
            Text(message)
        } actions: {
            Button("Try Again") { session.startScan() }.buttonStyle(.glassProminent)
            if model.access == .denied {
                Button("Give Access…") { model.showsAccessGuide = true }.buttonStyle(.glass)
            }
        }
    }
}

/// A drive that hasn't been scanned yet.
private struct ReadyView: View {
    let session: ScanSession

    var body: some View {
        VStack(spacing: 34) {
            if let volume = session.volume {
                VStack(spacing: 4) {
                    Text(volume.name).font(.largeTitle.weight(.semibold))
                    Text(volume.format + (volume.isReadOnly ? " · Read-only" : "")).foregroundStyle(.secondary)
                }
                CapacityRing(volume: volume)
            } else {
                Image(systemName: "folder").font(.system(size: 60)).foregroundStyle(.secondary)
                Text(session.name).font(.largeTitle.weight(.semibold))
            }
            Button {
                session.startScan()
            } label: {
                Text("Scan").font(.title3.weight(.medium)).padding(.horizontal, 28).padding(.vertical, 5)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
        .padding(30)
    }
}

private struct ScanningView: View {
    let session: ScanSession

    var body: some View {
        VStack(spacing: 22) {
            Group {
                if let preview = session.preview, preview.layout.totalSize > 0 {
                    SunburstView(
                        snapshot: preview.tree, layout: preview.layout, revision: 0, hovered: .constant(nil),
                        isInteractive: false
                    )
                } else {
                    ProgressView().controlSize(.large)
                }
            }
            .frame(maxWidth: 520, maxHeight: 520)
            VStack(spacing: 10) {
                if let fraction {
                    ProgressView(value: fraction).frame(width: 320)
                } else {
                    ProgressView().progressViewStyle(.linear).frame(width: 320)
                }
                Text("\(session.progress.items.formatted()) items · \(Int(session.elapsed).formatted()) s")
                    .monospacedDigit()
                Text(PathMapper.system.finderPath(session.waitingFolder ?? session.progress.currentPath))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 420)
            }
            Button("Cancel") { session.cancelScan() }
                .buttonStyle(.glass).controlSize(.large).keyboardShortcut(.cancelAction)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // On top, so nothing moves when it comes and goes.
        .overlay(alignment: .top) {
            if let folder = session.waitingFolder { WaitingNotice(folder: folder) }
        }
        .animation(.smooth(duration: 0.3), value: session.waitingFolder)
    }

    /// Bytes found out of bytes used. Shared files are counted twice until the end, so stop short of full.
    private var fraction: Double? {
        guard let used = session.volume?.used, used > 0 else { return nil }
        return min(0.98, Double(session.progress.bytes) / Double(used))
    }
}

/// Shown when a scan looks stuck because macOS is waiting for the user.
private struct WaitingNotice: View {
    @Environment(AppModel.self) private var model
    let folder: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "hand.raised.fill").font(.title2).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text("macOS may be asking for permission").fontWeight(.semibold)
                Text(
                    "It hasn't opened “\(name)” yet. Look for a prompt, which can be on another display or behind a window."
                )
                .foregroundStyle(.secondary)
                if model.access == .denied {
                    Text("Full Disk Access avoids these prompts.").foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if model.access == .denied {
                Button("Give Access…") { model.showsAccessGuide = true }.controlSize(.small)
            }
        }
        .font(.callout)
        .padding(14)
        .frame(maxWidth: 520, alignment: .leading)
        // Solid, because the chart's colours behind it would make the text hard to read.
        .background(Color(nsColor: .windowBackgroundColor), in: .rect(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.orange.opacity(0.45)) }
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .padding(.top, 14)
        .transition(.move(edge: .top).combined(with: .opacity))
        .accessibilityElement(children: .contain)
        .onChange(of: folder, initial: true) {
            AccessibilityNotification.Announcement("macOS may be asking for permission to open \(name)").post()
        }
    }

    private var name: String {
        (PathMapper.system.finderPath(folder) as NSString).lastPathComponent
    }
}
