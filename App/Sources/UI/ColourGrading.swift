import EditorCore
import SwiftUI

// Size the interactive label itself. An outer frame only enlarges the space between rows.
struct GradeAction: View {
    let title: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
    }
}

extension Picker {
    func gradingMenu(_ value: Text) -> some View {
        Menu {
            self.pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                value.fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityValue(value)
    }
}

struct ColourGrading: View {
    private enum Tool: String, CaseIterable {
        case wheels = "Wheels", curves = "Curves", secondary = "HSL secondary", match = "Match colour"
        case tone = "Tone", creative = "Creative", vignette = "Vignette"

        var section: GradeSection? {
            switch self {
            case .tone: .tone
            case .creative: .creative
            case .curves: .curves
            case .wheels: .wheels
            case .secondary: .secondary
            case .vignette: .vignette
            case .match: nil
            }
        }
    }

    @ObservedObject var model: EditorModel
    let clip: Clip
    @State private var tool = Tool.wheels
    @State private var measuring = false
    @State private var selectedCorrection = 0

    // The analyser can read file-backed video and photos only.
    private var measurable: Bool {
        guard let item = model.project.mediaItem(clip.mediaID) else { return false }
        return item.kind == .video || item.kind == .image
    }

    private var grade: Binding<ColorGrade> {
        Binding(get: { model.project.clip(clip.id)?.color.grade ?? clip.color.grade }, set: { value in
            guard model.selection == clip.id else { return }
            model.adjustGrade(tool.rawValue) { $0 = value }
        })
    }

    var body: some View {
        DisclosureGroup {
            VStack(spacing: 3) {
                if measurable {
                    Button { analyse() } label: {
                        Label("Auto colour", systemImage: "wand.and.stars")
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color(red: 0.58, green: 0.81, blue: 1))
                }
                if measuring { ProgressView("Measuring colour…") }
                GradeScopes(model: model)
                toolBar
                Group {
                    switch tool {
                    case .wheels: GradeWheel(model: model, grade: grade)
                    case .tone, .creative, .vignette:
                        if let section = tool.section {
                            GradeAdjustmentControls(model: model, clip: clip, section: section, creative: grade.creative)
                                .id(section)
                        }
                    case .curves: GradeCurve(model: model, curves: grade.curves)
                    case .secondary: secondary
                    case .match: if measurable { match }
                    }
                }
                .disabled(!sectionEnabled)
                .allowsHitTesting(sectionEnabled)
                .opacity(sectionEnabled ? 1 : 0.55)
                Divider()
                GradeCubeExport(model: model, clip: clip)
                GradeAction(title: "Reset grade") {
                    guard model.selection == clip.id, !model.isDragging else { return }
                    model.player.pause()
                    model.resetGrade()
                }
                .disabled(clip.color.grade == .identity && !hasGradeKeys)
                .accessibilityHint("Removes grading keyframes. Keeps the basic correction and look.")
            }
            .font(.footnote.monospacedDigit())
            .padding(.horizontal, 8)
            .background(Color(red: 35 / 255, green: 39 / 255, blue: 50 / 255), in: .rect(cornerRadius: 4))
            .disabled(measuring)
        } label: {
            Label("Colour grading", systemImage: "circle.hexagongrid")
                .font(.headline).frame(minHeight: 44)
        }
        .tint(Color(red: 0.58, green: 0.81, blue: 1))
        .onChange(of: measurable) { _, available in
            if !available && tool == .match { tool = .wheels }
        }
        .onChange(of: clip.id) { _, _ in selectedCorrection = 0 }
        .onChange(of: corrections.count) { _, _ in selectedCorrection = currentIndex }
        if hasMask {
            GradeAction(title: corrections.count > 1 ? "Hide all HSL masks" : "Hide HSL mask", action: hideMasks)
                .disabled(model.isDragging)
        }
    }

    private var hasGradeKeys: Bool {
        clip.color.keyframes.contains { $0.key.gradeSection != nil && !$0.value.isEmpty }
    }

    private var sectionEnabled: Bool {
        guard let section = tool.section else { return true }
        return clip.color.grade.isOn(section)
    }

    private var toolBar: some View {
        let tools = Group {
            Picker("Tool", selection: $tool) {
                ForEach(Tool.allCases, id: \.self) { item in
                    if item != .match || measurable { Text(item.rawValue).tag(item) }
                }
            }
            .gradingMenu(Text(tool.rawValue))
            .accessibilityLabel("Grading tool")
            .accessibilityIdentifier("grade.tool")
            if let section = tool.section {
                let enabled = sectionEnabled
                Button {
                    guard model.selection == clip.id, !model.isDragging else { return }
                    let name = (enabled ? "Bypass " : "Enable ") + tool.rawValue
                    model.adjustGrade(name) { grade in
                        if enabled { grade.off.append(section) }
                        else { grade.off.removeAll { $0 == section } }
                    }
                } label: {
                    Image(systemName: enabled ? "eye" : "eye.slash")
                        .font(.body)
                        .foregroundStyle(enabled ? Studio.sky : Color.orange)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("grade.section.\(section.rawValue)")
                .accessibilityLabel("\(tool.rawValue) adjustments")
                .accessibilityValue(enabled ? "On" : "Bypassed")
                .accessibilityHint("Switch this section on or off without losing its settings.")
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 2) { tools }
            VStack(spacing: 0) { tools }
        }
    }

    private func analyse(reference: UUID? = nil) {
        guard !measuring, model.selection == clip.id, !model.isDragging else { return }
        measuring = true
        model.player.pause()
        Task { @MainActor in
            defer { measuring = false }
            guard model.selection == clip.id else { return }
            if let reference {
                await model.matchColor(to: reference, strength: clip.color.grade.match?.strength ?? 1)
            } else {
                await model.autoColor()
            }
        }
    }

    @ViewBuilder private var match: some View {
        let references = model.project.videoTracks.flatMap(\.clips).filter {
            guard $0.id != clip.id, let item = model.project.mediaItem($0.mediaID) else { return false }
            return item.kind == .video || item.kind == .image
        }
        if references.isEmpty {
            Text("Add another video or photo to match its colour.").foregroundStyle(.secondary)
        } else {
            Menu {
                ForEach(references) { other in
                    let name = model.project.mediaItem(other.mediaID)?.name ?? "Clip"
                    let time = model.project.settings.frameRate.timecode(other.start)
                    Button("\(name) · \(time)") { analyse(reference: other.id) }
                }
            } label: {
                Label("Match to clip", systemImage: "eyedropper").frame(minHeight: 44)
            }
            Text("Uses the frame at the playhead. For clips away from the playhead it uses the middle frame.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let match = clip.color.grade.match {
            GradeSlider(model: model, label: "Match strength", value: Binding(
                get: { model.project.clip(clip.id)?.color.grade.match?.strength ?? match.strength },
                set: { value in
                    guard model.selection == clip.id else { return }
                    model.setColorMatchStrength(value)
                }
            ))
            Toggle("Match lightness", isOn: Binding(
                get: { grade.wrappedValue.match?.matchesLightness ?? match.matchesLightness },
                set: { value in
                    guard model.selection == clip.id else { return }
                    model.adjustGrade("Match lightness") { $0.match?.matchesLightness = value }
                }
            ))
            .frame(minHeight: 44)
            .accessibilityHint("Turn off to match colour while keeping the original brightness.")
            GradeAction(title: "Remove match") {
                guard model.selection == clip.id else { return }
                model.removeColorMatch()
            }
        }
    }

    private var corrections: [HSLSecondary] { clip.color.grade.secondaries }
    private var currentIndex: Int { min(selectedCorrection, max(0, corrections.count - 1)) }
    private var hasMask: Bool { corrections.contains(where: \.showMask) }

    private func changeCorrections(_ name: String, select: Int, _ edit: (inout [HSLSecondary]) -> Void) {
        guard model.selection == clip.id, !model.isDragging,
              model.project.clip(clip.id)?.color.grade.secondaries == corrections else { return }
        model.player.pause()
        if model.adjustGrade(name, { edit(&$0.secondaries) }) { selectedCorrection = select }
    }

    private func hideMasks() {
        changeCorrections("Hide HSL masks", select: currentIndex) { stack in
            for i in stack.indices { stack[i].showMask = false }
        }
    }

    private func correctionBar(_ index: Int) -> some View {
        let count = corrections.count
        return HStack(spacing: 2) {
            Menu {
                ForEach(Array(corrections.enumerated()), id: \.offset) { i, entry in
                    Button {
                        selectedCorrection = i
                    } label: {
                        Label("HSL \(i + 1) · \(Int(entry.hue.rounded()))°",
                              systemImage: index == i ? "checkmark" : (entry.showMask ? "eye" : "circle"))
                    }
                    .accessibilityIdentifier("grade.hsl.choose.\(i)")
                }
            } label: {
                HStack(spacing: 5) {
                    if corrections.indices.contains(index) {
                        Circle().fill(Color(hue: corrections[index].hue / 360, saturation: 0.75, brightness: 1))
                            .frame(width: 10, height: 10)
                    }
                    Text(count == 0 ? "HSL" : "HSL \(index + 1)/\(count)").lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption2)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .disabled(count < 2)
            .accessibilityLabel("Selected HSL correction")
            .accessibilityValue(count == 0 ? "None" : "\(index + 1) of \(count)")
            .accessibilityIdentifier("grade.hsl.selection")
            Button {
                changeCorrections("Add HSL correction", select: count) { $0.append(HSLSecondary()) }
            } label: {
                Image(systemName: "plus").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Add HSL correction")
            .disabled(count >= ColorGrade.maxSecondaries)
            Menu {
                Button("Move earlier", systemImage: "arrow.up") {
                    changeCorrections("Move HSL correction", select: index - 1) { $0.swapAt(index, index - 1) }
                }.disabled(index == 0)
                Button("Move later", systemImage: "arrow.down") {
                    changeCorrections("Move HSL correction", select: index + 1) { $0.swapAt(index, index + 1) }
                }.disabled(index + 1 >= count)
                if hasMask {
                    Button("Hide all HSL masks", systemImage: "eye.slash", action: hideMasks)
                }
                Button("Remove HSL correction", systemImage: "trash", role: .destructive) {
                    changeCorrections("Remove HSL correction", select: max(0, min(index, count - 2))) {
                        $0.remove(at: index)
                    }
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("HSL correction options")
            .disabled(count == 0)
        }
        .disabled(model.isDragging)
    }

    @ViewBuilder private var secondary: some View {
        let index = currentIndex
        let key = Binding<HSLSecondary>(
            get: {
                let stack = grade.wrappedValue.secondaries
                return stack.indices.contains(index) ? stack[index] : HSLSecondary()
            },
            set: { value in
                var updated = grade.wrappedValue
                if updated.secondaries.isEmpty && index == 0 {
                    updated.secondaries.append(value)
                } else if updated.secondaries.indices.contains(index) {
                    updated.secondaries[index] = value
                } else { return }
                grade.wrappedValue = updated
            }
        )
        correctionBar(index)
        if measurable { SecondaryEyedropper(model: model, clip: clip, index: index).id(clip.id) }
        Toggle("Show HSL mask", isOn: key.showMask).frame(minHeight: 44)
        if key.wrappedValue.showMask {
            Picker("Mask preview", selection: key.maskPreview) {
                ForEach(SecondaryPreview.allCases, id: \.self) { preview in
                    Text(preview.title).tag(preview)
                }
            }
            .gradingMenu(Text(key.wrappedValue.maskPreview.title))
            .accessibilityLabel("Mask preview")
            .accessibilityIdentifier("grade.maskPreview")
            Text(sectionEnabled ? "The mask is for preview only. Exports use the correction."
                                : "The mask will return when you enable HSL secondary.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Toggle("Invert selection", isOn: key.invert).frame(minHeight: 44)
        GradeSlider(model: model, label: "Hue", value: key.hue, limits: 0...359, degrees: true)
        GradeSlider(model: model, label: "Hue range", value: key.hueRange, limits: 0...180, degrees: true)
        GradeSlider(model: model, label: "Hue softness", value: key.hueSoftness, limits: 0...180, degrees: true)
        thresholds("Saturation", low: key.saturationLow, high: key.saturationHigh, softness: key.saturationSoftness)
        thresholds("Luma", low: key.lumaLow, high: key.lumaHigh, softness: key.lumaSoftness)
        Divider()
        GradeSlider(model: model, label: "Mask blur", value: key.blur)
        Text("Adjust selected colours").font(.headline)
        GradeSlider(model: model, label: "HSL temperature", value: key.temperature, limits: -1...1)
        GradeSlider(model: model, label: "HSL tint", value: key.tint, limits: -1...1)
        GradeSlider(model: model, label: "HSL contrast", value: key.contrast, limits: -1...1)
        GradeSlider(model: model, label: "Hue shift", value: key.hueShift, limits: -180...180, degrees: true)
        GradeSlider(model: model, label: "Saturation scale", value: key.saturation, limits: 0...2)
        GradeSlider(model: model, label: "Brightness", value: key.brightness, limits: -1...1)
        GradeAction(title: "Reset HSL") {
            changeCorrections("Reset HSL", select: index) { stack in
                if stack.count == 1 { stack.removeAll() } else { stack[index] = HSLSecondary() }
            }
        }
        .disabled(corrections.isEmpty || model.isDragging)
        .accessibilityHint("Reset only the selected HSL correction.")
    }

    private func thresholds(_ name: String, low: Binding<Double>, high: Binding<Double>,
                            softness: Binding<Double>) -> some View {
        DisclosureGroup {
            GradeSlider(model: model, label: "\(name) minimum", value: Binding(
                get: { low.wrappedValue }, set: { low.wrappedValue = min($0, high.wrappedValue) }
            ))
            GradeSlider(model: model, label: "\(name) maximum", value: Binding(
                get: { high.wrappedValue }, set: { high.wrappedValue = max($0, low.wrappedValue) }
            ))
            GradeSlider(model: model, label: "\(name) softness", value: softness)
        } label: {
            Text("\(name) range").frame(minHeight: 44)
        }
    }
}

struct GradeSlider: View {
    let model: EditorModel
    let label: String
    let value: Binding<Double>
    var limits: ClosedRange<Double> = 0...1
    var degrees = false

    var body: some View {
        let reading = degrees ? "\(Int(value.wrappedValue.rounded()))°" : value.wrappedValue.formatted(.percent)
        VStack(spacing: 0) {
            LabeledContent(label, value: reading).font(.caption.monospacedDigit())
            InspectorSlider(model: model, label: label, reading: reading, value: value,
                            limits: limits, step: degrees ? 1 : 0.01)
        }
    }
}
