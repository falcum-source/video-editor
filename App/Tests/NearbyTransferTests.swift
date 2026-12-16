import EditorCore
import Foundation
import Network
import XCTest
import UIKit
@testable import Editor

/// Run the production handshake, record layer and disk path without local network permission.
final class NearbyTransferTests: XCTestCase {
    private final class Pipe: NearbyStream {
        private let outgoing: AsyncStream<Data>.Continuation
        private var incoming: AsyncStream<Data>.Iterator
        private(set) var checked: [Int64] = []
        func checkingPrefix(_ bytes: Int64) { checked.append(bytes) }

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
        let selection = try NearbyLink.Selection(urls)
        try await link.pair(sending: true) { await codes.check($0) }
        try await link.upload(selection) { _, _ in }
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
        }, progress: { file, sample in
            if drop == .afterFirstChunk, sample.bytes == Int64(TransferPlan.defaultChunkSize) { pipe.close() }
            if drop == .confirmation, file.i == 1 { pipe.close() }
        }, folders: (cache, documents))
    }

    func testProgressUsesFileSizeWhenVerifyingAndAlwaysShowsResumeBoundary() throws {
        let chunk = Int64(TransferPlan.defaultChunkSize)
        let now = ContinuousClock.now
        var meter = NearbyProgress.Meter(size: 5 * chunk, resumedChunks: 3)
        XCTAssertTrue(try XCTUnwrap(meter.sample(0, at: now)).checking)
        let first = try XCTUnwrap(meter.sample(chunk, at: now))
        XCTAssertTrue(first.checking)
        XCTAssertEqual(first.fraction, 0.2)
        XCTAssertNil(meter.sample(2 * chunk, at: now + .milliseconds(20)))
        let resumed = try XCTUnwrap(meter.sample(3 * chunk, at: now + .milliseconds(40)))
        XCTAssertFalse(resumed.checking)
        XCTAssertEqual(resumed.bytes, 3 * chunk)
        XCTAssertEqual(resumed.fraction, 0.6)
        XCTAssertNotNil(meter.sample(4 * chunk, at: now + .milliseconds(140)))
        XCTAssertEqual(meter.sample(5 * chunk, at: now + .milliseconds(141))?.fraction, 1)
        var empty = NearbyProgress.Meter(size: 0, resumedChunks: 0)
        XCTAssertEqual(empty.sample(0), NearbyProgress(bytes: 0, size: 0, checking: false))
    }

    func testVerificationAllowanceCoversEitherFasterPeerWithoutExtendingLaterTraffic() throws {
        var wait = NearbyVerificationDeadline()
        let start = ContinuousClock.Instant.now
        let gib: Int64 = 1 << 30
        wait.checking(0, at: start)
        XCTAssertEqual(wait.seconds(base: 60, at: start), 60)
        // A single 80 GiB resume. At 1 GiB/s we finish in 80 seconds,
        // but a peer reading 100 MiB/s needs 820 seconds. Either can send.
        wait.checking(80 * gib, at: start)
        let fast = start + .seconds(80)
        for base in [60, 300] {
            XCTAssertLessThan(80 + base, 820)
            XCTAssertGreaterThan(80 + wait.seconds(base: base, at: fast), 820)
            XCTAssertEqual(wait.seconds(base: base, at: fast), base + 2480)
            XCTAssertEqual(wait.seconds(base: base, at: start + .seconds(3000)), base)
        }
        wait.received()
        XCTAssertEqual(wait.seconds(base: 60, at: fast), 60)
        XCTAssertEqual(wait.seconds(base: 300, at: fast), 300)
    }

    func testConsecutiveVerifiedFilesShareOneBoundedPeerDeadline() throws {
        var wait = NearbyVerificationDeadline()
        let start = ContinuousClock.Instant.now
        let gib: Int64 = 1 << 30
        wait.checking(10 * gib, at: start)
        wait.checking(20 * gib, at: start + .seconds(100))
        XCTAssertEqual(wait.seconds(base: 60, at: start + .seconds(150)), 60 + 960 - 150)
        // Neither another file nor repeated successful writes can restart the clock.
        wait.checking(1 << 40, at: start + .seconds(200))
        XCTAssertEqual(wait.seconds(base: 300, at: start + .seconds(200)), 300 + 7200 - 200)
        wait.checking(1 << 40, at: start + .seconds(7200))
        XCTAssertEqual(wait.seconds(base: 60, at: start + .seconds(7200)), 60)
        wait.received()
        wait.checking(gib, at: start + .seconds(8200))
        XCTAssertEqual(wait.seconds(base: 60, at: start + .seconds(8200)), 92)
    }

    func testCancelAfterLastAckRetainsShortFinalChunkWithoutPublishing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let documents = root.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = ["empty.wav", "clip.mov"].map { root.appendingPathComponent($0) }
        let source = Data(repeating: 23, count: TransferPlan.defaultChunkSize + 11)
        try Data().write(to: urls[0])
        try source.write(to: urls[1])

        let (sender, receiver) = Pipe.pair()
        let codes = Comparison()
        async let interrupted = receive(receiver, codes, root, drop: .none)
        let upload = Task {
            defer { sender.close() }
            let link = NearbyLink(sender) { XCTFail("A cancelled upload began finalization") }
            try await link.pair(sending: true) { await codes.check($0) }
            try await link.upload(.init(urls)) { file, sample in
                if file.i == 1 && sample.bytes == file.size {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do { try await upload.value; XCTFail("Cancelled upload completed") }
        catch is CancellationError {}
        let premature = try? await interrupted
        XCTAssertNil(premature)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: documents.path).isEmpty)

        let (retry, destination) = Pipe.pair()
        defer { retry.close() }
        let pair = Comparison()
        async let receipt = receive(destination, pair, root, drop: .none)
        let link = NearbyLink(retry)
        try await link.pair(sending: true) { await pair.check($0) }
        var samples: [NearbyProgress] = []
        try await link.upload(.init(urls)) { file, sample in
            if file.i == 1 { samples.append(sample) }
        }
        let saved = try await receipt
        XCTAssertEqual(samples.map(\.bytes), [0, Int64(TransferPlan.defaultChunkSize), Int64(source.count)])
        XCTAssertTrue(samples.allSatisfy(\.checking))
        XCTAssertEqual(samples.map(\.checkedPrefix), [false, false, true])
        XCTAssertEqual(sender.checked, [])
        XCTAssertEqual(receiver.checked, [])
        XCTAssertEqual(retry.checked, [Int64(source.count)])
        XCTAssertEqual(destination.checked, [Int64(source.count)])
        XCTAssertLessThan(retry.sent, 10_000, "The sender retransmitted a verified chunk")
        XCTAssertEqual(try Data(contentsOf: saved.files[1]), source)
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

    func testDuplicateBasenamesKeepDistinctContentAndResumeInTheSameOrder() async throws {
        try await checkDuplicates(["a/clip.mov", "b/CLIP.mov"], expected: ["clip.mov", "CLIP 2.mov"])
    }

    func testUnicodeAliasesResumeWithDistinctReviewedNames() async throws {
        try await checkDuplicates(["a/Café.mov", "b/CAFE\u{0301}.mov"], expected: ["Café.mov", "CAFÉ 2.mov"])
    }

    private func checkDuplicates(_ paths: [String], expected: [String]) async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let documents = root.appendingPathComponent("Documents")
        try manager.createDirectory(at: documents, withIntermediateDirectories: true)
        let urls = paths.map { root.appendingPathComponent($0) }
        let bytes = [Data(repeating: 41, count: TransferPlan.defaultChunkSize + 9), Data([99])]
        for (url, data) in zip(urls, bytes) {
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }

        let (sender, receiver) = Pipe.pair()
        let first = Comparison()
        async let initial: Void = send(sender, first, urls)
        let aborted = try? await receive(receiver, first, root, drop: .afterFirstChunk)
        XCTAssertNil(aborted)
        do { try await initial; XCTFail("Interrupted upload succeeded") } catch {}
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: documents.path).isEmpty)

        let (retry, resumed) = Pipe.pair()
        let second = Comparison()
        async let upload: Void = send(retry, second, urls)
        let receipt = try await receive(resumed, second, root, drop: .none)
        try await upload
        XCTAssertTrue(receipt.confirmed)
        XCTAssertLessThan(retry.sent, 10_000)
        XCTAssertEqual(receipt.files.map(\.lastPathComponent), expected)
        XCTAssertEqual(try receipt.files.map { try Data(contentsOf: $0) }, bytes)
        XCTAssertEqual(receipt.tokens, receipt.files.compactMap { MediaFileIdentity.readOnWorker($0)?.renderToken })
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: documents.path).count, 1)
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

    func testOutgoingBasenamesReserveLaterNamesAndPreserveExtensionsWithinByteLimit() throws {
        let long = String(repeating: "é", count: 98) + ".mov"
        let names = ["Clip.mov", "clip.mov", "Clip 2.mov", long, long, "Untitled", "Untitled"]
        let files = names.enumerated().map {
            TransferFileInfo(i: $0.offset, name: $0.element, size: 1, kind: .video, modified: 0)
        }
        let renamed = try NearbyLink.outgoingFiles(files)
        XCTAssertEqual(renamed.map(\.name), ["Clip.mov", "clip 3.mov", "Clip 2.mov", long,
                                            String(repeating: "é", count: 97) + " 2.mov", "Untitled", "Untitled 2"])
        XCTAssertEqual(try NearbyLink.outgoingFiles(files), renamed)
        let offer = TransferOffer(transfer: UUID().uuidString.lowercased(), files: renamed)
        XCTAssertEqual(try NearbyLink.checkedBatch(offer, supportsBatch: true).plans.count, files.count)
    }

    func testUnsafeOrDuplicateEncryptedOffersNeverReachApprovalOrTouchDisk() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["../clip.mov", "folder\\clip.mov", ".hidden", "CONOUT$.mov", "bad\u{202E}gpj.mov",
                     "CLIP.mov", "clip.mov", "clip.mov.", "clip.mov "] {
            let files = ["clip.mov", name].enumerated().map {
                TransferFileInfo(i: $0.offset, name: $0.element, size: 1, kind: .video, modified: 0)
            }
            let offer = TransferOffer(transfer: UUID().uuidString.lowercased(), files: files)
            let (sender, receiver) = Pipe.pair()
            let codes = Comparison()
            let upload = Task {
                defer { sender.close() }
                let link = NearbyLink(sender)
                try await link.pair(sending: true) { await codes.check($0) }
                try await link.send(.offer(offer))
            }
            defer { receiver.close() }
            let link = NearbyLink(receiver)
            try await link.pair(sending: false) { await codes.check($0) }
            let sentBeforeOffer = receiver.sent
            do {
                _ = try await link.download(accept: { _ in
                    XCTFail("Untrusted name reached the review prompt")
                    throw CancellationError()
                }, progress: { _, _ in }, folders: (root, root))
                XCTFail("Accepted an invalid batch")
            } catch TransferPlan.Failure.invalid {}
            try await upload.value
            XCTAssertEqual(receiver.sent, sentBeforeOffer)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        }
    }

    func testDeclinedRetryDisclosesNoResumeStateAndKeepsTheEarlierPrefix() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = root.appendingPathComponent("Cache")
        let documents = root.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = ["clip.mov", "empty.wav"].map { root.appendingPathComponent($0) }
        let bytes = Data(repeating: 7, count: TransferPlan.defaultChunkSize + 100)
        try bytes.write(to: urls[0])
        try Data().write(to: urls[1])
        let (sender, receiver) = Pipe.pair()
        let first = Comparison()
        async let upload: Void = send(sender, first, urls)
        let interrupted = try? await receive(receiver, first, root, drop: .afterFirstChunk)
        XCTAssertNil(interrupted)
        _ = try? await upload

        let (retry, target) = Pipe.pair()
        let second = Comparison()
        async let offered: Void = send(retry, second, urls)
        let link = NearbyLink(target)
        try await link.pair(sending: false) { await second.check($0) }
        let handshake = target.sent
        do {
            defer { target.close() }
            _ = try await link.download(accept: { _ in throw CancellationError() },
                                        progress: { _, _ in XCTFail("Cannot receive a declined batch") },
                                        folders: (cache, documents))
            XCTFail("Declined offer accepted")
        } catch is CancellationError {}
        let sent: Void? = try? await offered
        XCTAssertNil(sent)
        XCTAssertEqual(target.sent, handshake, "Revealed accepted files or retained chunks")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: documents.path).isEmpty)

        let (again, destination) = Pipe.pair()
        let third = Comparison()
        async let resumed: Void = send(again, third, urls)
        let receipt = try await receive(destination, third, root, drop: .none)
        try await resumed
        XCTAssertEqual(try Data(contentsOf: receipt.files[0]), bytes)
        XCTAssertLessThan(again.sent, 10_000)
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

    func testReplacementDuringPairingStopsBeforeAnyOffer() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let urls = ["first.mov", "second.mov"].map { root.appendingPathComponent($0) }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        for url in urls {
            try Data([1]).write(to: url)
            try manager.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        let selection = try NearbyLink.Selection(urls)
        let (sender, receiver) = Pipe.pair()
        let codes = Comparison()
        let link = NearbyLink(sender)
        let peer = NearbyLink(receiver)
        async let paired: Void = peer.pair(sending: false) { await codes.check($0) }
        try await link.pair(sending: true) { code in
            await codes.check(code)
            try Data([77]).write(to: urls[1], options: .atomic)
            try manager.setAttributes([.modificationDate: date], ofItemAtPath: urls[1].path)
        }
        try await paired
        let handshake = sender.sent
        receiver.close() // No reply even if a regression sends an offer.
        defer { sender.close() }
        do {
            try await link.upload(selection) { _, _ in XCTFail("Started sending a changed selection") }
            XCTFail("A replacement was sent")
        } catch NearbyError.sourceChanged {}
        XCTAssertEqual(sender.sent, handshake)
    }

    func testReplacementDuringApprovalIsNeverSentEvenWithTheSameSizeAndDate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = root.appendingPathComponent("Cache")
        let documents = root.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = ["first.mov", "second.destinova"].map { root.appendingPathComponent($0) }
        try Data([1]).write(to: urls[0])
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        func replace(_ byte: UInt8) throws {
            try Data(repeating: byte, count: 20).write(to: urls[1], options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: urls[1].path)
        }
        try replace(2)
        let (sender, receiver) = Pipe.pair()
        let codes = Comparison()
        async let upload: Void = send(sender, codes, urls)
        let link = NearbyLink(receiver)
        try await link.pair(sending: false) { await codes.check($0) }
        var written = Data()
        do {
            defer { receiver.close() }
            _ = try await link.download(accept: { _ in try replace(3) }, progress: { _, _ in },
                                        writeChunk: { output, data in
                written.append(data)
                try output.write(contentsOf: data)
            }, folders: (cache, documents))
            XCTFail("Published a recording that was never offered")
        } catch TransferPlan.Failure.invalid {}
        do {
            try await upload
            XCTFail("Sent changed media")
        } catch NearbyError.sourceChanged {}
        XCTAssertEqual(written, Data([1]))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: documents.path).isEmpty)
    }

    func testInPlaceWriteAfterFirstChunkCannotSendTheNextChunk() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = root.appendingPathComponent("Cache")
        let documents = root.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("video.mov")
        let size = TransferPlan.defaultChunkSize
        try Data(repeating: 5, count: size + 1).write(to: url)
        let (sender, receiver) = Pipe.pair()
        let codes = Comparison()
        async let upload: Void = send(sender, codes, [url])
        let link = NearbyLink(receiver)
        try await link.pair(sending: false) { await codes.check($0) }
        var written = 0
        do {
            defer { receiver.close() }
            _ = try await link.download(accept: { _ in }, progress: { _, _ in }, writeChunk: { output, data in
                written += data.count
                try output.write(contentsOf: data)
                if written == size {
                    let source = try FileHandle(forWritingTo: url)
                    defer { try? source.close() }
                    try source.seek(toOffset: UInt64(size))
                    try source.write(contentsOf: Data([6]))
                    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)],
                                                          ofItemAtPath: url.path)
                }
            }, folders: (cache, documents))
            XCTFail("Published mixed revisions")
        } catch TransferPlan.Failure.invalid {}
        do {
            try await upload
            XCTFail("Sent changed media")
        } catch NearbyError.sourceChanged {}
        XCTAssertEqual(written, size)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: documents.path).isEmpty)
    }

    func testReplacingStagedFileAfterHashingCannotPublishDifferentBytes() async throws {
        try await checkStagedMutation(replace: true)
    }

    func testEditingStagedFileInPlaceAfterHashingCannotPublishDifferentBytes() async throws {
        try await checkStagedMutation(replace: false)
    }

    private func checkStagedMutation(replace: Bool) async throws {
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
                if replace {
                    try Data([99]).write(to: staged, options: .atomic)
                } else {
                    let handle = try FileHandle(forWritingTo: staged)
                    try handle.write(contentsOf: Data([99]))
                    try handle.close()
                }
            }
            try await link.pair(sending: false) { await codes.check($0) }
            _ = try await link.download(accept: { _ in }, progress: { _, _ in }, folders: (cache, documents))
            XCTFail("Published a replacement that was never verified")
        } catch TransferPlan.Failure.integrity {}
        do { try await upload; XCTFail("Unexpected confirmation") }
        catch NearbyError.unconfirmed {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: documents.path).isEmpty)

        // Never advertise the damaged file to a fresh session. One retry must suffice.
        let (retry, destination) = Pipe.pair()
        let nextCodes = Comparison()
        async let resumed: Void = send(retry, nextCodes, [source])
        defer { destination.close() }
        let link = NearbyLink(destination)
        try await link.pair(sending: false) { await nextCodes.check($0) }
        let saved = try await link.download(accept: { _ in }, progress: { _, sample in
            XCTAssertFalse(sample.checking)
        }, folders: (cache, documents))
        try await resumed
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(saved.files.first)), Data([42]))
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
            try await link.upload(.init(urls)) { _, _ in }
            XCTFail("The final send reported a failure")
        } catch NearbyError.unconfirmed {
            // No safe automatic retry. The other end can already own a verified copy.
        }
        let saved = try await receipt
        XCTAssertEqual(saved.files.count, 2)
        for file in saved.files { XCTAssertEqual(try Data(contentsOf: file), Data([42])) }
    }

    @MainActor
    func testDisconnectStopsPrefixVerificationButPreservesPendingReceipt() throws {
        let transfer = NearbyTransfer(applicationState: { .active })
        transfer.busy = true
        transfer.progress = NearbyProgress(bytes: 10, size: 100, checking: true)
        transfer.disconnected()
        XCTAssertFalse(transfer.busy)
        XCTAssertNil(transfer.progress)
        XCTAssertTrue(transfer.status.contains("resume"))

        transfer.busy = true
        transfer.progress = NearbyProgress(bytes: 100, size: 100, checking: true)
        // Full-prefix rehashing has finished. The final record may already
        // be buffered even if the socket failure reaches us first.
        transfer.disconnected()
        XCTAssertTrue(transfer.busy)
        try transfer.beginFinalization()
        transfer.disconnected()
        XCTAssertTrue(transfer.busy)
        XCTAssertFalse(transfer.status.contains("resume"))
        let file = URL(fileURLWithPath: "/Documents/Received/clip.mov")
        transfer.finishReceiving(.init(files: [file], confirmed: false))
        XCTAssertEqual(transfer.received, [file])
    }

    @MainActor
    func testDisconnectBeforePendingPromptRejectsPairingAndOffer() async throws {
        for kind in [NearbyTransfer.Prompt.Kind.code, .offer] {
            let transfer = NearbyTransfer(applicationState: { .active })
            transfer.busy = true
            // The final record reached the worker, but the network failure
            // reaches the main actor before it can present that record.
            let pending = Task { try await transfer.ask("Review", kind: kind, timeout: .milliseconds(100)) }
            transfer.disconnected()
            XCTAssertFalse(transfer.busy)
            let message = transfer.status
            XCTAssertTrue(message.contains("disconnected"))
            do { try await pending.value; XCTFail("Prompt survived its connection") }
            catch is CancellationError {}
            XCTAssertNil(transfer.question)
            XCTAssertEqual(transfer.status, message)
        }
    }

    @MainActor
    func testDelayedDisconnectPreservesFinalRecordAndBothReceipts() throws {
        let file = URL(fileURLWithPath: "/Documents/Received/empty.mov")
        for sending in [true, false] {
            let transfer = NearbyTransfer(applicationState: { .active })
            transfer.busy = true
            transfer.progress = NearbyProgress(bytes: 0, size: 0, checking: false)
            transfer.disconnected()
            XCTAssertTrue(transfer.busy)
            try transfer.beginFinalization()
            transfer.disconnected()
            XCTAssertTrue(transfer.busy)
            if sending {
                transfer.finishSending(confirmed: false)
            } else {
                transfer.finishReceiving(.init(files: [file], confirmed: false))
            }
            let result = transfer.status
            transfer.disconnected()
            XCTAssertFalse(transfer.busy)
            XCTAssertEqual(transfer.status, result)
            XCTAssertEqual(transfer.received, sending ? [] : [file])
            XCTAssertTrue(result.contains(sending ? "Check the receiving device" : "Saved in Files"))
        }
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
        transfer.progress = NearbyProgress(bytes: 1, size: 2, checking: true)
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

    @MainActor
    func testDismissalKeepsFinalReceiptInOnlyTheOwningWindow() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root)
        let session = AppSession(store: store)
        let other = AppSession(store: store)
        let transfer = session.nearby
        transfer.busy = true
        try transfer.beginFinalization()
        let saving = transfer.status
        transfer.sheetDismissed()
        XCTAssertTrue(transfer.busy)
        XCTAssertEqual(transfer.status, saving)
        // Reopening before the receipt arrives must not start another session.
        session.nearby.browse([])
        XCTAssertTrue(session.nearby === transfer)
        XCTAssertEqual(session.nearby.status, saving)
        let file = root.appendingPathComponent("Received-final/cut.destinova")
        transfer.finishReceiving(.init(files: [file], confirmed: false))
        let result = transfer.status
        transfer.sheetDismissed()
        transfer.stop()
        XCTAssertFalse(session.nearby.busy)
        XCTAssertEqual(session.nearby.status, result)
        XCTAssertTrue(result.contains("Received-final"))
        XCTAssertTrue(result.contains("may not have received"))
        XCTAssertFalse(result.contains(file.lastPathComponent))
        XCTAssertEqual(session.nearby.received, [file])
        XCTAssertTrue(other.nearby.received.isEmpty)
        XCTAssertFalse(other.nearby.status.contains("Received-final"))
    }

    @MainActor
    func testDelayedCancelAndDismissalKeepLostConfirmationWarning() throws {
        let transfer = NearbyTransfer()
        transfer.busy = true
        try transfer.beginFinalization()
        transfer.sheetDismissed()
        transfer.stop()
        XCTAssertTrue(transfer.busy)
        transfer.finishSending(confirmed: false)
        let warning = transfer.status
        transfer.stop()
        transfer.sheetDismissed()
        XCTAssertFalse(transfer.busy)
        XCTAssertTrue(warning.contains("Check the receiving device"))
        XCTAssertEqual(transfer.status, warning)
    }

    @MainActor
    func testDecliningOnlyTheCurrentPromptNeverSuggestsRetry() async throws {
        let transfer = NearbyTransfer(applicationState: { .active })
        var stale = UUID()
        for kind in [NearbyTransfer.Prompt.Kind.code, .offer] {
            transfer.busy = true
            let review = Task { try await transfer.ask("Confirm", kind: kind, timeout: .seconds(3)) }
            while transfer.busy && transfer.question == nil { await Task.yield() }
            let prompt = try XCTUnwrap(transfer.question)
            transfer.decline(stale)
            XCTAssertEqual(transfer.question?.id, prompt.id)
            transfer.decline(prompt.id)
            do {
                try await review.value
                XCTFail("Decline approved a transfer")
            } catch is CancellationError {}
            XCTAssertFalse(transfer.busy)
            XCTAssertNil(transfer.question)
            XCTAssertTrue(transfer.status.contains(kind == .code ? "Pairing declined" : "Offer declined"))
            XCTAssertFalse(transfer.status.contains("resume"))
            stale = prompt.id
        }
    }

    @MainActor
    func testDismissalDuringSelectionCannotRestartDiscoveryOrReplaceAnotherPrompt() async throws {
        let transfer = NearbyTransfer(applicationState: { .active })
        // No file or network access. Cancel before the selection worker gets a turn.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        transfer.browse([file])
        XCTAssertTrue(transfer.busy)
        transfer.sheetDismissed()
        XCTAssertFalse(transfer.busy)
        transfer.busy = true
        let pending = Task { try await transfer.ask("New pairing", kind: .code, timeout: .seconds(3)) }
        while transfer.busy && transfer.question == nil { await Task.yield() }
        let question = try XCTUnwrap(transfer.question)
        XCTAssertEqual(question.text, "New pairing")
        XCTAssertFalse(transfer.isSending)
        transfer.decline(question.id)
        do { try await pending.value; XCTFail("Unexpected approval") }
        catch is CancellationError {}
    }

    @MainActor
    func testDismissingAnOfferExpiresTheApproval() async throws {
        let transfer = NearbyTransfer(applicationState: { .active })
        transfer.busy = true
        let review = Task { try await transfer.ask("Receive cut.destinova?", timeout: .seconds(3)) }
        while transfer.busy && transfer.question == nil { await Task.yield() }
        let old = try XCTUnwrap(transfer.question)
        transfer.sheetDismissed()
        transfer.confirm(old.id)
        do {
            try await review.value
            XCTFail("Dismissal approved the transfer")
        } catch is CancellationError {}
        XCTAssertFalse(transfer.busy)
        XCTAssertNil(transfer.question)
        XCTAssertFalse(transfer.status.contains("cut.destinova"))
    }

    @MainActor
    func testDiscoveryRecoversFromPermissionPromptAndDistinguishesOfflineNetwork() throws {
        let transfer = NearbyTransfer(applicationState: { .active })
        transfer.busy = true
        transfer.discoveryProblem(.dns(-65570), waiting: true)
        XCTAssertTrue(transfer.busy)
        XCTAssertTrue(transfer.needsNetworkAccess)
        transfer.discoveryReady("Choose receiver")
        XCTAssertFalse(transfer.needsNetworkAccess)
        XCTAssertEqual(transfer.status, "Choose receiver")
        transfer.discoveryProblem(.posix(.ENETDOWN), waiting: true)
        XCTAssertFalse(transfer.needsNetworkAccess)
        XCTAssertTrue(transfer.status.contains("Wi-Fi"))
        transfer.discoveryProblem(.dns(-65570), waiting: false)
        XCTAssertTrue(transfer.needsNetworkAccess)
        XCTAssertFalse(transfer.busy)
        XCTAssertNotNil(transfer.beginChoosingFiles())
    }

    @MainActor
    func testOpeningSettingsStopsDiscoveryAndRequiresAnExplicitRetry() throws {
        let center = NotificationCenter()
        var state = UIApplication.State.active
        let transfer = NearbyTransfer(notifications: center, applicationState: { state })
        transfer.busy = true
        transfer.discoveryProblem(.dns(-65570), waiting: true)
        state = .background
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        state = .active
        XCTAssertFalse(transfer.busy)
        XCTAssertFalse(transfer.needsNetworkAccess)
        XCTAssertTrue(transfer.status.contains("Send files or Receive"))
        XCTAssertNotNil(transfer.beginChoosingFiles())
    }

    @MainActor
    func testPickerResultsExpireWhenDismissedReplacedOrBackgrounded() throws {
        let center = NotificationCenter()
        var state = UIApplication.State.active
        let transfer = NearbyTransfer(notifications: center, applicationState: { state })
        let title = transfer.status
        let file = URL(fileURLWithPath: "/private/selected.mov")
        let closed = try XCTUnwrap(transfer.beginChoosingFiles())
        transfer.sheetDismissed()
        transfer.selectedFiles(.success([file]), for: closed)
        XCTAssertFalse(transfer.busy)
        let first = try XCTUnwrap(transfer.beginChoosingFiles())
        let next = try XCTUnwrap(transfer.beginChoosingFiles())
        transfer.selectedFiles(.success([file]), for: first)
        XCTAssertFalse(transfer.busy)
        state = .background
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        state = .active
        transfer.selectedFiles(.success([file]), for: next)
        XCTAssertFalse(transfer.busy)
        XCTAssertEqual(transfer.status, title)
    }

    @MainActor
    func testFailedSelectionIsConsumedOnceAndNeverShowsProviderDetails() throws {
        let center = NotificationCenter()
        let transfer = NearbyTransfer(notifications: center, applicationState: { .inactive })
        let request = try XCTUnwrap(transfer.beginChoosingFiles())
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        let problem = NSError(domain: "provider", code: 42,
                              userInfo: [NSLocalizedDescriptionKey: "Cannot open secret.mov"])
        transfer.selectedFiles(.failure(problem), for: request)
        XCTAssertTrue(transfer.status.contains("Files"))
        XCTAssertFalse(transfer.status.contains("secret"))
        let message = transfer.status
        transfer.selectedFiles(.success([]), for: request)
        XCTAssertEqual(transfer.status, message)
        let again = try XCTUnwrap(transfer.beginChoosingFiles())
        transfer.selectedFiles(.failure(CocoaError(.userCancelled)), for: again)
        XCTAssertEqual(transfer.status, message)
    }
}
