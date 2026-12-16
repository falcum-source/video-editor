import Foundation
import EditorCore
import CryptoKit
import Darwin

extension NearbyLink {
    private func digest(_ data: Data) -> [UInt8] { Array(SHA256.hash(data: data)) }

    private func read(_ file: FileHandle, length: Int) throws -> Data {
        var data = Data()
        while data.count < length {
            try Task.checkCancellation()
            guard let part = try file.read(upToCount: length - data.count), !part.isEmpty else {
                throw TransferPlan.Failure.integrity
            }
            // FileHandle usually returns the full 4 MiB read in one allocation.
            if part.count == length { return part }
            data.append(part)
        }
        return data
    }

    typealias Update = (TransferFileInfo, NearbyProgress) async -> Void

    fileprivate struct Source: Equatable, Sendable {
        let file: TransferFileInfo
        let identity: MediaFileIdentity
    }

    /// Bind the picker result before discovery. A file provider can replace
    /// a recording while the user chooses a peer or compares pairing codes.
    struct Selection: Sendable {
        fileprivate let urls: [URL]
        fileprivate let sources: [Source]

        init(_ urls: [URL]) throws {
            guard (1...TransferBatch.limit).contains(urls.count) else { throw TransferPlan.Failure.invalid }
            self.urls = urls
            sources = try urls.indices.map {
                try Task.checkCancellation()
                return try NearbyLink.metadata(urls[$0], index: $0)
            }
        }
    }

    private static func metadata(_ url: URL, index: Int) throws -> Source {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var fresh = url
        fresh.removeAllCachedResourceValues()
        let info = try fresh.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
        guard info.isRegularFile == true, let size = info.fileSize,
              let identity = MediaFileIdentity.readOnWorker(url), identity.byteCount == Int64(size)
        else { throw TransferPlan.Failure.invalid }
        let name = url.lastPathComponent
        let file = TransferFileInfo(i: index, name: name, size: Int64(size), kind: .init(fileName: name),
                                    modified: Int64((info.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000))
        return Source(file: file, identity: identity)
    }

    /// Keep one visible basename per review line. Check raw scalars because a combining
    /// mark can turn a leading dot or an extension separator into a different Character.
    static func checkedBatch(_ offer: TransferOffer, supportsBatch: Bool) throws -> TransferBatch {
        let batch = try TransferBatch(offer, supportsBatch: supportsBatch)
        for file in offer.files {
            let name = file.name
            let stem = String(name.unicodeScalars.prefix { $0 != "." })
                .trimmingCharacters(in: .whitespaces).uppercased()
            guard name.utf8.first != 0x2E, name.rangeOfCharacter(from: .newlines) == nil,
                  !["CONIN$", "CONOUT$", "CON", "PRN", "AUX", "NUL"].contains(stem),
                  !(stem.count == 4 && (stem.hasPrefix("COM") || stem.hasPrefix("LPT")) &&
                    stem.last.map { "123456789¹²³".contains($0) } == true)
            else { throw TransferPlan.Failure.invalid }
        }
        return batch
    }

    /// Keep source URLs and identities untouched. Only the reviewed wire name
    /// gets a suffix, stable across retries and never taking another item's name.
    static func outgoingFiles(_ files: [TransferFileInfo]) throws -> [TransferFileInfo] {
        var reserved = Set(files.map { $0.name.uppercased() })
        var seen = Set<String>()
        return try files.map { file in
            if seen.insert(file.name.uppercased()).inserted { return file }
            // Validate before shortening, even if a forbidden character would be trimmed.
            var original = file
            original.i = 0
            _ = try checkedBatch(TransferOffer(transfer: UUID().uuidString.lowercased(), files: [original]),
                                 supportsBatch: false)
            let scalars = file.name.unicodeScalars
            let dot = scalars.lastIndex(of: ".") ?? scalars.endIndex
            let ext = String(scalars[dot...])
            var stem = String(scalars[..<dot])
            var renamed = file
            var n = 2
            repeat {
                let suffix = " \(n)" + ext
                while stem.utf8.count + suffix.utf8.count > 200 && !stem.isEmpty { stem.removeLast() }
                guard !stem.isEmpty else { throw TransferPlan.Failure.invalid }
                renamed.name = stem + suffix
                n += 1
            } while !reserved.insert(renamed.name.uppercased()).inserted
            return renamed
        }
    }

    func upload(_ selection: Selection, progress: Update) async throws {
        let urls = selection.urls
        let sources = selection.sources
        guard supportsBatch || urls.count == 1 else { throw NearbyError.singleOnly }
        // Check the entire selection before disclosing even the first name.
        for i in urls.indices {
            try Task.checkCancellation()
            guard (try? Self.metadata(urls[i], index: i)) == sources[i] else { throw NearbyError.sourceChanged }
        }
        // Local identities never enter the wire manifest or change a retry ID.
        let files = try Self.outgoingFiles(sources.map(\.file))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let key = digest(try encoder.encode(files))
        let id = key.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }.uuidString.lowercased()
        let offer = TransferOffer(transfer: id, files: files)
        let batch = try Self.checkedBatch(offer, supportsBatch: supportsBatch)
        try await send(.offer(offer))
        guard case .accept(let accept) = try await message(), accept.transfer == id, accept.streams == 1
        else { throw TransferPlan.Failure.invalid }
        let starts = try batch.resume(accept.have)
        var results = [TransferFileDigest]()
        for (i, plan) in batch.plans.enumerated() {
            try Task.checkCancellation()
            let hash = try await sendFile(urls[i], source: sources[i], plan: plan, start: starts[i], progress: progress)
            results.append(.init(i: i, sha256: hash))
        }
        try Task.checkCancellation()
        try await beginFinalization()
        do {
            // A write error cannot tell us whether the receiver already installed the batch.
            try await send(.done(.init(transfer: id, files: results)))
            guard try await message() == .complete(.init(transfer: id)) else { throw TransferPlan.Failure.invalid }
        } catch {
            throw NearbyError.unconfirmed
        }
    }

    private func sendFile(_ url: URL, source: Source, plan: TransferPlan, start: Int,
                          progress: Update) async throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // Files can replace the next item while the offer is being reviewed
        // or earlier files are uploading. Never send bytes from its replacement.
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw NearbyError.sourceChanged }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard MediaFileIdentity.readOnWorker(handle) == source.identity else { throw NearbyError.sourceChanged }
        var meter = NearbyProgress.Meter(size: plan.file.size, resumedChunks: start)
        checkingPrefix(meter.retained)
        if let initial = meter.sample(0) { await progress(plan.file, initial) }
        var hashes = SHA256()
        for i in 0..<plan.count {
            let chunk = try plan.chunk(i)
            let data = try read(handle, length: chunk.length)
            guard MediaFileIdentity.readOnWorker(handle) == source.identity else { throw NearbyError.sourceChanged }
            let hash = digest(data)
            hashes.update(data: hash)
            if i >= start {
                try await send(.chunk(chunk))
                for offset in stride(from: 0, to: data.count, by: TransferWire.maxRecordBody) {
                    let end = min(data.count, offset + TransferWire.maxRecordBody)
                    try await sendData(Array(data[offset..<end]))
                }
                try await send(.chunkEnd(.init(f: plan.file.i, c: i, sha256: TransferEncoding.hex(hash))))
                guard try await message() == .ack(.init(f: plan.file.i, c: i)) else { throw TransferPlan.Failure.integrity }
            }
            try Task.checkCancellation()
            if let sample = meter.sample(chunk.offset + Int64(chunk.length)) { await progress(plan.file, sample) }
        }
        try Task.checkCancellation()
        guard (try? Self.metadata(url, index: plan.file.i)) == source else {
            throw NearbyError.sourceChanged
        }
        return TransferEncoding.hex(Array(hashes.finalize()))
    }

    struct Receipt {
        let files: [URL]
        let confirmed: Bool
        var tokens: [String] = []
    }

    typealias WriteChunk = (FileHandle, Data) throws -> Void

    func download(accept: (TransferBatch) async throws -> Void, progress: Update,
                  writeChunk: WriteChunk = { try $0.write(contentsOf: $1) },
                  folders: (cache: URL, documents: URL)? = nil) async throws -> Receipt {
        guard case .offer(let offer) = try await message() else { throw TransferPlan.Failure.invalid }
        let batch = try Self.checkedBatch(offer, supportsBatch: supportsBatch)
        try await accept(batch)
        try Task.checkCancellation()
        let manager = FileManager.default
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // A different manifest must never publish an earlier batch's files.
        let name = "Nearby-" + TransferEncoding.hex(digest(try encoder.encode(offer)))
        let cache = try folders?.cache ?? manager.url(for: .cachesDirectory, in: .userDomainMask,
                                                       appropriateFor: nil, create: true)
        let root = cache.appendingPathComponent(name)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        var outputs = [FileHandle]()
        defer { for output in outputs { try? output.close() } }
        var have = [TransferHave]()
        var remaining = batch.total
        var starts = [Int]()
        for plan in batch.plans {
            try Task.checkCancellation()
            let temp = root.appendingPathComponent(plan.file.name)
            let fd = Darwin.open(temp.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK, 0o600)
            guard fd >= 0 else {
                if errno == ENOSPC { throw CocoaError(.fileWriteOutOfSpace) }
                throw TransferPlan.Failure.invalid
            }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            outputs.append(output)
            let length = try output.seekToEnd()
            let start = length == UInt64(plan.file.size) ? plan.count
                : min(plan.count, Int(length / UInt64(offer.chunkSize)))
            let bytes = min(Int64(start * offer.chunkSize), plan.file.size)
            try output.truncate(atOffset: UInt64(bytes))
            try output.seek(toOffset: 0)
            starts.append(start)
            remaining -= bytes
            have += try plan.prefix(start)
        }
        if let available = try root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           Int64(available) < remaining { throw CocoaError(.fileWriteOutOfSpace) }
        let id = offer.transfer
        try await send(.accept(.init(transfer: id, have: have)))
        var results = [TransferFileDigest]()
        var verified = [MediaFileIdentity]()
        for (index, plan) in batch.plans.enumerated() {
            try Task.checkCancellation()
            let url = root.appendingPathComponent(plan.file.name)
            let (hash, identity) = try await receiveFile(outputs[index], at: url, plan: plan, start: starts[index],
                                                         progress: progress, writeChunk: writeChunk)
            verified.append(identity)
            results.append(.init(i: index, sha256: hash))
        }
        guard try await message() == .done(.init(transfer: id, files: results)) else {
            for output in outputs { try output.truncate(atOffset: 0) }
            throw TransferPlan.Failure.integrity
        }
        let documents = try folders?.documents ?? manager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let folder = documents.appendingPathComponent("Received-" + UUID().uuidString)
        try Task.checkCancellation()
        try await beginFinalization()
        // Cache entries can disappear while a descriptor is open. Only publish the
        // same regular files we hashed, at the promised sizes, with no extra entries.
        let contents = try manager.contentsOfDirectory(atPath: root.path)
        guard Set(contents) == Set(offer.files.map(\.name)) else { throw TransferPlan.Failure.integrity }
        for (file, identity) in zip(offer.files, verified) {
            let url = root.appendingPathComponent(file.name)
            try verifyStaged(url, identity: identity)
            guard identity.byteCount == file.size else { throw TransferPlan.Failure.integrity }
        }
        try manager.moveItem(at: root, to: folder)
        // The entire verified batch is now visible in Files. A lost reply must not prompt a second copy.
        let files = offer.files.map { folder.appendingPathComponent($0.name) }
        let tokens = verified.map(\.renderToken)
        do {
            try await send(.complete(.init(transfer: id)))
            return Receipt(files: files, confirmed: true, tokens: tokens)
        } catch {
            return Receipt(files: files, confirmed: false, tokens: tokens)
        }
    }

    /// A changed cache entry is no longer a verified prefix. Unlink only this
    /// private name (never recursively or through a symlink), so the next attempt
    /// requests its bytes again while retaining the rest of the batch.
    private func verifyStaged(_ url: URL, identity: MediaFileIdentity) throws {
        guard let staged = MediaFileIdentity.readOnWorker(url) else { throw TransferPlan.Failure.integrity }
        guard staged == identity else {
            _ = unlink(url.path)
            throw TransferPlan.Failure.integrity
        }
    }

    private func receiveFile(_ output: FileHandle, at url: URL, plan: TransferPlan, start: Int, progress: Update,
                             writeChunk: WriteChunk) async throws -> (String, MediaFileIdentity) {
        // Bind the hash to the file version, including across peer waits, progress
        // updates, and later files in the batch. Only our own writes may change it.
        guard var identity = MediaFileIdentity.readOnWorker(output) else { throw TransferPlan.Failure.integrity }
        var meter = NearbyProgress.Meter(size: plan.file.size, resumedChunks: start)
        checkingPrefix(meter.retained)
        if let initial = meter.sample(0) { await progress(plan.file, initial) }
        var hashes = SHA256()
        for i in 0..<plan.count {
            let chunk = try plan.chunk(i)
            if i < start {
                hashes.update(data: digest(try read(output, length: chunk.length)))
            } else {
                guard try await message() == .chunk(chunk) else { throw TransferPlan.Failure.invalid }
                var data = Data()
                data.reserveCapacity(chunk.length)
                while data.count < chunk.length {
                    guard case .data(let part) = try await receive(), !part.isEmpty,
                          part.count <= chunk.length - data.count else { throw TransferPlan.Failure.invalid }
                    data.append(contentsOf: part)
                }
                let hash = digest(data)
                guard try await message() == .chunkEnd(.init(f: plan.file.i, c: i, sha256: TransferEncoding.hex(hash)))
                else { throw TransferPlan.Failure.integrity }
                try Task.checkCancellation()
                try verifyStaged(url, identity: identity)
                // ENOSPC can follow a partial write. Keep only the verified prefix,
                // never acknowledge a short write, and preserve the underlying error.
                do {
                    try writeChunk(output, data)
                    guard try output.offset() == UInt64(chunk.offset) + UInt64(chunk.length) else {
                        throw TransferPlan.Failure.integrity
                    }
                } catch {
                    try? output.truncate(atOffset: UInt64(chunk.offset))
                    throw error
                }
                guard let written = MediaFileIdentity.readOnWorker(output) else { throw TransferPlan.Failure.integrity }
                identity = written
                hashes.update(data: hash)
                try await send(.ack(.init(f: plan.file.i, c: i)))
            }
            try Task.checkCancellation()
            if let sample = meter.sample(chunk.offset + Int64(chunk.length)) { await progress(plan.file, sample) }
        }
        try Task.checkCancellation()
        try output.synchronize()
        return (TransferEncoding.hex(Array(hashes.finalize())), identity)
    }
}

enum NearbyError: Error { case singleOnly, unconfirmed, sourceChanged }
