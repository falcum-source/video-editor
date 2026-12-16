import EditorCore
import SwiftUI
#if canImport(Translation)
import Translation
#endif

struct CaptionTranslationPanel: View {
    @ObservedObject var model: EditorModel
    let request: CaptionTranslationRequest
    let path: [UUID]
    let trackName: String
    let back: () -> Void
    let done: () -> Void

    private struct Job: Identifiable {
        let id = UUID()
        let pair: CaptionTranslationChoice.Pair
        let hideSource: Bool
    }

    @State private var languages: [(language: Locale.Language, name: String)]?
    @State private var choice = CaptionTranslationChoice()
    @State private var hideSource = false
    @State private var job: Job?
    @State private var started: UUID?
    @State private var error: String?

    private var current: Bool {
        model.isOpen && path == model.timelinePath && model.project.track(request.track.id) == request.track
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if job == nil {
                    Button(action: back) {
                        Image(systemName: "chevron.left").font(.system(size: 17))
                            .frame(width: 46, height: 46).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Back to auto captions")
                }
                Text("Translate captions").font(.subheadline.bold())
                    .lineLimit(1).minimumScaleFactor(0.65)
                    .padding(.leading, job == nil ? 0 : 12)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if let active = job {
                    // The only exit during translation must fit even when the
                    // progress text wraps below the fold in a short window.
                    Button(role: .cancel) {
                        if job?.id == active.id { job = nil }
                    } label: {
                        Text("Cancel").font(.footnote.bold())
                            .lineLimit(1).minimumScaleFactor(0.7)
                            .padding(.horizontal, 12)
                            .frame(minWidth: 46, minHeight: 46)
                            .contentShape(Rectangle())
                    }
                    .foregroundStyle(Studio.sky)
                    .layoutPriority(1)
                    .accessibilityLabel("Cancel translation")
                    .keyboardShortcut(.cancelAction)
                } else {
                    Button(action: done) {
                        Image(systemName: "xmark").font(.system(size: 17))
                            .frame(width: 46, height: 46).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Close auto captions")
                    .keyboardShortcut(.cancelAction)
                }
            }
            .background(Color.white.opacity(0.04))
            Divider()
            if let job {
                running(job).id(job.id)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(trackName).font(.subheadline.bold())
                            .accessibilityIdentifier("captions.translation.track")
                        Text("\(request.lines.count) enabled \(request.lines.count == 1 ? "title" : "titles") · New track · Original kept")
                            .foregroundStyle(.secondary)
                        if !current {
                            Text("The caption track changed. Go back and select it again.").foregroundStyle(.orange)
                        } else if !EditorModel.canTranslateCaptions {
                            Text(CaptionTranslationStatus.unavailable.message ?? "Translation unavailable.")
                                .accessibilityIdentifier("captions.translation.status")
                        } else if let languages {
                            if languages.isEmpty {
                                Text("Apple Translation has no languages available on this device.")
                                    .accessibilityIdentifier("captions.translation.status")
                                Button("Try again") { self.languages = nil }
                                    .frame(minHeight: 46).foregroundStyle(Studio.sky)
                            } else {
                                options
                            }
                        } else {
                            ProgressView("Checking languages…")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                }
                .task(id: languages == nil) {
                    guard languages == nil, EditorModel.canTranslateCaptions else { return }
                    let list = await model.captionTranslationLanguages()
                    if !Task.isCancelled { languages = list }
                }
            }
        }
        .interactiveDismissDisabled(job != nil)
        .onDisappear { job = nil }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                language("From", selected: $choice.source)
                Divider()
                language("To", selected: $choice.target)
            }
            .background(Color.white.opacity(0.055), in: .rect(cornerRadius: 8))
            Text(choice.explanation)
                .accessibilityIdentifier("captions.translation.status")
            if request.canHideSource {
                Toggle("Hide original track", isOn: $hideSource)
                    .frame(minHeight: 46)
            }
            Text(visibility).foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.orange) }
            Button {
                guard current, let pair = choice.pair, choice.action != nil,
                      job == nil, !model.isDragging, !model.isImporting else { return }
                model.player.pause()
                error = nil
                job = Job(pair: pair, hideSource: hideSource && request.canHideSource)
            } label: {
                Text(choice.action ?? "Translate").frame(maxWidth: .infinity, minHeight: 46)
            }
            .buttonStyle(StudioButton(emphasized: true))
            .disabled(choice.action == nil || !current || model.isDragging || model.isImporting)
            .accessibilityIdentifier("captions.translation.submit")
        }
        .onChange(of: choice.pair) { _, _ in error = nil }
        .task(id: choice.pair) {
            guard let pair = choice.pair, !choice.sameLanguage else { return }
            let status = await model.captionTranslationStatus(from: pair.from, to: pair.to)
            if !Task.isCancelled { choice.received(status, for: pair) }
        }
    }

    private var visibility: String {
        if request.track.hidden { return "The original stays hidden. Undo removes the translation." }
        if hideSource { return "Undo removes the translation and shows the original again." }
        if !request.canHideSource { return "The original stays visible. Titles may overlap. Undo removes the translation." }
        return "Both tracks will appear in the same position. Undo removes the translation."
    }

    private func language(_ title: String, selected: Binding<Locale.Language?>) -> some View {
        let name = languages?.first { $0.language == selected.wrappedValue }?.name ?? "Choose"
        return Menu {
            ForEach(languages ?? [], id: \.language) { option in
                Button {
                    selected.wrappedValue = option.language
                } label: {
                    if option.language == selected.wrappedValue {
                        Label(option.name, systemImage: "checkmark")
                    } else {
                        Text(option.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(title).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(name).multilineTextAlignment(.trailing)
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
            .foregroundStyle(Studio.sky)
            .padding(.horizontal, 10)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityValue(name)
    }

    @ViewBuilder
    private func running(_ task: Job) -> some View {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            ScrollView {
                ProgressView("Translating on device…")
                    .fixedSize(horizontal: false, vertical: true)
                    .padding()
                    .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .translationTask(TranslationSession.Configuration(source: task.pair.from, target: task.pair.to)) { session in
                await run(task, with: session)
            }
        }
        #endif
    }

    #if canImport(Translation)
    @available(iOS 18.0, *)
    @MainActor
    private func run(_ task: Job, with session: TranslationSession) async {
        guard job?.id == task.id, started != task.id else { return }
        started = task.id
        guard current else { job = nil; return }
        let result = await model.translateCaptions(trackID: request.track.id, to: task.pair.to, using: session,
                                                   hideSource: task.hideSource, stillCurrent: {
            job?.id == task.id && path == model.timelinePath
        })
        guard job?.id == task.id else { return }
        job = nil
        if result != nil {
            done()
        } else {
            error = model.message ?? "Translation cancelled. No track was added."
            model.message = nil
        }
    }
    #endif
}
