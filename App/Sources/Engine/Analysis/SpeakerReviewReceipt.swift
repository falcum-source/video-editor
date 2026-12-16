import EditorCore
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Local provenance, never part of an archive. Each active or archived transcript
/// gets just a checksum and one bit per word. No names, text or voice features.
/// Invalid or absent evidence must never turn a guess into a teaching example.
struct SpeakerReviewReceipt: Sendable {
    private let transcript: URL
    private let owner: MediaFileIdentity
    private let recording: URL?
    private let media: MediaFileIdentity?
    private let binding: Data
    private let count: Int
    let file: URL
    private var revision: MediaFileIdentity?

    static func directory(_ project: URL) -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let name = project.lastPathComponent
        let key = UUID(uuidString: name)?.uuidString ?? TransferEncoding.hex(TransferHashing.sha256(Array(project.path.utf8)))
        return support.appendingPathComponent("SpeakerReviews").appendingPathComponent(key)
    }

    private static func digest(_ data: Data) -> Data {
        #if canImport(CryptoKit)
        Data(SHA256.hash(data: data))
        #else
        Data(TransferHashing.sha256(Array(data)))
        #endif
    }

    struct DocumentHash: Sendable {
        fileprivate let bytes: Data
        init(_ data: Data) { bytes = SpeakerReviewReceipt.digest(data) }
    }

    init?(_ url: URL, source: String?, data: Data, count: Int) {
        self.init(url, source: source, hash: DocumentHash(data), count: count)
    }

    init?(_ url: URL, source: String?, hash: DocumentHash, count: Int) {
        guard let stamp = MediaFileIdentity.readOnWorker(url) else { return nil }
        let project = url.deletingLastPathComponent().deletingLastPathComponent()
        let recording: URL?
        if let source, !source.isEmpty, source != ".", source != "..", !source.contains("/") {
            recording = project.appendingPathComponent("Media").appendingPathComponent(source)
        } else { recording = nil }
        self.recording = recording
        let media = recording.flatMap { MediaFileIdentity.readOnWorker($0) }
        self.media = media
        transcript = url
        owner = stamp
        self.count = count
        let directory = Self.directory(project)
        file = directory.appendingPathComponent(url.lastPathComponent + ".review")
        revision = MediaFileIdentity.readOnWorker(file)
        // Includes the exact saved UUID, source filename, route, labels and times.
        // A fresh take or rewritten transcript invalidates even identical words.
        let header = [directory.lastPathComponent, url.lastPathComponent, stamp.renderToken,
                      media?.renderToken ?? "-"].joined(separator: "/")
        binding = Self.digest(Data(header.utf8) + hash.bytes)
    }

    /// A document without a recording is still readable. It must never
    /// establish consent to reuse a voice outside the original sequence.
    func binds(_ source: URL, revision: MediaFileIdentity) -> Bool {
        recording?.standardizedFileURL == source.standardizedFileURL && media == revision
    }

    var currentDocument: Bool {
        MediaFileIdentity.readOnWorker(transcript) == owner && MediaFileIdentity.readOnWorker(file) == revision
    }

    var current: Bool {
        currentDocument && recording.flatMap { MediaFileIdentity.readOnWorker($0) } == media
    }

    private var bytes: Int { (count + 7) / 8 }

    func pending(_ words: [TranscriptWord]) -> Set<Int> {
        let bits: Data?
        if let revision, revision.byteCount == Int64(32 + bytes),
           let payload = try? Data(contentsOf: file), payload.count == 32 + bytes,
           Self.digest(binding + payload.suffix(bytes)) == payload.prefix(32), current {
            bits = payload
        } else { bits = nil }
        return Set(words.indices.filter { i in
            guard words[i].speaker != nil, words[i].speakerCleared != true else { return false }
            guard let bits else { return true }
            return bits[32 + i / 8] & (1 << (i % 8)) != 0
        })
    }

    mutating func save(_ pending: Set<Int>) throws {
        var bits = Data(count: bytes)
        for i in pending where (0..<count).contains(i) { bits[i / 8] |= 1 << (i % 8) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard current else { throw CocoaError(.fileWriteUnknown) }
        try (Self.digest(binding + bits) + bits).write(to: file, options: .atomic)
        revision = MediaFileIdentity.readOnWorker(file)
        guard revision != nil else { throw CocoaError(.fileWriteUnknown) }
    }
}
