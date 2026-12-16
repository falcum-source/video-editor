import Foundation
import Combine
import Network
import UIKit
import EditorCore

@MainActor
final class NearbyTransfer: ObservableObject {
    @Published var status = "Connect both devices to the same Wi-Fi network."
    @Published var peers: [NWEndpoint] = []
    struct Prompt: Identifiable {
        enum Kind { case code, offer }

        let id = UUID()
        let text: String
        let kind: Kind
    }
    @Published private(set) var question: Prompt?
    @Published var progress: NearbyProgress?
    @Published private(set) var receipt: NearbyLink.Receipt?
    var received: [URL] { receipt?.files ?? [] }
    @Published var busy = false
    @Published private(set) var needsNetworkAccess = false
    private var fileRequest: UUID?
    private var browser: NWBrowser?
    private var listener: NWListener?
    private var link: NWConnection?
    private var files: NearbyLink.Selection?
    var isSending: Bool { files != nil }
    private var count = 0
    private var task: Task<Void, Never>?
    private var answer: CheckedContinuation<Void, Error>?
    private var promptTimeout: Task<Void, Never>?
    private var finalizing = false
    private let queue = DispatchQueue(label: "studio.nearby")

    private let applicationState: @MainActor () -> UIApplication.State
    private var backgroundObserver: AnyCancellable?

    init(notifications: NotificationCenter = .default,
         applicationState: @escaping @MainActor () -> UIApplication.State = { UIApplication.shared.applicationState }) {
        self.applicationState = applicationState
        // UIKit posts this on the main thread. Its app state reflects the most active
        // scene, so hiding one iPad window or opening Control Center is not a stop.
        backgroundObserver = notifications.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                guard let self, self.applicationState() == .background else { return }
                self.fileRequest = nil
                guard self.busy else { return }
                if self.needsNetworkAccess {
                    self.stop("After enabling Local Network, choose Send files or Receive again.")
                    return
                }
                if self.question != nil {
                    self.stop("Confirmation expired in the background. Reconnect and compare a new code.")
                } else {
                    self.stop()
                }
            }
    }

    // Dismissing the sheet ends discovery, prompts and unfinished data transfers.
    // After done, publish the outcome to this window even if its sheet is closed.
    // Keep the connection alive for complete unless Cancel or background stops it.
    func sheetDismissed() {
        fileRequest = nil
        if let question { decline(question.id) }
        else if !finalizing { stop() }
    }

    func stop() {
        // A delayed Cancel must not replace a receipt with a suggestion to retry.
        guard busy else { return }
        // Once done may be in flight, close the socket but keep the task alive to report
        // the actual publication result. Do not start a second session in the meantime.
        if finalizing {
            status = "Checking transfer result…"
            link?.forceCancel()
            link = nil
            return
        }
        stop("Transfer stopped. Choose the same files in the same order to resume.")
    }

    private func stop(_ message: String, drain: Bool = false) {
        finalizing = false
        needsNetworkAccess = false
        fileRequest = nil
        promptTimeout?.cancel()
        promptTimeout = nil
        answer?.resume(throwing: CancellationError())
        answer = nil
        task?.cancel()
        task = nil
        // Let a successful transfer's final confirmation drain before closing TCP.
        if drain { link?.cancel() } else { link?.forceCancel() }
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

    func ask(_ prompt: String, kind: Prompt.Kind = .offer, timeout: Duration = .seconds(240)) async throws {
        try Task.checkCancellation()
        guard busy, !finalizing else { throw CancellationError() }
        try await withCheckedThrowingContinuation { reply in
            question = Prompt(text: prompt, kind: kind)
            answer = reply
            // An orderly peer close may only be observable on the next read. Expire
            // before the peer's five-minute read deadline even if no state update arrives.
            promptTimeout = Task { [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                guard !Task.isCancelled else { return }
                self?.stop("Confirmation timed out. Connect again to continue.")
            }
        }
    }

    // Reject only the visible prompt. Closing the stream is the v1 refusal,
    // before file names or the receiver's resume state can be disclosed.
    func decline(_ id: UUID) {
        guard let question, question.id == id, answer != nil else { return }
        stop(question.kind == .code ? "Pairing declined. No files were shared."
             : "Offer declined. No new files were received.")
    }

    // A delayed tap on the code must never approve the incoming file list.
    func confirm(_ id: UUID) {
        guard question?.id == id, answer != nil, applicationState() != .background else { return }
        promptTimeout?.cancel()
        promptTimeout = nil
        question = nil
        answer?.resume()
        answer = nil
        status = "Waiting for the other device…"
    }

    // The system picker can finish after the owning window leaves Nearby.
    // Accept a selection once, in the session that requested it.
    func beginChoosingFiles() -> UUID? {
        guard !busy, applicationState() != .background else { return nil }
        let id = UUID()
        fileRequest = id
        return id
    }

    func selectedFiles(_ result: Result<[URL], Error>, for request: UUID) {
        guard fileRequest == request else { return }
        fileRequest = nil
        guard !busy, applicationState() != .background else { return }
        switch result {
        case .success(let urls): browse(urls)
        case .failure(let error):
            guard !(error is CancellationError), (error as? CocoaError)?.code != .userCancelled else { return }
            stop("Couldn’t open the selection. Check that the files are available in Files, then try again.")
        }
    }

    func discoveryProblem(_ error: NWError, waiting: Bool) {
        // PolicyDenied and NoAuth from DNS-SD. Waiting can also mean the
        // first-use system prompt is open, so let discovery recover on ready.
        let restricted: Bool
        switch error {
        case .dns(-65570), .dns(-65555), .posix(.EACCES), .posix(.EPERM): restricted = true
        default: restricted = false
        }
        let message = restricted
            ? "Allow Local Network access for Destinova Studio in Settings, then try again."
            : (waiting ? "Waiting for a connection. Check that both devices are on the same Wi-Fi network."
                       : "Couldn’t connect. Check Wi-Fi on both devices, then try again.")
        if waiting { status = message } else { stop(message) }
        needsNetworkAccess = restricted
    }

    func discoveryReady(_ message: String) {
        needsNetworkAccess = false
        status = message
    }

    func browse(_ urls: [URL]) {
        guard !busy, applicationState() != .background else { return }
        guard !urls.isEmpty, urls.count <= TransferBatch.limit else { stop("Choose 1 to 64 files."); return }
        fileRequest = nil
        needsNetworkAccess = false
        receipt = nil
        count = urls.count
        let title = count == 1 ? urls[0].lastPathComponent : "\(count) files"
        busy = true
        status = "Checking selected files…"
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .userInitiated) { try NearbyLink.Selection(urls) }
            do {
                let selection = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled, let self else { return }
                guard self.applicationState() != .background else { self.stop(); return }
                self.files = selection
                self.startBrowsing(title)
            } catch {
                if !Task.isCancelled { self?.stop("A selected file is unavailable. Make it available in Files and choose it again.") }
            }
        }
    }

    private func startBrowsing(_ title: String) {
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
                case .failed(let error): self.discoveryProblem(error, waiting: false)
                case .waiting(let error): self.discoveryProblem(error, waiting: true)
                case .ready: self.discoveryReady("Choose a receiver for \(title). Tap Receive on the other device.")
                default: break
                }
            }
        }
        search.start(queue: queue)
    }

    func receive() {
        guard !busy, applicationState() != .background else { return }
        fileRequest = nil
        needsNetworkAccess = false
        receipt = nil
        do {
            let server = try NWListener(using: NearbyTCP.parameters())
            listener = server
            busy = true
            let name = "Studio " + String(UUID().uuidString.prefix(4))
            server.service = .init(name: name, type: TransferWire.serviceType)
            status = "On the sending device choose \(name)."
            server.newConnectionHandler = { [weak self, weak server] connection in
                Task { @MainActor in
                    guard let self, let server, self.listener === server, !self.needsNetworkAccess else { connection.cancel(); return }
                    self.start(connection)
                }
            }
            server.stateUpdateHandler = { [weak self, weak server] state in
                Task { @MainActor in
                    guard let self, let server, self.listener === server else { return }
                    switch state {
                    case .failed(let error): self.discoveryProblem(error, waiting: false)
                    case .waiting(let error): self.discoveryProblem(error, waiting: true)
                    case .ready: self.discoveryReady("On the sending device choose \(name).")
                    default: break
                    }
                }
            }
            server.start(queue: queue)
        } catch { stop("Couldn’t start receiving. Check Wi-Fi and Local Network access, then try again.") }
    }

    func select(_ endpoint: NWEndpoint) {
        guard !needsNetworkAccess, peers.contains(endpoint), files != nil else { return }
        start(NWConnection(to: endpoint, using: NearbyTCP.parameters()))
    }

    /// While hashing a retained prefix there may be no pending socket operation
    /// to fail for minutes. Stop local reads on a confirmed connection failure.
    /// After finalization starts only the transfer task knows if a copy was saved.
    func disconnected() {
        guard busy, !finalizing else { return }
        // A network change can end the connection after the offer arrives
        // but before its review is presented. Never prompt for a dead link.
        // Both peers report progress (even for empty files) before done.
        if question != nil || progress == nil {
            stop("The other device disconnected. Connect again to continue.")
        } else if let progress, progress.checking, progress.bytes < progress.size {
            stop("Disconnected while checking saved data. Retry the same files in the same order to resume.")
        }
    }

    private func start(_ connection: NWConnection) {
        listener?.cancel()
        listener = nil
        browser?.cancel()
        browser = nil
        peers = []
        status = "Connecting…"
        link = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .failed, .cancelled:
                Task { @MainActor in
                    guard let self, let connection, self.link === connection else { return }
                    self.disconnected()
                }
            default: break
            }
        }
        connection.start(queue: queue)
        let channel = NearbyLink(NearbyTCP(connection)) { @MainActor in try self.beginFinalization() }
        task = Task { [files] in
            do {
                try await channel.pair(sending: files != nil) { code in
                    try await self.ask("Compare this code on both devices\n" + code, kind: .code)
                }
                let update: NearbyLink.Update = { file, sample in
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        let action = sample.checking ? "Verifying ·" : (files == nil ? "Receiving" : "Sending")
                        let title = "\(action) \(file.i + 1) of \(self.count)\n\(file.name)"
                        if self.status != title { self.status = title }
                        self.progress = sample
                    }
                }
                if let files {
                    try await channel.upload(files, progress: update)
                } else {
                    let result = try await channel.download(accept: { batch in
                        try await self.review(batch)
                    }, progress: update)
                    finishReceiving(result)
                    return
                }
                finishSending(confirmed: true)
            } catch NearbyError.unconfirmed {
                if !Task.isCancelled { finishSending(confirmed: false) }
            } catch let error where (error as? CocoaError)?.code == .fileWriteOutOfSpace
                || (error as? POSIXError)?.code == .ENOSPC {
                if !Task.isCancelled { stop("Not enough storage. Free space, then retry the same files in the same order.") }
            } catch NearbyError.sourceChanged {
                if !Task.isCancelled { stop("A file changed or is unavailable. Check the files and select them again.") }
            } catch NearbyError.singleOnly {
                if !Task.isCancelled { stop("This device only accepts one file per transfer.") }
            } catch {
                if !Task.isCancelled { stop("Transfer interrupted. Check file names, storage and connection. Retry with the same files in the same order to resume.") }
            }
        }
    }

    func beginFinalization() throws {
        try Task.checkCancellation()
        finalizing = true
        status = files == nil ? "Saving files…" : "Waiting for final confirmation…"
    }

    func finishSending(confirmed: Bool) {
        stop(confirmed ? "\(count) sent." : "No final confirmation. Check the receiving device before retrying.",
             drain: confirmed)
    }

    func finishReceiving(_ result: NearbyLink.Receipt) {
        receipt = result
        let folder = result.files.first?.deletingLastPathComponent().lastPathComponent
        let location = folder.map { " in Destinova Studio/\($0)" } ?? " under Destinova Studio"
        let warning = result.confirmed ? "" : " The sender may not have received confirmation."
        stop("Saved in Files\(location).\(warning)", drain: result.confirmed)
    }

    private func review(_ batch: TransferBatch) async throws {
        try Task.checkCancellation()
        count = batch.plans.count
        let size = ByteCountFormatter.string(fromByteCount: batch.total, countStyle: .file)
        let names = batch.plans.map { $0.file.name }.joined(separator: "\n")
        try await ask("Receive \(count) \(count == 1 ? "file" : "files") (\(size))?\n\n" + names)
    }
}
