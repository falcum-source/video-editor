import SwiftUI
import UniformTypeIdentifiers
import Network

struct NearbySheet: View {
    @StateObject private var transfer = NearbyTransfer()
    @State private var choosing = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    Image(systemName: "lock.shield").font(.largeTitle).foregroundStyle(.mint)
                    Text(verbatim: transfer.question?.text ?? transfer.status)
                        .font(transfer.question == nil ? .body : .title3.monospacedDigit().bold())
                        .multilineTextAlignment(.center)
                    if let progress = transfer.progress {
                        ProgressView(value: progress.fraction)
                        HStack {
                            Text("\(progress.bytes.formatted(.byteCount(style: .file))) of \(progress.size.formatted(.byteCount(style: .file)))")
                            Spacer()
                            Text(progress.fraction, format: .percent.precision(.fractionLength(1)).rounded(rule: .down))
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    if transfer.busy {
                        if let question = transfer.question {
                            Button(question.text.hasPrefix("Compare") ? "Codes match" : "Accept") {
                                transfer.confirm(question.id)
                            }
                            .id(question.id)
                            .buttonStyle(.borderedProminent)
                        }
                        ForEach(transfer.peers, id: \.self) { peer in
                            if case .service(let name, _, _, _) = peer {
                                Button(name) { transfer.select(peer) }.buttonStyle(.bordered)
                            }
                        }
                        Button("Cancel", role: .cancel) { transfer.stop() }
                    } else {
                        if !transfer.received.isEmpty {
                            ShareLink(items: transfer.received, preview: { file in
                                SharePreview(file.lastPathComponent, image: Image(systemName: "doc"))
                            }) {
                                Label("Share received files", systemImage: "square.and.arrow.up")
                            }
                        }
                        HStack {
                            Button("Send files") { choosing = true }.buttonStyle(.borderedProminent)
                            Button("Receive") { transfer.receive() }.buttonStyle(.bordered)
                        }
                    }
                }
                .controlSize(.large)
                .padding()
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Nearby transfer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Close") { dismiss() } }
        }
        .presentationDetents([.medium, .large])
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            if case .success(let file) = result { transfer.browse(file) }
        }
        .onDisappear { transfer.stop() }
    }
}
