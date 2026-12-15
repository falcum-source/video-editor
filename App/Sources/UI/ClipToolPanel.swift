import SwiftUI

struct ClipToolPanel<Content: View>: View {
    let title: String
    let action: String
    let enabled: Bool
    let height: CGFloat
    var anchored = false
    let apply: () -> Void
    @ViewBuilder let content: () -> Content

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    private let slate = Color(red: 0.106, green: 0.118, blue: 0.149)
    private let sky = Color(red: 0.49, green: 0.75, blue: 1)

    var body: some View {
        let target = typeSize.isAccessibilitySize ? max(520, height) : height
        let card = panel
            .frame(idealWidth: 480, maxWidth: 480, idealHeight: target, maxHeight: target)
            .background(slate, in: .rect(cornerRadius: 14))
            .clipShape(.rect(cornerRadius: 14))
        if anchored {
            panel
                .frame(idealWidth: 384, idealHeight: target)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents([.height(target), .large])
                .presentationBackground(slate)
        } else if UIDevice.current.userInterfaceIdiom == .pad {
            if #available(iOS 18.0, *) {
                card.presentationSizing(.fitted).presentationBackground(slate)
            } else {
                // Older iPads always give a sheet the full form size. Centre just the card.
                card.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .presentationBackground(.clear)
            }
        } else {
            panel
                .presentationDetents([.height(target), .large])
                .presentationBackground(slate)
        }
    }

    private var panel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Cancel")
                Text(title).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button(action: apply) {
                    Text(action).padding(.horizontal, 12).frame(minWidth: 44, minHeight: 44)
                        .foregroundStyle(sky)
                        .background(sky.opacity(0.14), in: .rect(cornerRadius: 6))
                }
                .disabled(!enabled)
                .opacity(enabled ? 1 : 0.45)
            }
            .font(.subheadline.weight(.semibold))
            .padding(.trailing, 10)
            .padding(.vertical, 6)
            .background(.white.opacity(0.035))
            Divider()
            GeometryReader { area in
                ScrollView {
                    // Short windows and large text need the full height for browsing styles.
                    LazyVStack(alignment: .leading, spacing: 6,
                               pinnedViews: area.size.height >= 330 && !typeSize.isAccessibilitySize ? [.sectionHeaders] : []) {
                        content()
                    }
                    .padding(12)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .font(.footnote)
        .buttonStyle(.plain)
        .preferredColorScheme(.dark)
        .tint(sky)
    }
}

struct ClipToolChoice: ButtonStyle {
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        let sky = Color(red: 0.49, green: 0.75, blue: 1)
        let shape = RoundedRectangle(cornerRadius: 5)
        configuration.label
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(selected ? sky.opacity(0.16) : Color.white.opacity(0.045), in: shape)
            .overlay { shape.strokeBorder(selected ? sky.opacity(0.55) : Color.white.opacity(0.065)) }
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}
