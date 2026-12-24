import Foundation

nonisolated extension Int64 {
    /// Decimal units, like Finder.
    var formattedSize: String {
        formatted(.byteCount(style: .file, spellsOutZero: false))
    }
}

nonisolated extension Int {
    func counted(_ singular: String, _ plural: String? = nil) -> String {
        "\(formatted()) \(self == 1 ? singular : plural ?? singular + "s")"
    }
}

nonisolated func formattedShare(_ part: Int64, of whole: Int64) -> String {
    guard whole > 0 else { return "0%" }
    let share = Double(part) / Double(whole)
    if part > 0, share < 0.001 { return "<0.1%" }
    return share.formatted(.percent.precision(.fractionLength(share < 0.1 ? 1 : 0)))
}
