import Foundation
import Combine
import Network
import EditorCore

@MainActor
final class NearbyTransfer: ObservableObject {
    @Published var status = "Connect both devices to the same Wi-Fi network."
    @Published var peers: [NWEndpoint] = []
    @Published var question: String?
    @Published var progress: Double?
    @Published var received: [URL] = []
    @Published var busy = false
    private var browser: NWBrowser?
    private var listener: NWListener?
    private var link: NWConnection?
    private var files: [URL]?
    private var count = 0
    private var task: Task<Void, Never>?
    private var answer: CheckedContinuation<Void, Error>?
    private let queue = DispatchQueue(label: "studio.nearby")

    func stop(_ message: String = "Transfer stopped. Choose the same files in the same order to resume.") {
        answer?.resume(throwing: CancellationError())
        answer = nil
        task?.cancel()
        task = nil
        link?.cancel()
        link = nil
        browser?.cancel()
        browser = nil
        listener?.cancel()
        listener = nil
        peers = []
        question = nil
        progress = nil
        files = nil
        status = message
        busy = false
    }

    private func ask(_ prompt: String) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { reply in
            question = prompt
            answer = reply
        }
    }

    func confirm() {
        question = nil
        answer?.resume()
        answer = nil
        status = "Waiting for the other device…"
    }

    func browse(_ urls: [URL]) {
        guard !urls.isEmpty, urls.count <= TransferBatch.limit else { stop("Choose 1 to 64 files."); return }
        received = []
        files = urls
        count = urls.count
        let title = count == 1 ? urls[0].lastPathComponent : "\(count) files"
        busy = true
        status = "Choose a receiver for \(title). Tap Receive on the other device."
        let search = NWBrowser(for: .bonjour(type: TransferWire.serviceType, domain: nil), using: .tcp)
        browser = search
        search.browseResultsChangedHandler = { [weak self, weak search] results, _ in
            Task { @MainActor in
                guard let self, let search, self.browser === search else { return }
                self.peers = results.map(\.endpoint).sorted { $0.debugDescription < $1.debugDescription }
            }
        }
        search.stateUpdateHandler = { [weak self, weak search] state in
            Task { @MainActor in
                guard let self, let search, self.browser === search else { return }
                switch state {
                case .failed: self.stop("Check Local Network access in Settings and try again.")
                case .waiting: self.status = "Waiting for local network access. Allow Destinova Studio in Settings."
                case .ready: self.status = "Choose a receiver for \(title). Tap Receive on the other device."
                default: break
                }
            }
        }
        search.start(queue: queue)
    }

    func receive() {
        received = []
        do {
            let server = try NWListener(using: .tcp)
            listener = server
            busy = true
            let name = "Studio " + String(UUID().uuidString.prefix(4))
            server.service = .init(name: name, type: TransferWire.serviceType)
            status = "On the sending device choose \(name)."
            server.newConnectionHandler = { [weak self, weak server] connection in
                Task { @MainActor in
                    guard let self, let server, self.listener === server else { connection.cancel(); return }
                    self.start(connection)
                }
            }
            server.stateUpdateHandler = { [weak self, weak server] state in
                Task { @MainActor in
                    guard let self, let server, self.listener === server else { return }
                    switch state {
                    case .failed: self.stop("Check Local Network access in Settings and try again.")
                    case .waiting: self.status = "Waiting for local network access. Allow Destinova Studio in Settings."
                    case .ready: self.status = "On the sending device choose \(name)."
                    default: break
                    }
                }
            }
            server.start(queue: queue)
        } catch { stop(error.localizedDescription) }
    }

    func select(_ endpoint: NWEndpoint) {
        guard peers.contains(endpoint), files != nil else { return }
        start(NWConnection(to: endpoint, using: .tcp))
    }

    private func start(_ connection: NWConnection) {
        listener?.cancel()
        listener = nil
        browser?.cancel()
        browser = nil
        peers = []
        status = "Connecting…"
        link = connection
        connection.start(queue: queue)
        let channel = NearbyLink(NearbyTCP(connection))
        task = Task { [files] in
            do {
                try await channel.pair(sending: files != nil) { code in
                    try await self.ask("Compare this code on both devices\n" + code)
                }
                let update: NearbyLink.Update = { file, bytes in
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        let direction = files == nil ? "Receiving" : "Sending"
                        self.progress = file.size == 0 ? 1 : Double(bytes) / Double(file.size)
                        self.status = "\(direction) \(file.i + 1) of \(self.count)\n\(file.name)"
                    }
                }
                if let files {
                    try await channel.upload(files, progress: update)
                } else {
                    let result = try await channel.download(accept: { batch in
                        try await self.review(batch)
                    }, progress: update)
                    try Task.checkCancellation()
                    received = result.files
                    if !result.confirmed {
                        stop("Saved in Files. The sender may not have received confirmation.")
                        return
                    }
                }
                try Task.checkCancellation()
                stop(files == nil ? "Saved in Files under Destinova Studio." : "\(count) sent.")
            } catch NearbyError.unconfirmed {
                if !Task.isCancelled { stop("No final confirmation. Check the receiving device before retrying.") }
            } catch NearbyError.singleOnly {
                if !Task.isCancelled { stop("This device only accepts one file per transfer.") }
            } catch {
                if !Task.isCancelled { stop("Transfer interrupted. Check file names, storage and connection. Retry with the same files in the same order to resume.") }
            }
        }
    }

    private func review(_ batch: TransferBatch) async throws {
        try Task.checkCancellation()
        count = batch.plans.count
        let size = ByteCountFormatter.string(fromByteCount: batch.total, countStyle: .file)
        let names = batch.plans.map { $0.file.name }.joined(separator: "\n")
        try await ask("Receive \(count) \(count == 1 ? "file" : "files") (\(size))?\n\n" + names)
    }
}
