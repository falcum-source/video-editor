import EditorCore
import SwiftUI

struct EditorExchangeSheet: View {
    let model: EditorModel
    let format: ExchangeFormat

    @Environment(\.dismiss) private var dismiss
    @State private var mode = ArchiveMediaMode.all
    @State private var operation: UUID?
    @State private var percent = 0
    @State private var result: OtherEditorExport?
    @State private var issue: String?
    @State private var acknowledged = false

    // The engine replaces its previous temporary folder on each invocation.
    // Keep a second window from replacing the file while the first can still share it.
    private final class Slot {}
    @MainActor private static weak var active: Slot?
    @State private var slot = Slot()

    private let sky = Color(red: 0.49, green: 0.75, blue: 1)
    private let panel = Color(red: 0.106, green: 0.118, blue: 0.149)
    private var fileType: String { mode == .none ? format.fileExtension.uppercased() : "ZIP" }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(format.title).font(.headline)
                    if let result {
                        ready(result)
                    } else if operation != nil {
                        ProgressView(value: Double(percent), total: 100) {
                            Text(percent == 100 ? "Finishing…" : "Preparing \(fileType)…")
                        } currentValueLabel: {
                            Text("\(percent)%").monospacedDigit()
                        }
                    } else {
                        options
                    }
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .background(panel)
            .navigationTitle("Export timeline")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Close timeline export")
                    .disabled(operation != nil)
                }
            }
        }
        .presentationDetents([.height(490), .large])
        .interactiveDismissDisabled(operation != nil)
        .preferredColorScheme(.dark)
        .tint(sky)
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 8) {
            if format == .edl {
                Text("EDL keeps the first video track, up to four audio tracks, cuts and dissolves.")
                    .foregroundStyle(.secondary)
            }
            Text("MEDIA").font(.caption.weight(.semibold)).tracking(1).foregroundStyle(.secondary)
            choice(.all, "All media", "Include each referenced source file in full.")
            choice(.trimmed, "Used media", "Trim clips with 1 second extra on each side.")
            choice(.none, "Timeline only", "Relink your own media in the other editor.")
            Text(mode == .trimmed
                 ? "Files can include gaps between cuts or whole originals. Privacy edits don’t transfer."
                 : "This editable timeline can expose original footage and audio. Use video export for privacy edits.")
                .font(.footnote).foregroundStyle(.secondary)
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Button(action: prepare) {
                action("Prepare \(fileType)", symbol: "square.and.arrow.up")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("exchange.prepare")
            .padding(.top, 6)
        }
    }

    private func choice(_ value: ArchiveMediaMode, _ title: String, _ detail: String) -> some View {
        let selected = mode == value
        let card = Color(red: 0.137, green: 0.153, blue: 0.196)
        let shape = RoundedRectangle(cornerRadius: 5)
        return Button {
            mode = value
            issue = nil
        } label: {
            HStack(spacing: 10) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(sky).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).fontWeight(.semibold)
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .multilineTextAlignment(.leading)
            .padding(12)
            .frame(minHeight: 44)
            .background(selected ? sky.opacity(0.16) : card, in: shape)
            .overlay { shape.strokeBorder(selected ? sky.opacity(0.6) : .white.opacity(0.1)) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title). \(detail)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("exchange.\(value.rawValue)")
    }

    @ViewBuilder private func ready(_ item: OtherEditorExport) -> some View {
        Label(item.disclosure == nil ? "Ready to share" : "Review before sharing",
              systemImage: item.disclosure == nil ? "checkmark.circle.fill" : "exclamationmark.shield")
            .foregroundStyle(sky)
        Text(item.url.lastPathComponent).font(.footnote)
        if mode == .none {
            Text("Relink your own media in the other editor.").foregroundStyle(.secondary)
        }
        if let disclosure = item.disclosure {
            Text(disclosure).foregroundStyle(.orange)
            Toggle("Allow sharing this editable timeline", isOn: $acknowledged)
                .frame(minHeight: 44)
                .accessibilityIdentifier("exchange.consent")
        }
        ForEach(item.warnings.indices, id: \.self) { index in
            Label(item.warnings[index], systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        }
        ShareLink(item: item.url) {
            action("Share \(fileType)", symbol: "square.and.arrow.up")
        }
        .buttonStyle(.plain)
        .disabled(item.disclosure != nil && !acknowledged)
        .opacity(item.disclosure != nil && !acknowledged ? 0.5 : 1)
        .accessibilityIdentifier("exchange.share")
    }

    private func action(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(panel)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(sky, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
    }

    @MainActor private func prepare() {
        guard operation == nil, result == nil else { return }
        guard Self.active == nil else {
            issue = "Finish sharing the timeline in the other window first."
            return
        }
        Self.active = slot
        let id = UUID()
        operation = id
        issue = nil
        percent = 0
        Task { @MainActor in
            defer {
                operation = nil
                if result == nil { Self.active = nil }
            }
            do {
                result = try await model.exportForOtherEditor(format: format, includeMedia: mode) { fraction in
                    guard operation == id, fraction.isFinite else { return }
                    let next = Int(min(1, max(0, fraction)) * 100)
                    if next > percent { percent = next }
                }
            } catch is CancellationError {
                issue = "Export cancelled. You can try again."
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}
