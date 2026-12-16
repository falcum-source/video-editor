import EditorCore
import SwiftUI

struct ProjectRecoveryCard: View {
    let item: ProjectRecovery
    let recover: () -> Void
    let dismiss: () -> Void
    let delete: (String) -> Void
    @State private var confirming = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var name: String {
        if let name = item.name, !name.isEmpty { return name }
        return "Project \(item.id.uuidString.prefix(8))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(name, systemImage: "exclamationmark.triangle")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
                .accessibilityAddTraits(.isHeader)
            Text(item.health == .missing ? "The project file is missing." : "The project file is damaged.")
            if let version = item.version {
                Text("Latest readable version · \(version.name) · \(version.created.formatted(date: .abbreviated, time: .shortened))")
                    .foregroundStyle(.secondary)
            } else {
                Text("No readable version was found. Import a project archive if you have one.")
                    .foregroundStyle(.secondary)
            }

            let actions = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
            actions {
                if item.canRecover {
                    Button { confirming = true } label: {
                        Text("Recover")
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Color(red: 0.13, green: 0.26, blue: 0.39), in: .rect(cornerRadius: 5))
                    }
                    .accessibilityLabel("Recover \(name)")
                }
                Button(action: dismiss) {
                    Text("Dismiss")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(.white.opacity(0.08), in: .rect(cornerRadius: 5))
                }
                .accessibilityLabel("Dismiss recovery for \(name)")
                .accessibilityHint("Hides this notice until the next launch.")
                if item.health == .damaged {
                    Button(role: .destructive) { delete(name) } label: {
                        Image(systemName: "trash").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("Delete damaged project \(name)")
                }
            }
            .font(.subheadline.weight(.medium))
            .buttonStyle(.plain)
        }
        .font(.footnote)
        .padding(12)
        .frame(maxWidth: 560, alignment: .leading)
        .background(Color(red: 0.137, green: 0.153, blue: 0.196), in: .rect(cornerRadius: 6))
        .alert("Recover \(name)?", isPresented: $confirming, presenting: item.version) { _ in
            Button("Recover and open", action: recover)
            Button("Cancel", role: .cancel) {}
        } message: { version in
            let saved = version.created.formatted(date: .abbreviated, time: .shortened)
            let backup = item.health == .damaged ? " The damaged file will be kept separately." : ""
            Text("Restore “\(version.name)” from \(saved)? Later edits may be missing.\(backup)")
        }
    }

    #if DEBUG
    // Exercise both notices without damaging the demo project or touching the user's library.
    static func previewIfRequested(in session: AppSession) {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("-demo"), arguments.contains("-demoRecovery"), session.recoveries.isEmpty else { return }
        let project = Project(name: "Morning drive")
        let version = ProjectVersion(name: "Auto-save", kind: .automatic, created: Date(),
                                     project: project, byteCount: 0, fingerprint: "")
        session.recoveries = [
            ProjectRecovery(id: project.id, name: project.name, health: .damaged, version: version),
            ProjectRecovery(id: UUID(), name: "Evening", health: .missing, version: nil)
        ]
    }
    #endif
}
