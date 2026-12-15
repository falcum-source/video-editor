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
                    Text(transfer.question ?? transfer.status)
                        .font(transfer.question == nil ? .body : .title3.monospacedDigit().bold())
                        .multilineTextAlignment(.center)
                    if let progress = transfer.progress { ProgressView(value: progress) }
                    if transfer.busy {
                        if let question = transfer.question {
                            Button(question.hasPrefix("Compare") ? "Codes match" : "Receive file") { transfer.confirm() }
                                .buttonStyle(.borderedProminent)
                        }
                        ForEach(transfer.peers, id: \.self) { peer in
                            if case .service(let name, _, _, _) = peer {
                                Button(name) { transfer.select(peer) }.buttonStyle(.bordered)
                            }
                        }
                        Button("Cancel", role: .cancel) { transfer.stop() }
                    } else {
                        if let url = transfer.received { ShareLink(item: url) }
                        HStack {
                            Button("Send file") { choosing = true }.buttonStyle(.borderedProminent)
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
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
            if case .success(let file) = result { transfer.browse(file) }
        }
        .onDisappear { transfer.stop() }
    }
}
