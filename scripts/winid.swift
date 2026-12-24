// Prints the number of a process's main window, for screencapture.
import CoreGraphics

let pid = CommandLine.arguments.dropFirst().first.flatMap { Int($0) }
let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
for window in windows
    where window[kCGWindowOwnerPID as String] as? Int == pid && window[kCGWindowLayer as String] as? Int == 0
{
    let bounds = window[kCGWindowBounds as String] as? [String: Double]
    if (bounds?["Height"] ?? 0) > 300, let number = window[kCGWindowNumber as String] as? Int {
        print(number)
        break
    }
}
