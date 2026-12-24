import DiskKit
import SwiftUI

/// Zooming between a folder's chart and the chart of a folder inside it.
///
/// Both are drawn in the outer chart's coordinates and seen through a window that closes in on
/// the inner folder's slice, so the same data stays in the same place while it grows.
struct SunburstZoom: Equatable {
    var outer: SunburstLayout
    var inner: SunburstLayout
    var anchor: SunburstLayout.Segment
    var isZoomingIn: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.outer.id == rhs.outer.id && lhs.inner.id == rhs.inner.id
            && lhs.anchor == rhs.anchor && lhs.isZoomingIn == rhs.isZoomingIn
    }
}

private struct SunburstCanvas: View, Animatable, Equatable {
    var layout: SunburstLayout
    var zoom: SunburstZoom?
    nonisolated var progress: Double
    var palette: Palette

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.layout.id == rhs.layout.id && lhs.zoom == rhs.zoom
            && lhs.progress == rhs.progress && lhs.palette.isDark == rhs.palette.isDark
    }

    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    private var scale: Double {
        guard let zoom else { return SunburstGeometry.scale(depth: layout.depth) }
        let old = zoom.isZoomingIn ? zoom.outer : zoom.inner, new = zoom.isZoomingIn ? zoom.inner : zoom.outer
        let from = SunburstGeometry.scale(depth: old.depth), to = SunburstGeometry.scale(depth: new.depth)
        return from + (to - from) * progress
    }

    var body: some View {
        Canvas(rendersAsynchronously: false) { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2 * scale
            guard let zoom else {
                for segment in layout.segments {
                    draw(
                        segment,
                        in: &context,
                        center: center,
                        radius: radius,
                        start: segment.start,
                        end: segment.end,
                        ring: Double(segment.ring)
                    )
                }
                return
            }
            let amount = zoom.isZoomingIn ? progress : 1 - progress
            let anchor = zoom.anchor
            let low = anchor.start * amount
            let high = 1 + (anchor.end - 1) * amount
            let depth = Double(anchor.ring) * amount
            func place(_ value: Double) -> Double {
                min(1, max(0, (value - low) / (high - low)))
            }
            for segment in zoom.outer.segments {
                draw(
                    segment,
                    in: &context,
                    center: center,
                    radius: radius,
                    start: place(segment.start),
                    end: place(segment.end),
                    ring: Double(segment.ring) - depth
                )
            }
            context.opacity = amount
            let span = anchor.end - anchor.start
            for segment in zoom.inner.segments {
                draw(
                    segment,
                    in: &context,
                    center: center,
                    radius: radius,
                    start: place(anchor.start + segment.start * span),
                    end: place(anchor.start + segment.end * span),
                    ring: Double(segment.ring + anchor.ring) - depth
                )
            }
        }
    }

    private func draw(
        _ segment: SunburstLayout.Segment, in context: inout GraphicsContext, center: CGPoint, radius: Double,
        start: Double, end: Double, ring: Double
    ) {
        guard end - start > 0.0001, ring > 0, ring < Double(SunburstLayout.maximumRings) + 1 else { return }
        let color = switch segment.style {
        case .merged: palette.merged
        case .locked: palette.locked
        default: palette.fill(branch: segment.branch, ring: segment.ring, order: segment.order)
        }
        let inner = radius * SunburstGeometry.radius(ring - 1)
        let outer = radius * min(1, SunburstGeometry.radius(ring))
        context.fill(.slice(center: center, inner: inner, outer: outer, start: start, end: end), with: .color(color))
    }
}

extension Path {
    /// A ring slice with hairline gaps around it. Angles are fractions of a turn from the top.
    static func slice(center: CGPoint, inner: Double, outer: Double, start: Double, end: Double) -> Path {
        let gap = 0.75
        let inner = inner + gap, outer = outer - gap / 2
        guard outer > inner else { return Path() }
        func angle(_ fraction: Double) -> Angle {
            .radians(fraction * 2 * .pi - .pi / 2)
        }
        let isFull = end - start > 0.9999
        /// The gap is a constant width, so in angle terms it is larger closer to the centre.
        func pad(_ radius: Double) -> Double {
            isFull ? 0 : min((end - start) * 0.25, gap / 2 / (2 * .pi * radius))
        }
        var path = Path()
        path.addArc(
            center: center,
            radius: outer,
            startAngle: angle(start + pad(outer)),
            endAngle: angle(end - pad(outer)),
            clockwise: false
        )
        if isFull { path.closeSubpath() }
        let innerStart = angle(end - pad(inner)), innerEnd = angle(start + pad(inner))
        if isFull {
            path.move(to: CGPoint(x: center.x, y: center.y - inner))
        }
        path.addArc(center: center, radius: inner, startAngle: innerStart, endAngle: innerEnd, clockwise: true)
        path.closeSubpath()
        return path
    }
}

/// The interactive chart for one folder.
struct SunburstView: View {
    let snapshot: TreeSnapshot
    let layout: SunburstLayout
    /// Changes when the layout should be replaced without a zoom, such as after a rescan.
    let revision: Int
    @Binding var hovered: NodeID?
    var isInteractive = true
    var canGoUp = false
    var drag: (NodeID) -> DraggedItem? = { _ in nil }
    var onOpen: (NodeID) -> Void = { _ in }
    var onSelect: (NodeID) -> Void = { _ in }
    var onUp: () -> Void = {}

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var hoveredSegment: SunburstLayout.Segment?
    @State private var isOverCenter = false
    @State private var zoom: SunburstZoom?
    @State private var progress = 1.0
    @State private var zoomID = 0

    private var tree: FileTree {
        snapshot.tree
    }

    private var scale: Double {
        SunburstGeometry.scale(depth: layout.depth)
    }

    var body: some View {
        let palette = Palette(colorScheme)
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                SunburstCanvas(layout: layout, zoom: zoom, progress: progress, palette: palette)
                    .equatable()
                if zoom == nil { highlight }
                centerLabel(radius: side / 2 * SunburstGeometry.center * scale)
                    .animation(.smooth(duration: 0.42), value: scale)
            }
            .frame(width: side, height: side)
            .contentShape(Circle())
            .onContinuousHover { phase in
                guard isInteractive, zoom == nil else { return }
                switch phase {
                case let .active(point): updateHover(at: point, side: side)
                case .ended: clearHover()
                }
            }
            .onTapGesture(coordinateSpace: .local) { point in
                // While zooming, what's under the pointer isn't what the final layout says.
                guard isInteractive, zoom == nil else { return }
                tap(at: point, side: side)
            }
            .onDrag {
                guard let segment = hoveredSegment, segment.style == .folder || segment.style == .file
                else { return NSItemProvider() }
                return drag(segment.node)?.provider ?? NSItemProvider()
            }
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .aspectRatio(1, contentMode: .fit)
        .onChange(of: layout.root) { [old = layout] _, _ in startZoom(from: old) }
        .onChange(of: revision) { clearHover() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Chart of \(tree.name(layout.root)), \(layout.totalSize.formattedSize)")
        .accessibilityChildren {
            ForEach(layout.topRingSegments, id: \.node) { segment in
                Button(accessibilityText(segment)) { activate(segment) }
            }
        }
    }

    private func accessibilityText(_ segment: SunburstLayout.Segment) -> String {
        "\(tree.name(segment.node)), \(segment.size.formattedSize), "
            + formattedShare(segment.size, of: layout.totalSize)
    }

    // MARK: Drawing

    @ViewBuilder private var highlight: some View {
        if let segment = highlightedSegment {
            Canvas { context, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius = min(size.width, size.height) / 2 * scale
                let path = Path.slice(
                    center: center, inner: radius * SunburstGeometry.radius(Double(segment.ring - 1)),
                    outer: radius * SunburstGeometry.radius(Double(segment.ring)), start: segment.start,
                    end: segment.end
                )
                context.fill(path, with: .color(.white.opacity(0.28)))
                context.stroke(path, with: .color(.primary.opacity(0.75)), lineWidth: 1.5)
            }
            .allowsHitTesting(false)
        }
    }

    private var highlightedSegment: SunburstLayout.Segment? {
        if let hoveredSegment { return hoveredSegment }
        return hovered.flatMap { layout.segment(for: $0) }
    }

    private func centerLabel(radius: Double) -> some View {
        let segment = highlightedSegment
        return VStack(spacing: 2) {
            if isOverCenter, canGoUp {
                Image(systemName: "chevron.up").font(.title3.weight(.semibold)).foregroundStyle(.secondary)
            }
            Text((segment?.size ?? layout.totalSize).formattedSize)
                .font(.system(size: max(13, radius * 0.25), weight: .semibold, design: .rounded))
                .monospacedDigit()
                .minimumScaleFactor(0.6)
                .lineLimit(1)
            Text(title(segment))
                .font(.system(size: max(10, radius * 0.135)))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .truncationMode(.middle)
            if let segment {
                Text(formattedShare(segment.size, of: layout.totalSize))
                    .font(.system(size: max(10, radius * 0.125), weight: .medium))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
        }
        .frame(width: radius * 1.55, height: radius * 1.55)
        .background {
            Circle().fill(.primary.opacity(isOverCenter && canGoUp ? 0.07 : 0)).frame(
                width: radius * 1.9,
                height: radius * 1.9
            )
        }
        .allowsHitTesting(false)
    }

    private func title(_ segment: SunburstLayout.Segment?) -> String {
        guard let segment else { return tree.name(layout.root) }
        guard segment.style == .merged else { return tree.name(segment.node) }
        return segment.mergedCount > 0 ? segment.mergedCount.counted("smaller item") : "Smaller items"
    }

    // MARK: Pointer

    private func segment(at point: CGPoint, side: Double) -> (hit: SunburstGeometry.Hit, SunburstLayout.Segment?) {
        let hit = SunburstGeometry.hit(
            x: point.x - side / 2, y: point.y - side / 2, chartRadius: side / 2 * scale,
            rings: SunburstLayout.maximumRings
        )
        if case let .ring(ring, fraction) = hit { return (hit, layout.segment(ring: ring, fraction: fraction)) }
        return (hit, nil)
    }

    private func updateHover(at point: CGPoint, side: Double) {
        let (hit, segment) = segment(at: point, side: side)
        isOverCenter = hit == .center
        guard segment != hoveredSegment else { return }
        hoveredSegment = segment
        hovered = segment?.style == .merged ? nil : segment?.node
    }

    private func clearHover() {
        hoveredSegment = nil
        isOverCenter = false
        hovered = nil
    }

    private func tap(at point: CGPoint, side: Double) {
        let (hit, segment) = segment(at: point, side: side)
        if hit == .center { onUp() } else if let segment { activate(segment) }
    }

    private func activate(_ segment: SunburstLayout.Segment) {
        switch segment.style {
        case .folder: onOpen(segment.node)
        case .merged where segment.node != layout.root: onOpen(segment.node)
        case .file, .locked: onSelect(segment.node)
        case .merged: break
        }
    }

    // MARK: Zooming

    private func startZoom(from old: SunburstLayout) {
        clearHover()
        zoomID += 1
        let id = zoomID
        let isIn = tree.isInside(layout.root, old.root)
        let (outer, inner) = isIn ? (old, layout) : (layout, old)
        guard !(systemReduceMotion || LaunchOptions.current.reduceMotion),
              let anchor = outer.segment(for: inner.root)
        else {
            zoom = nil
            progress = 1
            return
        }
        zoom = SunburstZoom(outer: outer, inner: inner, anchor: anchor, isZoomingIn: isIn)
        progress = 0
        withAnimation(.smooth(duration: 0.42)) {
            progress = 1
        } completion: {
            if zoomID == id { zoom = nil }
        }
    }
}
