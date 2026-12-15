import Combine
import EditorCore
import Foundation
import SwiftUI

struct RenderSettings: View {
    let model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var waiting = 0
    @State private var running = false
    @State private var automatic = false
    @State private var projectBytes: Int64 = 0
    @State private var totalBytes: Int64 = 0
    @State private var limit: Int64
    @State private var confirmDelete = false
    @State private var notice: String?

    private static let sky = Color(red: 0.49, green: 0.75, blue: 1)
    private static let card = Color(red: 0.137, green: 0.153, blue: 0.196)
    private static let panel = Color(red: 0.106, green: 0.118, blue: 0.149)
    private static let gigabyte: Int64 = 1_000_000_000

    init(model: EditorModel) {
        self.model = model
        _limit = State(initialValue: model.renderCacheLimit)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    heading("Preview")
                    renderActions
                    NavigationLink {
                        ProxySettings(model: model)
                    } label: {
                        Label("Proxies and storage", systemImage: "externaldrive")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .overlay(alignment: .trailing) { Image(systemName: "chevron.right") }
                    }
                    .accessibilityLabel("Proxies and storage")
                    heading("On this device")
                    preferences
                    storage
                }
                .font(.subheadline)
                .padding(14)
            }
            .background(Self.panel)
            .navigationTitle("Render cache")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.frame(minWidth: 44, minHeight: 44)
                }
            }
        }
        .tint(Self.sky)
        .preferredColorScheme(.dark)
        .onReceive(model.renderCache.$waiting) { waiting = $0 }
        .onReceive(model.renderCache.$auto) { automatic = $0 == .whenIdle }
        .onReceive(model.renderCache.$bytes) { projectBytes = $0 }
        .onReceive(model.renderCache.$totalBytes) { totalBytes = $0 }
        .onReceive(model.renderCache.$current.map { $0 != nil }.removeDuplicates()) { active in
            running = active
            if active { notice = nil }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.caption2.weight(.semibold))
            .tracking(1.2)
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var renderActions: some View {
        if running || waiting > 0 {
            RenderActivity(cache: model.renderCache, rate: model.project.settings.frameRate)
            Button {
                // A manual stop alone lets idle rendering restart on the very next tick.
                if automatic { model.autoRender = .off }
                model.stopRendering()
                notice = "Stopped. Finished previews are still available."
            } label: {
                Label(automatic ? "Stop and turn off auto render" : "Stop rendering", systemImage: "stop.fill")
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(Self.card, in: RoundedRectangle(cornerRadius: 5))
            }
        } else {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
            layout {
                renderButton("Render In to Out", symbol: "arrow.left.and.right", action: model.renderInToOut)
                renderButton("Render all", symbol: "film.stack", action: model.renderAll)
            }
            .disabled(model.project.isEmpty)
            Text(notice ?? "In to Out renders demanding sections between your marks. Render all includes every picture. Exports always use the originals.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func renderButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            notice = model.renderProgress == nil && model.renderCache.waiting == 0
                ? "No sections queued for this range." : nil
        } label: {
            Label(title, systemImage: symbol)
                .font(.footnote.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Self.sky.opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
        }
    }

    private var preferences: some View {
        VStack(spacing: 0) {
            Toggle("Render when idle", isOn: Binding(
                get: { automatic },
                set: { model.autoRender = $0 ? .whenIdle : .off }
            ))
            .frame(minHeight: 48)
            Divider()
            Menu {
                ForEach([1, 2, 5, 10, 20, 50], id: \.self) { gb in
                    let bytes = Int64(gb) * Self.gigabyte
                    Button {
                        model.renderCacheLimit = bytes
                        limit = model.renderCacheLimit
                    } label: {
                        if bytes == limit {
                            Label("\(gb) GB", systemImage: "checkmark")
                        } else {
                            Text("\(gb) GB")
                        }
                    }
                }
            } label: {
                HStack {
                    Text("Cache limit").foregroundStyle(.primary)
                    Spacer()
                    Text(size(limit)).monospacedDigit()
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Cache limit")
            .accessibilityValue(size(limit))
        }
        .padding(.horizontal, 12)
        .background(Self.card, in: RoundedRectangle(cornerRadius: 5))
    }

    @ViewBuilder private var storage: some View {
        VStack(spacing: 8) {
            LabeledContent("This project", value: size(projectBytes))
            LabeledContent("All projects", value: size(totalBytes))
            ProgressView(value: min(Double(totalBytes) / Double(max(1, limit)), 1))
                .accessibilityLabel("Cache storage used")
                .accessibilityValue("\(size(totalBytes)) of \(size(limit))")
        }
        .monospacedDigit()
        .padding(12)
        .background(Self.card, in: RoundedRectangle(cornerRadius: 5))
        Text("After each render, older previews may be removed to stay within the limit. Previews in use can exceed it.")
            .font(.footnote).foregroundStyle(.secondary)
        Button(role: .destructive) {
            confirmDelete = true
        } label: {
            Label("Delete this project’s render files", systemImage: "trash")
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Self.card, in: RoundedRectangle(cornerRadius: 5))
        }
        .disabled(projectBytes == 0)
        .confirmationDialog("Delete this project’s render files?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete render files", role: .destructive) {
                model.deleteRenderFiles()
                notice = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This stops the current render. Your media and edits stay intact. Automatic rendering can recreate previews when idle.")
        }
    }

    private func size(_ bytes: Int64) -> String {
        bytes == 0 ? "0 bytes" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
    }
}

// Keep the per-segment progress updates here, outside the editor and settings controls.
private struct RenderActivity: View {
    @ObservedObject var cache: RenderCacheController
    let rate: FrameRate

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let current = cache.current {
                ProgressView(value: current.progress) {
                    Text("Current section")
                } currentValueLabel: {
                    Text(current.progress.formatted(.percent.precision(.fractionLength(0))))
                }
                Text("\(rate.timecode(current.range.start)) – \(rate.timecode(current.range.end))")
                    .font(.caption.monospaced())
            }
            LabeledContent("Sections pending", value: String(cache.waiting)).font(.footnote)
        }
        .monospacedDigit()
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
    }
}
