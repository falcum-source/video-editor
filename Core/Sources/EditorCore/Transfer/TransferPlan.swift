import Foundation

/// Version 1 uses one file and one bidirectional stream. Only a contiguous prefix is resumable.
public struct TransferPlan: Sendable {
    public static let defaultChunkSize = 4 << 20
    public static let defaultStreams = 1
    public let file: TransferFileInfo
    public let count: Int

    public enum Failure: Error { case invalid, integrity }

    public init(_ offer: TransferOffer) throws {
        guard UUID(uuidString: offer.transfer)?.uuidString.lowercased() == offer.transfer,
              offer.files.count == 1, let info = offer.files.first, info.i == 0,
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
        return TransferChunk(f: 0, c: index, offset: Int64(offset),
                             length: min(Self.defaultChunkSize, Int(file.size) - offset))
    }

    public func prefix(_ n: Int) throws -> [TransferHave] {
        guard (0...count).contains(n) else { throw Failure.invalid }
        if n == 0 { return [] }
        var bits = [UInt8](repeating: 0, count: (count + 7) / 8)
        for i in 0..<n { bits[i / 8] |= 1 << (i % 8) }
        return [TransferHave(i: 0, chunks: Data(bits).base64EncodedString())]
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
