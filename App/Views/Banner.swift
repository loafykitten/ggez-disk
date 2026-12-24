import SwiftUI

/// A thin strip with one line of information and an optional action.
struct Banner<Actions: View>: View {
    var symbol: String
    var tint: Color = .secondary
    var text: String
    var onDismiss: (() -> Void)?
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text).lineLimit(2)
            Spacer(minLength: 8)
            actions.controlSize(.small)
            if let onDismiss {
                Button("Dismiss", systemImage: "xmark", action: onDismiss)
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(tint.opacity(0.1))
        .overlay(alignment: .bottom) { Divider() }
    }
}

extension Banner where Actions == EmptyView {
    init(symbol: String, tint: Color = .secondary, text: String, onDismiss: (() -> Void)? = nil) {
        self.init(symbol: symbol, tint: tint, text: text, onDismiss: onDismiss) { EmptyView() }
    }
}
