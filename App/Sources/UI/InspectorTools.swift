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
    enum Section { case all, shared, individual }
    var section: Section = .all

    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .caption) private var column: CGFloat = 64

    private var availableTools: [InspectorTool] {
        let common: [InspectorTool] = [.motion, .fades]
        if section == .shared { return common }
        let all: [InspectorTool] = (video ? [.motion, .masks] : [])
            + (hasSound ? [.audio] : []) + [.fades, .timing, .clip]
        return section == .individual ? all.filter { !common.contains($0) } : all
    }

    var body: some View {
        let tools: [InspectorTool] = availableTools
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

/// Move the existing controls instead of building two candidate sliders.
private struct ParameterLayout: Layout {
    let largeText: Bool

    private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        InspectorSizing.parameterFrames(width: width, largeText: largeText) { index, column in
            subviews[index].sizeThatFits(ProposedViewSize(width: column, height: nil)).height
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let requested = proposal.width ?? 280
        let width = requested.isFinite ? max(44, requested) : 280
        let rows = frames(width: width, subviews: subviews)
        return CGSize(width: width, height: rows.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = frames(width: bounds.width, subviews: subviews)
        let inline = InspectorSizing.inlineParameters(width: bounds.width, largeText: largeText)
        for (index, frame) in rows.enumerated() {
            // Keep the diamond in place as the Curve menu appears to its right.
            let pinKeys = inline && index == 2
            let point = CGPoint(x: bounds.minX + (pinKeys ? frame.minX : frame.midX), y: bounds.minY + frame.midY)
            subviews[index].place(at: point, anchor: pinKeys ? .leading : .center, proposal: ProposedViewSize(frame.size))
        }
    }
}

struct InspectorParameterRow<Reset: View, Input: View, Keys: View>: View {
    let title: String
    let reading: String?
    var detail: String? = nil
    @ViewBuilder let reset: () -> Reset
    @ViewBuilder let input: () -> Input
    @ViewBuilder let keys: () -> Keys
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ParameterLayout(largeText: typeSize.isAccessibilitySize) {
            VStack(alignment: .leading, spacing: 2) {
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
                if let detail {
                    Text(detail).font(.caption2).foregroundStyle(Studio.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .font(.caption.monospacedDigit())
            VStack(spacing: 0) { input() }
            VStack(spacing: 0) { keys() }
            reset().buttonStyle(.plain).foregroundStyle(Studio.sky)
        }
    }

    @ViewBuilder private var value: some View {
        if let reading {
            Text(reading).lineLimit(1).minimumScaleFactor(0.7).foregroundStyle(Studio.sky)
        }
    }
}
