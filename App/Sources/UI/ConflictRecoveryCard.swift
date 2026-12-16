import SwiftUI

struct ConflictRecoveryCard: View {
    let entry: ConflictDrafts.Entry
    let recover: () -> Void
    let discard: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Unsaved timeline", systemImage: "clock.arrow.circlepath")
                .font(.subheadline.bold()).foregroundStyle(.orange)
            Text(verbatim: entry.name ?? "Unreadable draft").bold()
            Text(entry.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
            Text("Recover the edit and matching media as a new project. Relink missing or changed files.")
            HStack {
                Button("Recover a copy", action: recover)
                    .buttonStyle(.borderedProminent)
                    .disabled(entry.name == nil)
                Button("Discard…", role: .destructive, action: discard)
                    .buttonStyle(.bordered)
            }
            .controlSize(.large)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.secondary.opacity(0.1), in: .rect(cornerRadius: 8))
    }
}
