import CleanCore
import SwiftUI

/// Tile colours in code, with a variant for each appearance (09 §7.2). Colour never stands alone: the hover bar and
/// the list say the safety in words.
enum Palette {
    /// Hue and saturation of the ten folder colours.
    private static let hues: [(Double, Double)] = [
        (0.58, 0.55), (0.72, 0.45), (0.52, 0.50), (0.83, 0.40), (0.62, 0.35),
        (0.47, 0.45), (0.92, 0.35), (0.67, 0.55), (0.55, 0.30), (0.78, 0.30),
    ]

    static func folder(hue index: Int, depth: Int, dark: Bool) -> Color {
        let (h, s) = hues[index % hues.count]
        let b = dark ? (depth == 0 ? 0.30 : 0.44) : (depth == 0 ? 0.78 : 0.90)
        return Color(hue: h, saturation: dark ? s : s * 0.6, brightness: b)
    }

    static func safety(_ safety: Safety, depth: Int, dark: Bool) -> Color {
        let hue: Double
        switch safety {
        case .safe: hue = 0.36
        case .review: hue = 0.09
        case .careful: hue = 0.0
        }
        let b = dark ? (depth == 0 ? 0.45 : 0.60) : (depth == 0 ? 0.80 : 0.92)
        return Color(hue: hue, saturation: dark ? 0.65 : 0.5, brightness: b)
    }

    static func files(depth: Int, dark: Bool) -> Color {
        Color(white: dark ? (depth == 0 ? 0.30 : 0.36) : (depth == 0 ? 0.72 : 0.80))
    }

    static func rest(depth: Int, dark: Bool) -> Color {
        Color(white: dark ? (depth == 0 ? 0.22 : 0.28) : (depth == 0 ? 0.62 : 0.70))
    }

    static func background(dark: Bool) -> Color { Color(white: dark ? 0.08 : 0.94) }

    static func text(dark: Bool) -> Color { dark ? .white : .black }
}

extension Safety {
    /// The words that go with the colour.
    var phrase: String {
        switch self {
        case .safe: String(localized: "safe to clean", bundle: .module)
        case .review: String(localized: "review first", bundle: .module)
        case .careful: String(localized: "careful: your data", bundle: .module)
        }
    }

    var tint: Color {
        switch self {
        case .safe: .green
        case .review: .orange
        case .careful: .red
        }
    }
}
