import SwiftUI

enum InspectorTool: String {
    case motion = "Motion", masks = "Masks", audio = "Audio", fades = "Fades"
    case timing = "Timing", clip = "Clip", colour = "Colour"

    var icon: String {
        switch self {
        case .motion: return "move.3d"
        case .masks: return "circle.lefthalf.filled"
        case .audio: return "waveform"
        case .fades: return "triangle"
        case .timing: return "speedometer"
        case .clip: return "film"
        case .colour: return "slider.horizontal.3"
        }
    }
}

// The browser and inspector may be separate views, but a preset should open the right settings.
private struct InspectorToolKey: EnvironmentKey {
    static let defaultValue: Binding<InspectorTool?>? = nil
}

extension EnvironmentValues {
    var inspectorTool: Binding<InspectorTool?>? {
        get { self[InspectorToolKey.self] }
        set { self[InspectorToolKey.self] = newValue }
    }
}

struct InspectorTools: View {
    let video: Bool
    let hasSound: Bool
    @Binding var selection: InspectorTool?

    // Two tools fit in a 208 pt dock at the default type size. Grow the columns
    // with the text so large accessibility fonts can use the full width.
    @ScaledMetric(relativeTo: .caption) private var column: CGFloat = 90

    var body: some View {
        let tools: [InspectorTool] = (video ? [.motion, .masks] : [])
            + (hasSound ? [.audio] : []) + [.fades, .timing, .clip]
        LazyVGrid(columns: [GridItem(.adaptive(minimum: min(max(column, 90), 156)), spacing: 5)], spacing: 5) {
            ForEach(tools, id: \.self) { tool in
                let active = selection == tool
                Button {
                    selection = active ? nil : tool
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tool.icon)
                            .font(.system(size: 14))
                            .foregroundStyle(Color(red: 0.49, green: 0.75, blue: 1))
                            .frame(width: 16)
                        Text(tool.rawValue)
                        Spacer(minLength: 0)
                    }
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 6)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(active ? Color(red: 0.13, green: 0.23, blue: 0.34)
                                       : Color(red: 0.137, green: 0.153, blue: 0.196),
                                in: .rect(cornerRadius: 5))
                    .overlay {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(active ? Color.accentColor : Color.white.opacity(0.10))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tool.rawValue + " settings")
                .accessibilityValue(active ? "Expanded" : "Collapsed")
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }
}
