import DiskKit
import HelperKit
import ProcessKit
import SwiftUI

/// Explains "Not accounted for", and measures folders only an administrator can read.
struct HiddenSpaceView: View {
    @Environment(AppModel.self) private var model
    let session: ScanSession

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SyntheticInfo.text(for: VolumeScan.unaccountedName, session: session)).fixedSize(
                horizontal: false,
                vertical: true
            )
            if session.unreadableCount > 0 {
                Divider()
                if let measured = session.hiddenSpace {
                    Text("As administrator, the helper found \(measured.size.formattedSize) in those folders.")
                        .fontWeight(.medium)
                    ForEach(measured.largest) { folder in
                        HStack {
                            PathText(path: PathMapper.system.finderPath(folder.path))
                            Spacer(minLength: 8)
                            Text(folder.allocated.formattedSize).monospacedDigit()
                        }
                        .font(.callout)
                    }
                    if measured.stillUnreadable > 0 {
                        Text("\(measured.stillUnreadable.counted("place")) stayed closed even so.").font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } else if session.isMeasuringHidden {
                    HStack { ProgressView().controlSize(.small); Text("Measuring…") }
                } else if model.system.helper.isReady {
                    Button("Measure Those Folders") {
                        guard let client = model.system.helper.link.client else { return }
                        Task { await session.measureHidden(with: client) }
                    }
                } else if model.system.helper.isOffered {
                    Text("The helper can measure those folders.").foregroundStyle(.secondary)
                    Button("Set Up Helper…") { model.system.helper.isSheetShown = true }
                }
            }
            if session.volume?.kind == .startup {
                Button("Look at Snapshots…") { model.destination = .tool(.drives) }.buttonStyle(.link)
            }
        }
        .frame(width: 340, alignment: .leading).padding(16)
    }
}

/// What the helper found in folders the scan couldn't open.
struct HiddenSpace {
    var size: Int64
    var largest: [Folder]
    var stillUnreadable: Int

    struct Folder: Identifiable {
        var path: String
        var allocated: Int64
        var id: String {
            path
        }
    }
}
