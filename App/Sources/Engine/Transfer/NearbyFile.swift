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
            data.append(part)
        }
        return data
    }

    private func done(_ id: String, _ hashes: Data) -> TransferMessage {
        .done(.init(transfer: id, files: [.init(i: 0, sha256: TransferEncoding.hex(digest(hashes)))]))
    }

    func upload(_ url: URL, progress: (Double) async -> Void) async throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
        guard info.isRegularFile == true, let size = info.fileSize else { throw TransferPlan.Failure.invalid }
        let name = url.lastPathComponent
        let file = TransferFileInfo(i: 0, name: name, size: Int64(size), kind: .init(fileName: name),
                                    modified: Int64((info.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000))
        // Re-selecting the same file should resume. The full digest below catches changed bytes.
        let key = digest(Data("\(name):\(size):\(file.modified)".utf8))
        let id = key.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }.uuidString.lowercased()
        let offer = TransferOffer(transfer: id, files: [file])
        let plan = try TransferPlan(offer)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try await send(.offer(offer))
        guard case .accept(let accept) = try await message(), accept.transfer == id, accept.streams == 1
        else { throw TransferPlan.Failure.invalid }
        let start = try plan.resume(accept.have)
        var hashes = Data()
        for i in 0..<plan.count {
            let chunk = try plan.chunk(i)
            let data = try read(handle, length: chunk.length)
            let hash = digest(data)
            hashes.append(contentsOf: hash)
            if i >= start {
                try await send(.chunk(chunk))
                for offset in stride(from: 0, to: data.count, by: TransferWire.maxRecordBody) {
                    let end = min(data.count, offset + TransferWire.maxRecordBody)
                    try await sendData(Array(data[offset..<end]))
                }
                try await send(.chunkEnd(.init(f: 0, c: i, sha256: TransferEncoding.hex(hash))))
                guard try await message() == .ack(.init(f: 0, c: i)) else { throw TransferPlan.Failure.integrity }
            }
            await progress(Double(i + 1) / Double(plan.count))
        }
        let after = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard after.fileSize == size, after.contentModificationDate == info.contentModificationDate else {
            throw TransferPlan.Failure.integrity
        }
        try await send(done(id, hashes))
        guard try await message() == .complete(.init(transfer: id)) else { throw TransferPlan.Failure.invalid }
    }

    func download(accept: (TransferFileInfo) async throws -> Void, progress: (Double) async -> Void) async throws -> URL {
        guard case .offer(let offer) = try await message() else { throw TransferPlan.Failure.invalid }
        let plan = try TransferPlan(offer)
        try await accept(plan.file)
        let manager = FileManager.default
        let temp = try manager.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Nearby-" + offer.transfer)
        let fd = Darwin.open(temp.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw TransferPlan.Failure.invalid }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        // Only offer complete chunks. Re-read all resumed bytes so a stale cache can never be published.
        let length = try output.seekToEnd()
        let start = min(plan.count, Int(length / UInt64(offer.chunkSize)))
        try output.truncate(atOffset: UInt64(start * offer.chunkSize))
        try output.seek(toOffset: 0)
        let remaining = plan.file.size - Int64(start * offer.chunkSize)
        if let available = try temp.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           Int64(available) < remaining { throw CocoaError(.fileWriteOutOfSpace) }
        let id = offer.transfer
        try await send(.accept(.init(transfer: id, have: try plan.prefix(start))))
        var hashes = Data()
        for i in 0..<plan.count {
            let chunk = try plan.chunk(i)
            if i < start {
                hashes.append(contentsOf: digest(try read(output, length: chunk.length)))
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
                guard try await message() == .chunkEnd(.init(f: 0, c: i, sha256: TransferEncoding.hex(hash)))
                else { throw TransferPlan.Failure.integrity }
                try output.write(contentsOf: data)
                hashes.append(contentsOf: hash)
                try await send(.ack(.init(f: 0, c: i)))
            }
            await progress(Double(i + 1) / Double(plan.count))
        }
        guard try await message() == done(id, hashes) else {
            try output.truncate(atOffset: 0)
            throw TransferPlan.Failure.integrity
        }
        try Task.checkCancellation()
        try output.synchronize()
        let documents = try manager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let folder = documents.appendingPathComponent("Received-" + UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let destination = folder.appendingPathComponent(plan.file.name)
        try manager.moveItem(at: temp, to: destination)
        try await send(.complete(.init(transfer: id)))
        return destination
    }
}
