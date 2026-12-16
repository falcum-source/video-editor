import SwiftUI

/// The recognizer already supplies the supported locales, local preference and
/// translated names. Keep that order within each group and never change consent.
enum CaptionLanguageSearch {
    static func results(in languages: [RecognitionLanguage], query: String, privateOnly: Bool) -> [RecognitionLanguage] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = text.replacingOccurrences(of: "_", with: "-")
        let matches = text.isEmpty ? languages : languages.filter {
            $0.name.localizedStandardContains(text) || $0.id.localizedStandardContains(code)
        }
        guard privateOnly else { return matches }
        return matches.filter(\.onDevice) + matches.filter { !$0.onDevice }
    }
}

struct CaptionLanguagePicker: View {
    let languages: [RecognitionLanguage]
    let selected: String
    let privateOnly: Bool
    let choose: (RecognitionLanguage) -> Void
    let back: () -> Void
    @State private var query = ""
    @FocusState private var searching: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let results = CaptionLanguageSearch.results(in: languages, query: query, privateOnly: privateOnly)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button(action: back) {
                    Image(systemName: "chevron.left").font(.system(size: 17)).frame(width: 46, height: 46).contentShape(Rectangle())
                }
                .accessibilityLabel("Back to auto captions")
                TextField("Find language", text: $query)
                    .focused($searching)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit { searching = false }
                    .accessibilityIdentifier("captions.languageSearch")
                    .frame(minHeight: 46)
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 17)).frame(width: 46, height: 46).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Clear language search")
                    .accessibilityIdentifier("captions.clearLanguageSearch")
                }
                Divider().frame(height: 20)
                Button {
                    searching = false
                    dismiss()
                } label: {
                    Image(systemName: "xmark").font(.system(size: 17))
                        .frame(width: 46, height: 46).contentShape(Rectangle())
                }
                .accessibilityLabel("Close auto captions")
                .keyboardShortcut(.cancelAction)
            }
            .background(Color.white.opacity(0.04))
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    if results.isEmpty {
                        Text(languages.isEmpty ? "No speech languages available." : "No matching languages.")
                            .foregroundStyle(.secondary).padding()
                    }
                    ForEach(results) { option in
                        row(option)
                        Divider()
                    }
                }
                .padding(.horizontal, 14)
            }
            .scrollDismissesKeyboard(.interactively)
            .id(query)
        }
        .accessibilityAction(.escape, back)
    }

    private func row(_ option: RecognitionLanguage) -> some View {
        let locked = privateOnly && !option.onDevice
        let current = option.id == selected
        return Button { choose(option) } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.name).fixedSize(horizontal: false, vertical: true)
                    Text(option.onDevice ? "On device" : "Apple server")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if current { Image(systemName: "checkmark").foregroundStyle(Studio.sky) }
                if locked { Image(systemName: "lock").accessibilityLabel("Unavailable in on-device mode") }
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, 5)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .disabled(locked)
        .accessibilityIdentifier("captions.language.\(option.id)")
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}
