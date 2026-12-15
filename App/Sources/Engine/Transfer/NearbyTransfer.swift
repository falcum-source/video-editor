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
    @Published var received: URL?
    @Published var busy = false
    private var browser: NWBrowser?
    private var listener: NWListener?
    private var link: NWConnection?
    private var file: URL?
    private var task: Task<Void, Never>?
    private var answer: CheckedContinuation<Void, Error>?
    private let queue = DispatchQueue(label: "studio.nearby")

    func stop(_ message: String = "Transfer stopped. Choose the same file to resume.") {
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
        file = nil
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

    func browse(_ url: URL) {
        received = nil
        file = url
        busy = true
        status = "Choose a receiver for \(url.lastPathComponent). Tap Receive on the other device."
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
                case .failed, .waiting: self.stop("Check Local Network access in Settings and try again.")
                default: break
                }
            }
        }
        search.start(queue: queue)
    }

    func receive() {
        received = nil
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
                    case .failed, .waiting: self.stop("Check Local Network access in Settings and try again.")
                    default: break
                    }
                }
            }
            server.start(queue: queue)
        } catch { stop(error.localizedDescription) }
    }

    func select(_ endpoint: NWEndpoint) {
        guard peers.contains(endpoint), file != nil else { return }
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
        let channel = NearbyLink(connection)
        task = Task { [file] in
            do {
                try await channel.pair(sending: file != nil) { code in
                    try await self.ask("Compare this code on both devices\n" + code)
                }
                let update: (Double) async -> Void = { fraction in
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        self.progress = fraction
                        self.status = file == nil ? "Receiving…" : "Sending…"
                    }
                }
                if let file {
                    try await channel.upload(file, progress: update)
                } else {
                    let result = try await channel.download(accept: { info in
                        let size = ByteCountFormatter.string(fromByteCount: info.size, countStyle: .file)
                        try await self.ask("Receive \(info.name) (\(size))?")
                    }, progress: update)
                    try Task.checkCancellation()
                    received = result
                }
                try Task.checkCancellation()
                stop(file == nil ? "Saved in Files under Destinova Studio." : "File sent.")
            } catch {
                if !Task.isCancelled { stop("Transfer interrupted. Check storage and connection, then retry.") }
            }
        }
    }
}
