import EditorCore
import SwiftUI
import UIKit

extension ClipLabel {
    var swatch: UIColor {
        switch self {
        case .red: .systemRed
        case .orange: .systemOrange
        case .yellow: .systemYellow
        case .green: .systemGreen
        case .teal: .systemTeal
        case .blue: .systemBlue
        case .purple: .systemPurple
        case .pink: .systemPink
        }
    }
}

struct ClipAppearanceControls: View {
    let model: EditorModel
    let clip: Clip
    @State private var renaming = false
    @State private var name = ""

    var body: some View {
        HStack(spacing: 5) {
            Button {
                name = clip.name ?? ""
                renaming = true
            } label: {
                cell("Rename", icon: "pencil")
            }
            .accessibilityLabel("Rename clip")
            .accessibilityValue(clip.name ?? "Original name")
            .alert("Rename clip", isPresented: $renaming) {
                TextField("Clip name", text: $name)
                Button("Cancel", role: .cancel) {}
                Button("Save") { model.renameClip(clip.id, to: name) }
            } message: {
                Text("Only this timeline clip changes. Leave blank to restore the original name.")
            }
            Menu {
                Button("No label", systemImage: "circle.slash") { model.setClipLabel(clip.id, to: nil) }
                ForEach(ClipLabel.allCases, id: \.self) { colour in
                    Button {
                        model.setClipLabel(clip.id, to: colour)
                    } label: {
                        Label(colour.title, systemImage: clip.label == colour ? "checkmark.circle.fill" : "circle.fill")
                    }
                    .tint(Color(uiColor: colour.swatch))
                    .accessibilityIdentifier("clip.label.\(colour.rawValue)")
                }
            } label: {
                cell(clip.label?.title ?? "Label", icon: clip.label == nil ? "tag" : "tag.fill",
                     tint: clip.label.map { Color(uiColor: $0.swatch) } ?? Studio.sky)
            }
            .accessibilityLabel("Clip label")
            .accessibilityValue(clip.label?.title ?? "No label")
            Button {
                model.setClipEnabled(clip.id, to: !clip.isEnabled)
            } label: {
                cell(clip.isEnabled ? "Enabled" : "Disabled", icon: clip.isEnabled ? "checkmark.circle" : "nosign",
                     tint: clip.isEnabled ? Studio.mint : .orange)
            }
            .accessibilityLabel(clip.isEnabled ? "Disable clip" : "Enable clip")
            .accessibilityHint(clip.linkID == nil ? "Affects playback and export." : "Also changes linked clips in playback and export.")
            .disabled(model.isRecordingVoiceOver)
        }
        .buttonStyle(.plain)
    }

    private func cell(_ name: String, icon: String, tint: Color = Studio.sky) -> some View {
        VStack(spacing: 3) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(name).font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 48)
        .background(Studio.card, in: .rect(cornerRadius: 5))
        .contentShape(Rectangle())
    }
}
