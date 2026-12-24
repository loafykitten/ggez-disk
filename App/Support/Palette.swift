import SwiftUI

/// Chart colours. Each of the biggest slices gets its own hue; rings fade outwards.
struct Palette {
    struct RGB {
        var red: Double, green: Double, blue: Double

        func mixed(with other: RGB, _ amount: Double) -> RGB {
            RGB(
                red: red + (other.red - red) * amount,
                green: green + (other.green - green) * amount,
                blue: blue + (other.blue - blue) * amount,
            )
        }

        var color: Color {
            Color(.sRGB, red: red, green: green, blue: blue)
        }
    }

    let isDark: Bool

    init(_ scheme: ColorScheme) {
        isDark = scheme == .dark
    }

    /// Neighbours differ in lightness as well as hue, so they stay apart for colour-blind people.
    private static let light: [RGB] = [
        RGB(red: 0.29, green: 0.43, blue: 0.95), RGB(red: 0.95, green: 0.55, blue: 0.25),
        RGB(red: 0.13, green: 0.62, blue: 0.56), RGB(red: 0.91, green: 0.36, blue: 0.55),
        RGB(red: 0.25, green: 0.67, blue: 0.88), RGB(red: 0.55, green: 0.36, blue: 0.86),
        RGB(red: 0.90, green: 0.71, blue: 0.22), RGB(red: 0.39, green: 0.65, blue: 0.27),
    ]
    private static let dark: [RGB] = [
        RGB(red: 0.40, green: 0.54, blue: 1.00), RGB(red: 1.00, green: 0.62, blue: 0.35),
        RGB(red: 0.22, green: 0.74, blue: 0.66), RGB(red: 0.98, green: 0.45, blue: 0.62),
        RGB(red: 0.38, green: 0.77, blue: 0.96), RGB(red: 0.67, green: 0.50, blue: 0.97),
        RGB(red: 0.96, green: 0.79, blue: 0.34), RGB(red: 0.52, green: 0.78, blue: 0.40),
    ]
    private static let ringFade = [0.0, 0.0, 0.16, 0.30, 0.42, 0.52]

    func base(branch: Int) -> RGB {
        let colors = isDark ? Self.dark : Self.light
        return colors[branch % colors.count]
    }

    func dot(branch: Int) -> Color {
        base(branch: branch).color
    }

    func fill(branch: Int, ring: Int, order: Int) -> Color {
        let background = isDark ? RGB(red: 0.13, green: 0.13, blue: 0.16) : RGB(red: 1, green: 1, blue: 1)
        let fade = Self.ringFade[min(ring, Self.ringFade.count - 1)]
        // Slight steps between siblings, which would otherwise be one flat block of colour.
        let step = ring > 1 ? Double(order % 3) * 0.05 : 0
        return base(branch: branch).mixed(with: background, min(0.75, fade + step)).color
    }

    var merged: Color {
        Color(white: isDark ? 0.34 : 0.80)
    }

    var locked: Color {
        Color(white: isDark ? 0.46 : 0.66)
    }
}
