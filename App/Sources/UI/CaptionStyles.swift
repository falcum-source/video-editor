import EditorCore
import SwiftUI

struct CaptionStyles: View {
    let selected: String?
    let choose: (CaptionPreset) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 10)], spacing: 10) {
            ForEach(EditorModel.captionPresets) { preset in
                let active = selected == preset.id
                Button {
                    choose(preset)
                } label: {
                    VStack(spacing: 0) {
                        CaptionSample(look: preset.style.title, animate: active)
                        HStack(spacing: 4) {
                            Text(preset.name).font(.caption.weight(.medium))
                            Spacer(minLength: 0)
                            if active { Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor) }
                        }
                        .padding(8)
                    }
                    .background(Color(uiColor: .secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .overlay {
                        if active { RoundedRectangle(cornerRadius: 9).stroke(Color.accentColor, lineWidth: 2) }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(preset.name)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }
}

extension RGBA {
    var captionColor: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha) }
}

struct CaptionSample: View {
    let look: TitleContent
    let animate: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let paused = !animate || reduceMotion || !look.isAnimated
        TimelineView(.animation(minimumInterval: 1.0 / 15, paused: paused)) { tick in
            let cycle = tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.4)
            sample(at: EditorCore.Time(seconds: paused ? 1.9 : cycle))
        }
        .frame(maxWidth: .infinity, minHeight: 76)
        .background(LinearGradient(colors: [.indigo.opacity(0.65), .black], startPoint: .topLeading, endPoint: .bottomTrailing))
        .clipped()
        .accessibilityHidden(true)
    }

    private func sample(at time: EditorCore.Time) -> some View {
        let title = TitleContent(text: "Let's go!").withLook(of: look)
        let state = title.layout(at: time, clipDuration: EditorCore.Time(seconds: 2.4))
        let words = title.displayText.split(separator: " ")
        let size = CGFloat(min(36, max(13, look.size * 255)))
        let radius: CGFloat = look.backgroundStyle == .pill ? 40 : 4
        return HStack(spacing: 5) {
            ForEach(state.words.indices, id: \.self) { i in
                word(String(words[i]), state.words[i], size)
            }
        }
        .font(.custom(look.fontName, size: size))
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(look.backgroundStyle == .none ? Color.clear : look.background.captionColor,
                    in: RoundedRectangle(cornerRadius: radius))
        .shadow(color: look.shadow?.captionColor ?? .clear, radius: size * look.shadowRadius,
                x: size * look.shadowOffsetX, y: size * look.shadowOffsetY)
        .opacity(state.opacity)
        .scaleEffect(state.scale)
        .offset(x: size * state.offsetX, y: size * state.offsetY)
    }

    private func word(_ text: String, _ state: TitleWordState, _ size: CGFloat) -> some View {
        let tint = state.emphasis ? look.emphasisColor : nil
        let color = tint ?? (state.highlighted ? look.highlight : nil) ?? look.color
        let outline = look.outline?.captionColor ?? .clear
        let width = size * look.outlineWidth * 0.5
        return Text(text).hidden().overlay(alignment: .leading) {
            Text(String(text.prefix(state.visibleCharacters ?? text.count)))
                .foregroundStyle(color.captionColor)
                .shadow(color: outline, radius: 0, x: width)
                .shadow(color: outline, radius: 0, x: -width)
                .shadow(color: outline, radius: 0, y: width)
                .shadow(color: outline, radius: 0, y: -width)
        }
        .padding(1)
        .background(state.isCurrent ? look.highlightBackground?.captionColor ?? .clear : .clear,
                    in: RoundedRectangle(cornerRadius: 3))
        .opacity(state.opacity)
        .scaleEffect(state.scale)
        .rotationEffect(.degrees(state.rotation))
        .offset(x: size * state.offsetX, y: size * state.offsetY)
    }
}
