import SwiftUI

enum InspectorTool: String {
    case motion = "Motion", masks = "Masks", audio = "Audio", fades = "Fades"
    case timing = "Timing", clip = "Clip", colour = "Colour"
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

    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .caption) private var column: CGFloat = 64

    var body: some View {
        let tools: [InspectorTool] = (video ? [.motion, .masks] : [])
            + (hasSound ? [.audio] : []) + [.fades, .timing, .clip]
        let size: GridItem.Size = typeSize.isAccessibilitySize ? .flexible(minimum: 44)
            : .adaptive(minimum: max(64, column))
        LazyVGrid(columns: [GridItem(size, spacing: 1)], spacing: 1) {
            ForEach(tools, id: \.self) { tool in
                let active = selection == tool
                Button {
                    selection = active ? nil : tool
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: active ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(active ? Studio.sky : Studio.muted)
                            .frame(width: 10)
                        Text(tool.rawValue)
                            .fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.leading)
                    }
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 4)
                    .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .background(active ? Studio.header : Color(red: 0.114, green: 0.133, blue: 0.180))
                    .overlay {
                        Rectangle().strokeBorder(active ? Studio.sky : WorkspaceStrip.edge)
                            .allowsHitTesting(false)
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

/// Let a long parameter and its live value wrap as a pair without
/// compressing the reset target or splitting a number into two lines.
struct InspectorParameterHeading<Reset: View>: View {
    let title: String
    let reading: String?
    @ViewBuilder let reset: () -> Reset

    var body: some View {
        HStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    Text(title)
                    Spacer(minLength: 0)
                    value
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    value
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 6)
            reset()
        }
        .font(.caption.monospacedDigit())
    }

    @ViewBuilder private var value: some View {
        if let reading {
            Text(reading).lineLimit(1).minimumScaleFactor(0.7).foregroundStyle(Studio.sky)
        }
    }
}
