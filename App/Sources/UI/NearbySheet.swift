import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Network

struct NearbySheet: View {
    @ObservedObject var transfer: NearbyTransfer
    @State private var choosing = false
    @State private var requestID = UUID()
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    private var privacy: some View {
        Label("Files are shared as selected. Originals and project archives can reveal unedited speech, footage and transcripts. Share a rendered video to keep bleeps and blurs.",
              systemImage: "exclamationmark.shield")
            .font(.footnote)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("nearby.privacy")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    Image(systemName: "lock.shield").font(.largeTitle).foregroundStyle(.mint)
                    Text(verbatim: transfer.question?.text ?? transfer.status)
                        .font(transfer.question == nil ? .body : .title3.monospacedDigit().bold())
                        .multilineTextAlignment(.center)
                    if transfer.needsNetworkAccess, let settings = URL(string: UIApplication.openSettingsURLString) {
                        Button("Open Settings") { openURL(settings) }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("nearby.settings")
                    }
                    if let progress = transfer.progress {
                        ProgressView(value: progress.fraction)
                        HStack {
                            Text("\(progress.bytes.formatted(.byteCount(style: .file))) of \(progress.size.formatted(.byteCount(style: .file)))")
                            Spacer()
                            Text(progress.fraction, format: .percent.precision(.fractionLength(1)).rounded(rule: .down))
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        if progress.checkedPrefix {
                            Text("The other device may still be checking saved data. Keep Nearby open on both devices.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if transfer.busy {
                        if let question = transfer.question {
                            VStack(spacing: 14) {
                                if question.kind == .code && transfer.isSending { privacy }
                                Button(question.kind == .code ? "Codes match" : "Accept") {
                                    transfer.confirm(question.id)
                                }
                                .buttonStyle(.borderedProminent)
                                Button(question.kind == .code ? "Codes don’t match" : "Decline", role: .cancel) {
                                    transfer.decline(question.id)
                                }
                            }
                            .id(question.id)
                        }
                        ForEach(transfer.needsNetworkAccess ? [] : transfer.peers, id: \.self) { peer in
                            if case .service(let name, _, _, _) = peer {
                                Button(name) { transfer.select(peer) }.buttonStyle(.bordered)
                            }
                        }
                        if transfer.question == nil {
                            Button("Cancel", role: .cancel) { transfer.stop() }
                        }
                    } else {
                        if let receipt = transfer.receipt, receipt.files.count == receipt.tokens.count {
                            let files = zip(receipt.files, receipt.tokens).map { PublishedFile(url: $0, token: $1) }
                            privacy
                            VerifiedShareButton(files: files) {
                                Label("Share received files", systemImage: "square.and.arrow.up")
                            }
                        }
                        HStack {
                            Button("Send files") {
                                guard let id = transfer.beginChoosingFiles() else { return }
                                requestID = id
                                choosing = true
                            }.buttonStyle(.borderedProminent)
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
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data], allowsMultipleSelection: true) { [requestID] result in
            transfer.selectedFiles(result, for: requestID)
        }
    }
}
