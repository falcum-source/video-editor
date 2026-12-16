import EditorCore
import SwiftUI

struct ProxySettings: View {
    @ObservedObject var model: EditorModel
    var body: some View {
        // Count unused media across sequences only after an edit, never on a proxy progress tick.
        ProxyList(model: model, manager: model.mediaManager,
                  videos: model.rootProject.media.filter { $0.kind == .video },
                  unused: Set(model.rootProject.unusedMedia.map(\.id)), mode: model.proxyMode)
    }
}

private struct ProxyList: View {
    let model: EditorModel
    @ObservedObject var manager: MediaManager
    let videos: [MediaItem]
    let unused: Set<UUID>
    let mode: ProxyMode
    @State private var usage: StorageUse?
    @State private var refresh = UUID()
    @State private var optimizing: UUID?
    @State private var confirmation: Action?
    @State private var notice: String?
    @State private var optimizationError: (id: UUID, message: String)?

    private enum Action {
        case proxies, caches, optimize(MediaItem), unused(Set<UUID>)

        var title: String {
            switch self {
            case .proxies: return "Delete proxies"
            case .caches: return "Clear proxies and waveforms"
            case .optimize: return "Optimise media"
            case .unused(let ids): return "Remove unused media (\(ids.count))"
            }
        }

        var details: String {
            switch self {
            case .proxies, .caches:
                return "This stops proxy creation. Duplicate projects can share these proxies. Media and edits stay intact. Cached files can be created again."
            case .optimize(let item):
                return "Replace “\(item.name)” in the project with a full-size, constant-frame-rate copy. This affects export and uses extra space. Undo before closing to keep the original file."
            case .unused:
                return "Remove every media item unused across all sequences. Files still unused when you close will be deleted from the project. Undo before closing to keep them."
            }
        }
    }

    private var blocked: Bool {
        optimizing != nil || !manager.optimizing.isEmpty || !model.isOpen || model.isImporting
            || model.isDragging || model.exporter.isExporting || model.isRecordingVoiceOver
    }

    private var modeInfo: String {
        switch mode {
        case .off: return "Preview uses originals. You can still prepare proxies manually."
        case .auto: return "Automatically prepare smaller copies of demanding videos."
        case .always: return "Prepare copies of demanding videos and any video larger than proxy size."
        }
    }

    var body: some View {
        List {
            Section {
                Picker("Proxy mode", selection: Binding(get: { mode }, set: { model.proxyMode = $0 })) {
                    ForEach(ProxyMode.allCases) { mode in Text(mode.title).tag(mode) }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("proxies.mode")
                .frame(minHeight: 44)
                .disabled(blocked)
                Button("Make all proxies") { model.makeProxies(for: videos.map(\.id)) }
                    .frame(minHeight: 44)
                    .disabled(blocked || !videos.contains { canMake($0) })
            } header: {
                Text("Preview")
            } footer: {
                Text(modeInfo + " This setting applies on this device. Exports never use proxies.")
            }
            .listRowBackground(Studio.card)

            if let notice { Text(notice).font(.footnote).foregroundStyle(Studio.sky) }
            Section("Project storage") {
                if let usage {
                    LabeledContent("Media", value: size(usage.media))
                    LabeledContent("Proxies", value: size(usage.proxies))
                    LabeledContent("Waveforms", value: size(usage.caches))
                    LabeledContent("Other files", value: size(usage.other))
                }
                Button { refresh = UUID() } label: {
                    Label("Refresh storage", systemImage: "arrow.clockwise")
                        .frame(minHeight: 44)
                }
                .disabled(usage == nil)
            }
            .listRowBackground(Studio.card)

            if !videos.isEmpty {
                Section("Videos") {
                    ForEach(videos) { item in video(item) }
                }
                .listRowBackground(Studio.card)
            }
            Section("Free up space") {
                let active = manager.proxyStatuses.values.contains { $0.isBusy || $0.isReady }
                let hasProxies = active || (usage?.proxies ?? 0) > 0
                destructive(.proxies, enabled: hasProxies)
                destructive(.caches, enabled: hasProxies || (usage?.caches ?? 0) > 0)
                destructive(.unused(unused), enabled: !unused.isEmpty)
            }
            .listRowBackground(Studio.card)
        }
        .font(.subheadline)
        .scrollContentBackground(.hidden)
        .background(Studio.panel)
        .navigationTitle("Proxies and storage")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(optimizing != nil)
        .interactiveDismissDisabled(optimizing != nil)
        .task(id: refresh) {
            let measured = await model.measureStorage()
            if !Task.isCancelled { usage = measured }
        }
        .onChange(of: manager.proxyStatuses.values.filter(\.isReady).count) { _, _ in refresh = UUID() }
        .alert(confirmation?.title ?? "", isPresented: Binding(
            get: { confirmation != nil },
            set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { action in
            if case .optimize = action {
                Button(action.title) { perform(action) }
            } else {
                Button(action.title, role: .destructive) { perform(action) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            if case .unused(let ids) = action {
                let names = model.rootProject.media.filter { ids.contains($0.id) }.prefix(5).map(\.name)
                Text(action.details + "\n\n" + names.joined(separator: "\n") + (ids.count > 5 ? "\n…" : ""))
            } else {
                Text(action.details)
            }
        }
    }

    private func destructive(_ action: Action, enabled: Bool) -> some View {
        Button(action.title, role: .destructive) { confirmation = action }
            .frame(minHeight: 44)
            .disabled(!enabled || blocked)
    }

    private func canMake(_ item: MediaItem) -> Bool {
        let status = model.proxyStatus(for: item.id)
        return !status.isBusy && !status.isReady
    }

    private func video(_ item: MediaItem) -> some View {
        let status = model.proxyStatus(for: item.id)
        return VStack(alignment: .leading, spacing: 4) {
            Text(item.name).fontWeight(.semibold)
            switch status {
            case .none: Text("Original only")
            case .queued: Text("Proxy queued")
            case .making(let progress): ProgressView("Making proxy", value: progress)
            case .ready: Label("Proxy ready", systemImage: "checkmark.circle").foregroundStyle(Studio.mint)
            case .failed: Text("Proxy failed").foregroundStyle(Studio.gold)
            }
            if optimizing == item.id {
                ProgressView("Optimising", value: manager.optimizing[item.id] ?? 0)
            } else {
                if let error = optimizationError, error.id == item.id {
                    Text(error.message).foregroundStyle(Studio.gold)
                }
                if model.needsOptimizing(item.id) {
                    Label("Variable frame rate", systemImage: "waveform.path").foregroundStyle(Studio.gold)
                }
                HStack(spacing: 16) {
                    if canMake(item) {
                        Button(status == .failed ? "Retry proxy" : "Make proxy") { model.makeProxies(for: [item.id]) }
                            .frame(minHeight: 44)
                    }
                    Button("Optimise media") { confirmation = .optimize(item) }
                        .frame(minHeight: 44)
                        .disabled(status.isBusy || model.project.mediaItem(item.id) == nil)
                }
                .buttonStyle(.borderless)
                .disabled(blocked)
            }
        }
        .font(.footnote)
    }

    private func perform(_ action: Action) {
        guard !blocked else { return }
        notice = nil
        switch action {
        case .proxies: model.deleteProxies()
        case .caches: model.clearCaches()
        case .unused(let ids):
            guard ids == Set(model.rootProject.unusedMedia.map(\.id)) else {
                notice = "Media changed. Review unused items again."
                return
            }
            notice = "Removed \(model.removeUnusedMedia()) items. Undo before closing to restore them."
        case .optimize(let item):
            guard model.project.mediaItem(item.id) == item, !model.proxyStatus(for: item.id).isBusy else { return }
            optimizationError = nil
            optimizing = item.id
            Task { @MainActor in
                let previous = model.message
                if await model.optimizeMedia(item.id) {
                    notice = "Optimised \(item.name)."
                } else if let message = model.message, message != previous {
                    optimizationError = (item.id, message)
                    model.message = nil
                } else {
                    optimizationError = (item.id, "Couldn’t optimise \(item.name).")
                }
                optimizing = nil
                refresh = UUID()
            }
            return
        }
        refresh = UUID()
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
    }
}
