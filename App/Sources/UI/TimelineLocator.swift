import EditorCore
import SwiftUI

/// Pause once, then keep a draft. Typing or cancelling never chases the player.
struct TimelineLocator: View {
    struct Request: Identifiable {
        let id = UUID()
        let target: EditorCommandTarget
        let address: TimelineAddress
    }

    @ObservedObject var model: EditorModel
    let request: Request
    @State private var unit = TimelineAddress.Unit.timecode
    @State private var text = ""
    @FocusState private var typing: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    private var address: TimelineAddress { request.address }
    private var rate: FrameRate { address.rate }
    private var result: Result<Time, TimelineAddress.Issue> { address.read(text, unit: unit) }
    private var frameField: String { address.frameDigits == 3 ? "FFF" : "FF" }

    private var hint: String {
        switch unit {
        case .timecode:
            return "HH:MM:SS:" + frameField + " or digits from the right."
        case .frames: return "Frame 0 is the start. +5 or -5 moves from the paused frame."
        case .seconds: return "Elapsed seconds, rounded to the nearest frame."
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            let canGo = (try? result.get()) != nil && model.keyboardReady
            HStack(spacing: 4) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Cancel")
                .accessibilityIdentifier("locator.cancel")
                Text("Go to Time")
                    .font(.headline).lineLimit(1).minimumScaleFactor(0.65)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button(action: go) {
                    Text("Go").bold().frame(minWidth: 48, minHeight: 44).contentShape(Rectangle())
                }
                .foregroundStyle(Studio.sky)
                .disabled(!canGo)
                .opacity(canGo ? 1 : 0.5)
                .accessibilityIdentifier("locator.go")
            }
            .padding(.trailing, 6)
            .background(Studio.header)
            ScrollView {
                VStack(spacing: 6) {
                    if typeSize.isAccessibilitySize {
                        Menu(unit.rawValue) { units }.frame(minHeight: 44)
                    } else {
                        HStack(spacing: 1) { units }
                    }
                    entry
                    if !text.isEmpty, case .failure(let issue) = result {
                        Text(issue.rawValue).foregroundStyle(Studio.gold)
                    } else {
                        let time = (try? result.get()) ?? address.origin
                        Text("\(rate.timecode(time)) · Frame \(rate.frameIndex(at: time).formatted(.number.grouping(.never)))")
                            .monospacedDigit()
                            .foregroundStyle(Studio.sky)
                            .accessibilityIdentifier("locator.preview")
                    }
                    Text(hint)
                    let fps = rate.framesPerSecond.formatted(.number.precision(.fractionLength(0...3)))
                    Text("\(fps) fps · End \(rate.timecode(address.duration))")
                    if unit == .timecode && (rate == .ntsc30 || rate == .ntsc60) {
                        Text("For drop-frame, use a semicolon before frames. The timeline shows non-drop.")
                    }
                }
                .font(.footnote)
                .foregroundStyle(Studio.muted)
                .padding(8)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
        }
        .buttonStyle(.plain)
        .background(Studio.panel)
        .onAppear { typing = true }
        .accessibilityAction(.escape) { dismiss() }
    }

    private var units: some View {
        ForEach(TimelineAddress.Unit.allCases, id: \.self) { value in
            Button {
                if unit != value { text = ""; unit = value }
                typing = true
            } label: {
                Text(value.rawValue)
                    .font(.subheadline.weight(.medium)).lineLimit(1).minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(unit == value ? Studio.sky : Color.primary)
                    .background(unit == value ? Studio.header : Studio.card)
            }
            .accessibilityAddTraits(unit == value ? .isSelected : [])
        }
    }

    private var entry: some View {
        HStack(spacing: 2) {
            nudge(-1)
            TextField(unit == .timecode ? "HH:MM:SS:" + frameField : unit.rawValue, text: $text)
                .keyboardType(.numbersAndPunctuation)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.go)
                .focused($typing)
                .onSubmit(go)
                .font(.body.monospacedDigit())
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .frame(minHeight: 44)
                .background(Studio.canvas)
                .accessibilityLabel(unit.rawValue)
                .accessibilityHint(hint)
                .accessibilityIdentifier("locator.input")
            nudge(1)
        }
    }

    private func nudge(_ step: Int64) -> some View {
        let base: Time? = text.isEmpty ? address.origin : try? result.get()
        let target = base.flatMap { try? address.position(rate.frameIndex(at: $0) + step).get() }
        return Button {
            if let target { unit = .timecode; text = rate.timecode(target) }
        } label: {
            Image(systemName: step < 0 ? "chevron.left" : "chevron.right")
                .frame(width: 44, height: 44).background(Studio.card)
        }
        .disabled(target == nil)
        .opacity(target == nil ? 0.5 : 1)
        .accessibilityLabel(step < 0 ? "Subtract one frame" : "Add one frame")
    }

    private func go() {
        guard let time = try? result.get() else { return }
        guard model.keyboardReady, request.target.matchesForSeek(model.commandTarget) else { dismiss(); return }
        model.player.pause()
        model.editorSeek(time)
        dismiss()
    }
}
