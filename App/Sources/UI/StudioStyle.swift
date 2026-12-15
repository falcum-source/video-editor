import SwiftUI

enum Studio {
    static let canvas = Color(red: 0.058, green: 0.065, blue: 0.086)
    static let panel = Color(red: 0.106, green: 0.118, blue: 0.149)
    static let card = Color(red: 0.137, green: 0.153, blue: 0.196)
    static let header = Color(red: 0.161, green: 0.184, blue: 0.231)
    static let line = Color.white.opacity(0.10)
    static let sky = Color(red: 0.49, green: 0.75, blue: 1)
    static let muted = Color(red: 0.66, green: 0.71, blue: 0.80)
    static let gold = Color(red: 1, green: 0.81, blue: 0.35)
    static let mint = Color(red: 0.37, green: 0.89, blue: 0.82)
    static let lilac = Color(red: 0.78, green: 0.68, blue: 1)
}

struct StudioButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    var emphasized = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5)
        configuration.label
            .font(.caption.weight(.medium))
            .foregroundStyle(emphasized ? Color.white : Color.primary)
            .padding(.horizontal, 8)
            .frame(minWidth: 44, minHeight: 44)
            .background(emphasized ? Color(red: 0.13, green: 0.23, blue: 0.34) : Studio.card, in: shape)
            .overlay {
                shape.strokeBorder(emphasized ? Studio.sky.opacity(0.48) : Studio.line)
            }
            .contentShape(shape)
            .opacity(enabled ? (configuration.isPressed ? 0.65 : 1) : 0.45)
    }
}

struct StudioHeading: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title.uppercased())
            .font(.caption2.weight(.semibold))
            .tracking(1.2)
            .foregroundStyle(Studio.muted)
            .accessibilityAddTraits(.isHeader)
    }
}
