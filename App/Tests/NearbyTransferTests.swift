import EditorCore
import Foundation
import XCTest
import UIKit
@testable import Editor

/// Run the production handshake, record layer and disk path without local network permission.
final class NearbyTransferTests: XCTestCase {
    private final class Pipe: NearbyStream {
        private let outgoing: AsyncStream<Data>.Continuation
        private var incoming: AsyncStream<Data>.Iterator
        var sent = 0
        var failAfterForwarding = false

        init(_ output: AsyncStream<Data>.Continuation, _ input: AsyncStream<Data>) {
            outgoing = output
            incoming = input.makeAsyncIterator()
        }

        static func pair() -> (Pipe, Pipe) {
            let a = AsyncStream<Data>.makeStream()
            let b = AsyncStream<Data>.makeStream()
            return (Pipe(a.continuation, b.stream), Pipe(b.continuation, a.stream))
        }

        func write(_ bytes: Data) async throws {
            // Fragment every header to exercise TCP reassembly.
            guard case .enqueued = outgoing.yield(Data(bytes.prefix(2))),
                  case .enqueued = outgoing.yield(Data(bytes.dropFirst(2))) else { throw CancellationError() }
            sent += bytes.count
            if failAfterForwarding { throw CocoaError(.fileWriteUnknown) }
        }

        func read() async throws -> Data { await incoming.next() ?? Data() }
        func close() { outgoing.finish() }
    }

    private actor Comparison {
        private var code: String?
        func check(_ digits: String) {
            XCTAssertEqual(digits.count, 6)
            if let code { XCTAssertEqual(digits, code) }
            code = digits
        }
    }

    private func send(_ pipe: Pipe, _ codes: Comparison, _ urls: [URL]) async throws {
        defer { pipe.close() }
        let link = NearbyLink(pipe)
        try await link.pair(sending: true) { await codes.check($0) }
        try await link.upload(urls) { _, _ in }
    }

    private enum Drop { case afterFirstChunk, confirmation, none }

    private func receive(_ pipe: Pipe, _ codes: Comparison, _ root: URL, drop: Drop) async throws -> NearbyLink.Receipt {
        defer { pipe.close() }
        let link = NearbyLink(pipe)
        try await link.pair(sending: false) { await codes.check($0) }
        let cache = root.appendingPathComponent("Cache")
        let documents = root.appendingPathComponent("Documents")
        return try await link.download(accept: { batch in
            XCTAssertEqual(batch.plans.count, 2)
        }, progress: { file, bytes in
            if drop == .afterFirstChunk, bytes == Int64(TransferPlan.defaultChunkSize) { pipe.close() }
            if drop == .confirmation, file.i == 1 { pipe.close() }
        }, folders: (cache, documents))
    }

    func testInterruptedBatchResumesBeforePublishingAndReportsLostReceipt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let documents = root.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = ["clip.mov", "empty.wav"].map { root.appendingPathComponent($0) }
        let source = Data(repeating: 42, count: TransferPlan.defaultChunkSize + 65519)
        try source.write(to: urls[0])
        try Data().write(to: urls[1])

        for drop in [Drop.afterFirstChunk, .confirmation, .none] {
            let (sender, receiver) = Pipe.pair()
            let codes = Comparison()
            async let upload: Void = send(sender, codes, urls)
            let receipt = try? await receive(receiver, codes, root, drop: drop)
            var sent = false
            do {
                try await upload
                sent = true
            } catch NearbyError.unconfirmed {
                XCTAssertEqual(drop, .confirmation)
            } catch {
                XCTAssertEqual(drop, .afterFirstChunk)
            }
            let folders = try FileManager.default.contentsOfDirectory(atPath: documents.path)
            switch drop {
            case .afterFirstChunk:
                XCTAssertNil(receipt)
                XCTAssertFalse(sent)
                XCTAssertTrue(folders.isEmpty)
                // Model a torn final write. Only the complete prefix can be advertised on retry.
                let cache = root.appendingPathComponent("Cache")
                let partial = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil).first)
                let handle = try FileHandle(forWritingTo: partial.appendingPathComponent("clip.mov"))
                try handle.truncate(atOffset: UInt64(TransferPlan.defaultChunkSize + 1))
                try handle.close()
            case .confirmation:
                XCTAssertFalse(sent)
                XCTAssertEqual(receipt?.confirmed, false)
                XCTAssertEqual(folders.count, 1)
                XCTAssertGreaterThan(sender.sent, 65519)
                XCTAssertLessThan(sender.sent, 100000, "The complete 4 MiB prefix was sent again")
            case .none:
                XCTAssertTrue(sent)
                XCTAssertEqual(receipt?.confirmed, true)
                XCTAssertEqual(folders.count, 2)
            }
            if let receipt {
                XCTAssertEqual(try Data(contentsOf: receipt.files[0]), source)
                XCTAssertTrue(try Data(contentsOf: receipt.files[1]).isEmpty)
            }
        }
    }

    func testModifiedResumePrefixNeverReachesDocuments() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let documents = root.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = ["clip.mov", "notes.txt"].map { root.appendingPathComponent($0) }
        try Data(repeating: 1, count: TransferPlan.defaultChunkSize + 1).write(to: urls[0])
        try Data([2]).write(to: urls[1])
        for drop in [Drop.afterFirstChunk, .none] {
            let (sender, receiver) = Pipe.pair()
            let codes = Comparison()
            async let upload: Void = send(sender, codes, urls)
            do {
                _ = try await receive(receiver, codes, root, drop: drop)
                XCTFail("Unverified batch reached Documents")
            } catch {
                if drop == .none {
                    guard case TransferPlan.Failure.integrity = error else {
                        return XCTFail("Expected a failed digest check, got \(error)")
                    }
                }
            }
            let sent: Void? = try? await upload
            XCTAssertNil(sent)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: documents.path).isEmpty)
            let cache = root.appendingPathComponent("Cache")
            let partial = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil).first)
            let handle = try FileHandle(forWritingTo: partial.appendingPathComponent("clip.mov"))
            if drop == .afterFirstChunk {
                try handle.write(contentsOf: Data([99]))
            } else {
                XCTAssertEqual(try handle.seekToEnd(), 0)
            }
            try handle.close()
        }
    }

    func testDiskFullRollsBackTornChunkAndResumeSkipsVerifiedPrefix() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = root.appendingPathComponent("Cache")
        let documents = root.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = ["clip.mov", "empty.wav"].map { root.appendingPathComponent($0) }
        let source = Data(repeating: 23, count: TransferPlan.defaultChunkSize + 100)
        try source.write(to: urls[0])
        try Data().write(to: urls[1])

        let (sender, receiver) = Pipe.pair()
        let codes = Comparison()
        async let upload: Void = send(sender, codes, urls)
        do {
            defer { receiver.close() }
            let link = NearbyLink(receiver)
            try await link.pair(sending: false) { await codes.check($0) }
            _ = try await link.download(accept: { _ in }, progress: { _, _ in }, writeChunk: { file, data in
                if data.count == 100 {
                    try file.write(contentsOf: data.prefix(50))
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                try file.write(contentsOf: data)
            }, folders: (cache, documents))
            XCTFail("Published a torn write")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteOutOfSpace)
        }
        let result: Void? = try? await upload
        XCTAssertNil(result)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: documents.path).isEmpty)
        let partial = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil).first)
        let saved = try Data(contentsOf: partial.appendingPathComponent("clip.mov"))
        XCTAssertEqual(saved, source.prefix(TransferPlan.defaultChunkSize))

        let (retry, destination) = Pipe.pair()
        let nextCodes = Comparison()
        async let resumed: Void = send(retry, nextCodes, urls)
        let receipt = try await receive(destination, nextCodes, root, drop: .none)
        try await resumed
        XCTAssertLessThan(retry.sent, 100_000)
        XCTAssertEqual(try Data(contentsOf: receipt.files[0]), source)
    }

    func testReplacingStagedFileAfterHashingCannotPublishDifferentBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = root.appendingPathComponent("Cache")
        let documents = root.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("clip.mov")
        try Data([42]).write(to: source)

        let (sender, receiver) = Pipe.pair()
        let codes = Comparison()
        async let upload: Void = send(sender, codes, [source])
        do {
            defer { receiver.close() }
            let link = NearbyLink(receiver) {
                let files = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
                let staged = try XCTUnwrap(files.first).appendingPathComponent("clip.mov")
                try Data([99]).write(to: staged, options: .atomic)
            }
            try await link.pair(sending: false) { await codes.check($0) }
            _ = try await link.download(accept: { _ in }, progress: { _, _ in }, folders: (cache, documents))
            XCTFail("Published a replacement that was never verified")
        } catch TransferPlan.Failure.integrity {}
        do { try await upload; XCTFail("Unexpected confirmation") }
        catch NearbyError.unconfirmed {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: documents.path).isEmpty)
    }

    func testFinalWriteCanFailAfterReceiverGetsDone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let documents = root.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = ["clip.mov", "notes.txt"].map { root.appendingPathComponent($0) }
        for url in urls { try Data([42]).write(to: url) }

        let (sender, receiver) = Pipe.pair()
        let codes = Comparison()
        async let receipt = receive(receiver, codes, root, drop: .none)
        let link = NearbyLink(sender) { sender.failAfterForwarding = true }
        try await link.pair(sending: true) { await codes.check($0) }
        do {
            try await link.upload(urls) { _, _ in }
            XCTFail("The final send reported a failure")
        } catch NearbyError.unconfirmed {
            // No safe automatic retry. The other end can already own a verified copy.
        }
        let saved = try await receipt
        XCTAssertEqual(saved.files.count, 2)
        for file in saved.files { XCTAssertEqual(try Data(contentsOf: file), Data([42])) }
    }

    @MainActor
    func testStopDuringFinalizationKeepsReceipt() async throws {
        let transfer = NearbyTransfer()
        transfer.busy = true
        try transfer.beginFinalization()
        transfer.stop()
        XCTAssertTrue(transfer.busy)
        XCTAssertFalse(transfer.status.contains("resume"))
        let file = URL(fileURLWithPath: "/Documents/Received/clip.mov")
        transfer.finishReceiving(.init(files: [file], confirmed: false))
        XCTAssertEqual(transfer.received, [file])
        XCTAssertFalse(transfer.busy)
        XCTAssertTrue(transfer.status.contains("Saved in Files"))
    }

    func testReviewRejectsHiddenNamesLineSeparatorsAndWindowsDevices() throws {
        func checked(_ name: String) throws -> TransferBatch {
            let file = TransferFileInfo(i: 0, name: name, size: 1, kind: .video, modified: 0)
            let offer = TransferOffer(transfer: UUID().uuidString.lowercased(), files: [file])
            return try NearbyLink.checkedBatch(offer, supportsBatch: false)
        }
        for name in ["clip\u{2028}other.mov", "clip\u{2029}other.mov", ".\u{0301}hidden",
                     "conin$", "ConOut$.mov", "AUX.\u{0301}mov", "com1.\u{0301}mov"] {
            XCTAssertThrowsError(try checked(name), name)
        }
        for name in ["Concert.mov", "Cafe\u{0301}.mov", "COM10.mov", "CONOUT$2.mov"] {
            XCTAssertEqual(try checked(name).plans.first?.file.name, name)
        }
    }

    @MainActor
    func testCodeConfirmationCannotAlsoAcceptTheFileOffer() async throws {
        let transfer = NearbyTransfer(applicationState: { .active })
        transfer.busy = true
        defer { transfer.stop() }
        let pairing = Task { try await transfer.ask("Compare codes", timeout: .seconds(3)) }
        while transfer.busy && transfer.question == nil { await Task.yield() }
        let first = try XCTUnwrap(transfer.question)
        transfer.confirm(first.id)
        try await pairing.value

        let review = Task { try await transfer.ask("Receive clip.mov?", timeout: .seconds(3)) }
        while transfer.busy && transfer.question == nil { await Task.yield() }
        let second = try XCTUnwrap(transfer.question)
        transfer.confirm(first.id)
        XCTAssertEqual(transfer.question?.id, second.id)
        transfer.confirm(second.id)
        try await review.value
        XCTAssertNil(transfer.question)
    }

    @MainActor
    func testOnlyAppBackgroundExpiresAnUnapprovedOffer() async throws {
        let notifications = NotificationCenter()
        var state = UIApplication.State.active
        let transfer = NearbyTransfer(notifications: notifications, applicationState: { state })
        transfer.busy = true
        defer { transfer.stop() }
        let review = Task { try await transfer.ask("Receive clip.mov?", timeout: .seconds(3)) }
        while transfer.busy && transfer.question == nil { await Task.yield() }
        let offer = try XCTUnwrap(transfer.question)

        // Another scene is still active, then the app is transiently inactive.
        notifications.post(name: UIScene.didEnterBackgroundNotification, object: nil)
        notifications.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        state = .inactive
        notifications.post(name: UIApplication.willResignActiveNotification, object: nil)
        notifications.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(transfer.question?.id, offer.id)
        XCTAssertTrue(transfer.busy)

        state = .background
        notifications.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertNil(transfer.question)
        XCTAssertFalse(transfer.busy)
        state = .active
        transfer.confirm(offer.id)
        do { try await review.value; XCTFail("A backgrounded offer was approved") }
        catch is CancellationError {}
        XCTAssertTrue(transfer.status.contains("expired"))
    }

    @MainActor
    func testBackgroundPreservesRetryOrFinalReceiptDependingOnCommit() throws {
        let notifications = NotificationCenter()
        let transfer = NearbyTransfer(notifications: notifications, applicationState: { .background })
        transfer.busy = true
        transfer.progress = 0.5
        notifications.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertFalse(transfer.busy)
        XCTAssertNil(transfer.progress)
        XCTAssertTrue(transfer.status.contains("resume"))
        transfer.browse([URL(fileURLWithPath: "/tmp/delayed-picker.mov")])
        XCTAssertFalse(transfer.busy)

        transfer.busy = true
        try transfer.beginFinalization()
        notifications.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertTrue(transfer.busy)
        XCTAssertFalse(transfer.status.contains("resume"))
        let file = URL(fileURLWithPath: "/Documents/Received/clip.mov")
        transfer.finishReceiving(.init(files: [file], confirmed: false))
        let message = transfer.status
        notifications.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(transfer.received, [file])
        XCTAssertEqual(transfer.status, message)
        XCTAssertFalse(transfer.busy)
    }

    @MainActor
    func testUnansweredPromptExpiresAndCannotBeConfirmedLater() async throws {
        let transfer = NearbyTransfer()
        transfer.busy = true
        do {
            try await transfer.ask("Accept transfer?", timeout: .milliseconds(5))
            XCTFail("Expired prompt was accepted")
        } catch is CancellationError {}
        XCTAssertFalse(transfer.busy)
        XCTAssertNil(transfer.question)
        let message = transfer.status
        transfer.confirm(UUID())
        XCTAssertEqual(transfer.status, message)
        XCTAssertTrue(message.contains("timed out"))
    }
}
