import DiskKit
import SwiftUI
import UniformTypeIdentifiers

/// An item being dragged to the Basket. Only this app understands it, so dropping it in Finder by
/// accident does nothing.
nonisolated struct DraggedItem: Codable, Transferable {
    var path: String
    var isVolume: Bool
    var node: NodeID
    /// The item ID only means something in this scan, in this running app.
    var scan: UUID

    init(node: NodeID, target: ScanTarget, scan: UUID) {
        self.node = node
        self.scan = scan
        path = target.path
        isVolume = if case .volume = target { true } else { false }
    }

    var target: ScanTarget {
        isVolume ? .volume(path) : .folder(path)
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .ggezItem)
    }

    var provider: NSItemProvider {
        let provider = NSItemProvider()
        provider.register(self)
        return provider
    }
}

nonisolated extension UTType {
    static let ggezItem = UTType(exportedAs: "com.artoriastech.ggez-system.item")
}
