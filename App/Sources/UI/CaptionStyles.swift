import EditorCore
import SwiftUI

enum CaptionRestyle {
    /// Game dialogue uses a white face and a coloured outline. Never promote
    /// a plain white fill from another preset into the new speaker palette.
    static func applying(_ style: CaptionStyle, to titles: [TitleContent]) -> CaptionStyle {
        let dialogue = GameDialogue.matches(style.title)
        var result = style
        var seen = Set<Int>()
        for title in titles {
            let previousDialogue = GameDialogue.matches(title)
            guard !dialogue || previousDialogue else { continue }
            let speakers = Set(title.words.compactMap(\.speaker))
            guard speakers.count == 1, let speaker = speakers.first, (0..<64).contains(speaker),
                  seen.insert(speaker).inserted else { continue }
            let color = previousDialogue ? title.outline : title.color
            if let index = result.speakerStyles.firstIndex(where: { $0.speaker == speaker }) {
                result.speakerStyles[index].color = color
            } else {
                result.speakerStyles.append(CaptionSpeakerStyle(speaker: speaker, color: color))
            }
        }
        return dialogue ? result : result.withSpeakerColors(count: 64)
    }
}

struct CaptionStyles: View {
    let selected: String?
    let choose: (CaptionPreset) -> Void

    // Keep Clean first and the dialogue preset visible without a horizontal swipe.
    static func ordered(_ presets: [CaptionPreset]) -> [CaptionPreset] {
        var choices = presets
        guard let index = choices.firstIndex(where: { $0.id == GameDialogue.preset.id }), index > 1 else {
            return choices
        }
        let dialogue = choices.remove(at: index)
        choices.insert(dialogue, at: 1)
        return choices
    }

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 10)], spacing: 10) {
            ForEach(Self.ordered(EditorModel.captionPresets)) { preset in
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

private struct SampleWordBounds: PreferenceKey {
    static let defaultValue: [Int: Anchor<CGRect>] = [:]

    static func reduce(value: inout [Int: Anchor<CGRect>], nextValue: () -> [Int: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

struct CaptionSample: View {
    let look: TitleContent
    let animate: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase

    private var sampleTitle: TitleContent {
        var title = TitleContent(text: "Let's go!").withLook(of: look)
        if GameDialogue.matches(title) {
            title.words = [
                TitleWord(text: "Let's", start: .zero, duration: .init(seconds: 0.45)),
                TitleWord(text: "go!", start: .init(seconds: 0.45), duration: .init(seconds: 0.7))
            ]
        }
        return title
    }

    var body: some View {
        let paused = !animate || reduceMotion || !look.isAnimated || phase != .active
        let title = sampleTitle
        let dialogue = GameDialogue.matches(title)
        let duration = EditorCore.Time(seconds: 2.4)
        let words = title.displayText.split(separator: " ").map(String.init)
        TimelineView(.animation(paused: paused)) { tick in
            let cycle = tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.4)
            let time = EditorCore.Time(seconds: paused ? 1.9 : cycle)
            let frame = dialogue ? GameDialogue.frame(title, at: time, clipDuration: duration)
                                 : title.layout(at: time, clipDuration: duration)
            sample(words, state: frame.forDrawing(title))
        }
        .frame(maxWidth: .infinity, minHeight: 76)
        .background(LinearGradient(colors: [.indigo.opacity(0.65), .black], startPoint: .topLeading, endPoint: .bottomTrailing))
        .clipped()
        .accessibilityHidden(true)
    }

    private func sample(_ words: [String], state: TitleFrameState) -> some View {
        let dialogue = GameDialogue.matches(look)
        let size = CGFloat(min(36, max(13, look.size * (dialogue ? 335 : 255))))
        let radius: CGFloat = look.backgroundStyle == .pill ? 40 : 4
        return HStack(spacing: 5) {
            ForEach(state.words.indices, id: \.self) { i in
                let label = word(words[i], state.words[i], size)
                if look.highlightBackground != nil {
                    label.anchorPreference(key: SampleWordBounds.self, value: .bounds) { [i: $0] }
                } else {
                    label
                }
            }
        }
        .backgroundPreferenceValue(SampleWordBounds.self) { bounds in
            if let box = state.box, let color = look.highlightBackground, let target = bounds[box.to] {
                GeometryReader { proxy in
                    let from = box.from.flatMap { bounds[$0] }.map { proxy[$0] }
                    highlight(box, from: from, to: proxy[target], words: state.words, color: color, size: size)
                }
            }
        }
        .font(dialogue ? .custom(look.fontName, fixedSize: size) : .custom(look.fontName, size: size))
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(look.backgroundStyle == .none ? Color.clear : look.background.captionColor,
                    in: RoundedRectangle(cornerRadius: radius))
        .shadow(color: look.shadow?.captionColor ?? .clear, radius: size * look.shadowRadius,
                x: size * look.shadowOffsetX, y: size * look.shadowOffsetY)
        .shadow(color: GameDialogue.glows(look) ? (look.outline?.captionColor ?? .clear).opacity(0.7) : .clear,
                radius: size * 0.2)
        .opacity(state.opacity)
        .scaleEffect(state.scale)
        .offset(x: size * state.offsetX, y: size * state.offsetY)
    }

    // Resolve both word bounds in this frame so the box follows the measured text
    // without writing positions into view state on every display tick.
    private func highlight(_ box: TitleHighlightBox, from: CGRect?, to: CGRect, words: [TitleWordState],
                           color: RGBA, size: CGFloat) -> some View {
        func opacity(_ index: Int) -> Double {
            let word = words[index]
            return word.opacity * (word.visibleCharacters == 0 ? word.nextCharacterOpacity : 1)
        }
        let start = from ?? to
        let p = CGFloat(box.progress)
        let growth: CGFloat = from == nil ? 0.7 + 0.3 * p : 1
        let alpha = (box.from.map(opacity) ?? 0) * (1 - box.progress) + opacity(box.to) * box.progress
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * p }
        return RoundedRectangle(cornerRadius: size * 0.18 * growth)
            .fill(color.captionColor)
            .frame(width: (mix(start.width, to.width) + size * 0.25) * growth,
                   height: (mix(start.height, to.height) + size * 0.08) * growth)
            .position(x: mix(start.midX, to.midX), y: mix(start.midY, to.midY))
            .opacity(alpha)
    }

    private func letters(_ text: String, _ state: TitleWordState) -> Text {
        let base = state.emphasis ? look.emphasisColor ?? look.color : look.color
        let color = base.mixed(with: look.highlight ?? base, amount: state.highlight).captionColor
        guard let visible = state.visibleCharacters, visible < text.count else {
            return Text(text).foregroundColor(color)
        }
        let prefix = Text(String(text.prefix(visible))).foregroundColor(color)
        let next = String(text.dropFirst(visible).prefix(1))
        return prefix + Text(next).foregroundColor(color.opacity(state.nextCharacterOpacity))
    }

    private func word(_ text: String, _ state: TitleWordState, _ size: CGFloat) -> some View {
        let outline = look.outline?.captionColor ?? .clear
        let width = size * look.outlineWidth * (GameDialogue.matches(look) ? 1 : 0.5)
        return Text(text).hidden().overlay(alignment: .leading) {
            letters(text, state)
                .shadow(color: outline, radius: 0, x: width)
                .shadow(color: outline, radius: 0, x: -width)
                .shadow(color: outline, radius: 0, y: width)
                .shadow(color: outline, radius: 0, y: -width)
        }
        .padding(1)
        .opacity(state.opacity)
        .scaleEffect(state.scale)
        .rotationEffect(.degrees(state.rotation))
        .offset(x: size * state.offsetX, y: size * state.offsetY)
    }
}
