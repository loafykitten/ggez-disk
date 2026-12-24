import DiskKit
import SwiftUI

/// The thin bar under each drive in the sidebar.
struct CapacityBar: View {
    let volume: Volume
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        GeometryReader { proxy in
            let scale = proxy.size.width / Double(max(1, volume.capacity))
            HStack(spacing: 0) {
                Rectangle().fill(fill)
                    .frame(width: Double(volume.used) * scale)
                Rectangle().fill(.secondary.opacity(0.55)).frame(width: Double(volume.usedByOthers) * scale)
                Spacer(minLength: 0)
            }
        }
        .frame(height: 5)
        .background(.quaternary)
        .clipShape(.capsule)
        .accessibilityHidden(true)
    }

    private var fill: AnyShapeStyle {
        // On a selected row the accent colour would vanish into the background.
        if prominence == .increased { return AnyShapeStyle(.white) }
        return isNearlyFull ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint)
    }

    private var isNearlyFull: Bool {
        !volume.isReadOnly && Double(volume.available) < Double(volume.capacity) * 0.1
    }
}

/// A large ring showing how full a drive is, before it has been scanned.
struct CapacityRing: View {
    let volume: Volume
    @Environment(\.colorScheme) private var colorScheme

    private struct Part: Identifiable {
        var id: String
        var size: Int64
        var color: Color
    }

    private var parts: [Part] {
        let palette = Palette(colorScheme)
        var parts = [Part(id: "Your files and apps", size: volume.used, color: palette.dot(branch: 0))]
        if volume.kind != .startup { parts[0].id = "Used" }
        if volume.usedByOthers > 0 {
            let name = volume.kind == .startup ? "macOS" : "Other volumes on this drive"
            parts.append(Part(id: name, size: volume.usedByOthers, color: palette.locked))
        }
        parts.append(Part(id: "Free", size: volume.available, color: .primary.opacity(0.09)))
        return parts
    }

    var body: some View {
        VStack(spacing: 28) {
            ZStack {
                Canvas { context, size in
                    let center = CGPoint(x: size.width / 2, y: size.height / 2)
                    let radius = min(size.width, size.height) / 2
                    var start = 0.0
                    for part in parts {
                        let end = min(1, start + Double(part.size) / Double(max(1, volume.capacity)))
                        context.fill(
                            .slice(center: center, inner: radius * 0.78, outer: radius, start: start, end: end),
                            with: .color(part.color)
                        )
                        start = end
                    }
                }
                VStack(spacing: 4) {
                    Text(volume.available.formattedSize)
                        .font(.system(size: 40, weight: .semibold, design: .rounded)).monospacedDigit()
                    Text("free of \(volume.capacity.formattedSize)").foregroundStyle(.secondary)
                }
            }
            .frame(width: 270, height: 270)
            HStack(spacing: 20) {
                ForEach(parts) { part in
                    HStack(spacing: 7) {
                        Circle().fill(part.color).stroke(.secondary.opacity(0.4), lineWidth: 0.5).frame(
                            width: 9,
                            height: 9
                        )
                        Text(part.id).foregroundStyle(.secondary)
                        Text(part.size.formattedSize).monospacedDigit()
                    }
                }
            }
            .font(.callout)
        }
        .accessibilityElement(children: .combine)
    }
}
