import Foundation

/// One file in the offer. Only a contiguous prefix is resumable.
public struct TransferPlan: Sendable {
    public static let defaultChunkSize = 4 << 20
    public static let defaultStreams = 1
    public let file: TransferFileInfo
    public let count: Int

    public enum Failure: Error { case invalid, integrity }

    public init(_ offer: TransferOffer) throws {
        guard offer.files.count == 1 else { throw Failure.invalid }
        try self.init(offer, index: 0)
    }

    fileprivate init(_ offer: TransferOffer, index: Int) throws {
        let info = offer.files[index]
        guard UUID(uuidString: offer.transfer)?.uuidString.lowercased() == offer.transfer,
              info.i == index,
              (0...(1 << 40)).contains(info.size), offer.chunkSize == Self.defaultChunkSize,
              offer.streams == 1, !info.name.isEmpty, !info.name.hasPrefix("."),
              info.name.utf8.count <= 200,
              !info.name.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.union(.init(charactersIn: "/\\:*?\"<>|")).contains($0)
              }) else { throw Failure.invalid }
        file = info
        count = (Int(info.size) + Self.defaultChunkSize - 1) / Self.defaultChunkSize
    }

    public func chunk(_ index: Int) throws -> TransferChunk {
        guard (0..<count).contains(index) else { throw Failure.invalid }
        let offset = index * Self.defaultChunkSize
        return TransferChunk(f: file.i, c: index, offset: Int64(offset),
                             length: min(Self.defaultChunkSize, Int(file.size) - offset))
    }

    public func prefix(_ n: Int) throws -> [TransferHave] {
        guard (0...count).contains(n) else { throw Failure.invalid }
        if n == 0 { return [] }
        var bits = [UInt8](repeating: 0, count: (count + 7) / 8)
        for i in 0..<n { bits[i / 8] |= 1 << (i % 8) }
        return [TransferHave(i: file.i, chunks: Data(bits).base64EncodedString())]
    }

    public func resume(_ have: [TransferHave]) throws -> Int {
        if have.isEmpty { return 0 }
        guard have.count == 1, let data = Data(base64Encoded: have[0].chunks),
              data.count == (count + 7) / 8 else { throw Failure.invalid }
        let n = data.reduce(0) { $0 + $1.nonzeroBitCount }
        guard try prefix(n) == have else { throw Failure.invalid }
        return n
    }

    public static func code(hash: [UInt8], sender: [UInt8], receiver: [UInt8]) throws -> String {
        guard hash.count == 32, sender.count == 32, receiver.count == 32 else { throw Failure.invalid }
        let bytes = TransferHashing.sha256(hash + sender + receiver)
        let number = bytes.prefix(4).reduce(UInt32.zero) { ($0 << 8) | UInt32($1) }
        return String(format: "%06u", number % 1_000_000)
    }
}

/// Peers advertising batch1 can transfer several files with one confirmation and a single final commit.
public struct TransferBatch: Sendable {
    public static let feature = "batch1"
    public static let limit = 64
    public let plans: [TransferPlan]
    public let total: Int64

    public init(_ offer: TransferOffer, supportsBatch: Bool) throws {
        guard (1...(supportsBatch ? Self.limit : 1)).contains(offer.files.count) else {
            throw TransferPlan.Failure.invalid
        }
        let items = try offer.files.indices.map { try TransferPlan(offer, index: $0) }
        let bytes = items.reduce(Int64.zero) { $0 + $1.file.size }
        guard bytes <= 1 << 40 else { throw TransferPlan.Failure.invalid }
        var names = Set<String>()
        for item in items {
            let name = item.file.name.uppercased()
            let stem = String(name.prefix { $0 != "." }).trimmingCharacters(in: .whitespaces)
            let reserved = ["CON", "PRN", "AUX", "NUL"].contains(stem)
                || (stem.count == 4 && (stem.hasPrefix("COM") || stem.hasPrefix("LPT"))
                    && "123456789¹²³".contains(stem.last!))
            guard !reserved, !name.hasSuffix("."), !name.hasSuffix(" "), names.insert(name).inserted else {
                throw TransferPlan.Failure.invalid
            }
        }
        plans = items
        total = bytes
    }

    public func resume(_ have: [TransferHave]) throws -> [Int] {
        var starts = [Int](repeating: 0, count: plans.count)
        for entry in have {
            guard plans.indices.contains(entry.i), starts[entry.i] == 0 else { throw TransferPlan.Failure.invalid }
            starts[entry.i] = try plans[entry.i].resume([entry])
        }
        return starts
    }
}
