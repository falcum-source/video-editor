import AVFoundation
import Combine
import EditorCore
import Foundation

/// Keep the recognition route with the words in one atomic file. Older readers ignore
/// this optional key. A transcript without a recorded route keeps automatic selection.
struct StoredTranscript: Codable, Sendable {
    /// Active transcripts have exactly one UUID filename. A neighbouring
    /// backup or rejected edit is never a second source of microphone choices.
    static func fileID(_ name: String) -> UUID? {
        guard name.lowercased().hasSuffix(".json") else { return nil }
        return UUID(uuidString: String(name.dropLast(5)))
    }

    let value: Transcript
    let streams: [Int]?
    let confirmed: Bool
    let source: String?
    private enum Keys: String, CodingKey { case sourceAudioStreams, microphoneChoiceConfirmed, sourceMediaFile }

    init(_ value: Transcript, streams: [Int]?, confirmed: Bool, source: String? = nil) throws {
        if let streams, streams.isEmpty || streams.contains(where: { $0 < 0 }) || Set(streams).count != streams.count {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.value = value
        self.source = source
        self.streams = streams?.sorted()
        self.confirmed = confirmed && streams != nil
    }

    init(from decoder: Decoder) throws {
        let value = try Transcript(from: decoder)
        guard value.format <= Transcript.currentFormat else { throw CocoaError(.fileReadCorruptFile) }
        let container = try decoder.container(keyedBy: Keys.self)
        try self.init(value, streams: container.decodeIfPresent([Int].self, forKey: .sourceAudioStreams),
                      confirmed: container.decodeIfPresent(Bool.self, forKey: .microphoneChoiceConfirmed) ?? false,
                      source: container.decodeIfPresent(String.self, forKey: .sourceMediaFile))
    }

    func encode(to encoder: Encoder) throws {
        try value.encode(to: encoder)
        var container = encoder.container(keyedBy: Keys.self)
        try container.encodeIfPresent(source, forKey: .sourceMediaFile)
        try container.encodeIfPresent(streams, forKey: .sourceAudioStreams)
        if confirmed { try container.encode(true, forKey: .microphoneChoiceConfirmed) }
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}

/// The project's transcripts, one file per media item in the project's "Transcripts" folder (beside the project,
/// not in it: they are large and nothing in them is undone). Used from the main thread; observe it to redraw the
/// transcript when one arrives.
final class TranscriptStore: ObservableObject {
    let folder: URL
    /// By media id.
    @Published private(set) var all: [UUID: Transcript] = [:] {
        didSet { cachedCaptionNames = nil; cachedTimelineNames = nil }
    }

    // Caption words retain only a number. One recording's name cannot safely
    // describe another recording's unnamed words with the same number.
    // Cache the scan so the caption picker never repeats it on playback ticks.
    private var cachedCaptionNames: [Int: String]?
    var captionSpeakerNames: [Int: String] {
        if let cachedCaptionNames { return cachedCaptionNames }
        let names = Self.resolveNames(all)
        cachedCaptionNames = names
        return names
    }

    private static func resolveNames(_ files: [UUID: Transcript]) -> [Int: String] {
        var names: [Int: String] = [:], conflicts = Set<Int>()
        for transcript in files.values {
            var named = Set<Int>()
            for (index, value) in transcript.speakers.prefix(64).enumerated() {
                let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
                let fallback = "Speaker \(index + 1)"
                guard !name.isEmpty else { continue }
                if name == fallback {
                    // A placeholder used only for padding has no owner.
                    if names[index] == nil { names[index] = fallback }
                    continue
                }
                named.insert(index)
                if let known = names[index], known != fallback && known != name { conflicts.insert(index) }
                names[index] = name
            }
            for word in transcript.words {
                if let index = word.speaker, (0..<64).contains(index), !named.contains(index) {
                    conflicts.insert(index)
                }
            }
        }
        for index in conflicts { names[index] = "Speaker \(index + 1)" }
        return names
    }

    // A cut, nested focus or Undo can change the owners without a transcript edit.
    // Keep one copy-on-write snapshot so the picker needn't remap every playback tick.
    private var cachedTimelineNames: (project: Project, track: UUID?, names: [Int: String])?

    // Use the same accepted UUID spellings for import, initial preview and
    // disclosure. Two conflicting files for one ID cannot establish a name.
    static func captionFiles(in folder: URL) throws -> [UUID: URL] {
        var result: [UUID: URL] = [:]
        for entry in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            guard let id = StoredTranscript.fileID(entry.lastPathComponent) else { continue }
            guard result[id] == nil else { throw CocoaError(.fileReadCorruptFile) }
            result[id] = entry
        }
        return result
    }

    // A copy-on-write snapshot for a subtitle worker. No observable store or
    // mutable editor state crosses the task boundary.
    struct CaptionSources: Sendable {
        let folder: URL
        let all: [UUID: Transcript]
        let sources: [UUID: String]
        let routes: [UUID: [Int]]
        let confirmed: Set<UUID>
        let reviews: [UUID: SpeakerReviewReceipt]

        func names(in project: Project, track: UUID, range: ExportRange) -> [Int: String] {
            guard !all.isEmpty, let window = range.resolve(in: project) else { return [:] }
            let passages = CaptionTranscript.passages(in: project)
            let names = TranscriptStore.timelineNames(in: project, track: track, window: window, all: all,
                                                      passages: passages)
            guard !names.isEmpty, !Task.isCancelled else { return [:] }
            do {
                let files = try TranscriptStore.captionFiles(in: folder)
                var ids = Set(passages.map { $0.first.mediaID })
                if TranscriptStore.usesDetachedNames(in: project, all: all) {
                    // A second window can also add a conflicting standalone dictionary.
                    let saved = Set(files.keys)
                    guard saved == Set(all.keys) else { return [:] }
                    ids.formUnion(saved)
                }
                for id in ids {
                    try Task.checkCancellation()
                    guard let url = files[id] else {
                        if all[id] != nil { return [:] }
                        continue
                    }
                    if let review = reviews[id] {
                        // Exact file and recording stamps for the loaded words.
                        // Avoid decoding the podcast a second time on export.
                        guard review.current else { return [:] }
                        continue
                    }
                    _ = try TranscriptStore.checkedOriginal(at: url, expected: all[id], source: sources[id],
                                                           streams: routes[id], confirmed: confirmed.contains(id))
                }
                return names
            } catch { return [:] }
        }
    }

    var captionSources: CaptionSources {
        CaptionSources(folder: folder, all: all, sources: sources, routes: routes, confirmed: confirmed, reviews: reviews)
    }

    func captionSpeakerNames(in project: Project, track: UUID? = nil) -> [Int: String] {
        if let cached = cachedTimelineNames, cached.track == track, cached.project == project { return cached.names }
        let names = Self.timelineNames(in: project, track: track, window: nil, all: all)
        if !Task.isCancelled { cachedTimelineNames = (project, track, names) }
        return names
    }

    private static func usesDetachedNames(in project: Project, all: [UUID: Transcript]) -> Bool {
        all.values.allSatisfy { $0.words.isEmpty } && project.media.allSatisfy { all[$0.id] == nil }
    }

    private static func timelineNames(in project: Project, track: UUID?,
                                      window: TimeRange?, all: [UUID: Transcript],
                                      passages: [CaptionTranscript.Passage]? = nil) -> [Int: String] {
        // Standalone titles can have a name dictionary without any recording.
        if all.isEmpty { return [:] }
        if usesDetachedNames(in: project, all: all) {
            return resolveNames(all)
        }
        let rate = project.settings.frameRate
        var sources: [UUID: Transcript] = [:], owners = Set<Int>(), starts: [Int64: Int] = [:]
        let nested = Set(project.media.lazy.filter { $0.kind == .sequence }.map(\.id))
        for passage in passages ?? CaptionTranscript.passages(in: project) {
            if Task.isCancelled { return [:] }
            let id = passage.first.mediaID
            guard let file = all[id], !nested.contains(id) else { continue }
            let words = passage.words(file)
            if !words.isEmpty { sources[id] = file }
            for word in words {
                let speaker = word.speaker ?? -1
                if (0..<64).contains(speaker) { owners.insert(speaker) }
                // Simultaneous conflicting or unidentified speech has no safe name.
                let frame = rate.frameIndex(at: word.start)
                starts[frame] = (starts[frame] ?? speaker) == speaker ? speaker : -1
            }
        }
        var names = Self.resolveNames(sources).filter { owners.contains($0.key) }
        guard let track else { return names }
        guard let captions = project.track(track) else { return [:] }
        // Title words keep only an integer, including after their source has
        // been relinked or corrected. Require evidence for every occurrence
        // before naming that number. Allow frame snapping and spelling edits.
        for clip in captions.clips where clip.graphic == nil && clip.isEnabled {
            if Task.isCancelled { return [:] }
            if let window, clip.start >= window.end || clip.end <= window.start { continue }
            guard let title = clip.title else { continue }
            // Split and trim retain the original title words on both sides.
            // Hidden onsets must not masquerade as speech at the cut. Each
            // number still needs independent evidence inside this copy.
            var used = Set<Int>(), visible = Set<Int>()
            for word in title.words {
                guard let id = word.speaker, names[id] != nil else { continue }
                used.insert(id)
                let time = clip.timelineTime(atSource: word.start)
                guard time >= clip.start && time < clip.end else { continue }
                visible.insert(id)
                let frame = rate.frameIndex(at: time)
                if let exact = starts[frame] {
                    if exact != id { names[id] = nil }
                } else {
                    let before = starts[frame - 1], after = starts[frame + 1]
                    if (before ?? after) != id || (after ?? before) != id { names[id] = nil }
                }
            }
            for id in used.subtracting(visible) { names[id] = nil }
        }
        return names
    }

    private var routes: [UUID: [Int]] = [:]
    // Automatic recognition may listen to the entire mix. Only an explicit user choice
    // can override the normal voice-only rule when applying an audio replacement.
    private var confirmed: Set<UUID> = []
    var confirmedMicrophones: [UUID: [Int]] { routes.filter { confirmed.contains($0.key) } }
    func sourceStreams(_ id: UUID) -> [Int]? { routes[id] }

    /// Used only after checkForAudition verifies the current disk state.
    /// The planner requires a labelled word. Missing or invalid receipts
    /// make all such labels unconfirmed, even after a cold reopen.
    func reviewedNestedSource(_ id: UUID, url: URL, revision: MediaFileIdentity, route: [Int]) -> Bool {
        guard sources[id] == url.lastPathComponent, routes[id] == route,
              inferredSpeakerWords[id]?.isEmpty != false, let review = reviews[id] else { return false }
        return review.binds(url, revision: revision)
    }

    // Unverified includes older/imported labels without local review history.
    private var reviews: [UUID: SpeakerReviewReceipt] = [:]
    @Published private(set) var inferredSpeakerWords: [UUID: Set<Int>] = [:] {
        didSet { reviewRevision = UUID() }
    }
    private var reviewRevision = UUID()
    @Published var isolatedSpeakers: [UUID: [Int: IsolatedSpeaker]] = [:] {
        didSet { reviewRevision = UUID() }
    }

    /// Saving a name changes no group membership. Keep the other offers
    /// from this same scan available, including the opposite stereo side.
    func nameIsolatedSpeaker(_ offer: IsolatedSpeaker, name: String) throws {
        let id = offer.mediaID, speaker = offer.speaker
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, isolatedSpeakers[id]?[speaker]?.id == offer.id,
              routes[id] == offer.route.map(\.index), var file = all[id],
              file.speakers.indices.contains(speaker), file.speakers[speaker] == "Speaker \(speaker + 1)",
              let guesses = inferredSpeakerWords[id],
              file.words.indices.allSatisfy({ file.words[$0].speaker != speaker || guesses.contains($0) })
        else { throw StaleTranscript() }
        var others = isolatedSpeakers
        others[id]?[speaker] = nil
        file.speakers[speaker] = cleaned
        try save(file)
        isolatedSpeakers = others
    }

    /// Confirmation changes only this device's evidence for future scans. Never
    /// rewrite the transcript or its microphone choices to toggle this flag.
    struct Confirmation {
        fileprivate let revision: UUID
        fileprivate let mediaID: UUID
        fileprivate let words: Set<Int>
        fileprivate let offer: IsolatedSpeaker?
    }

    func confirmSpeaker(_ speaker: Int, in id: UUID, words: Set<Int>) -> Confirmation? {
        guard (0..<64).contains(speaker), !words.isEmpty, let file = all[id],
              var pending = inferredSpeakerWords[id], words.isSubset(of: pending),
              words.allSatisfy({ Guess(file, at: $0)?.speaker == speaker }) else { return nil }
        pending.subtract(words)
        do { try saveReview(id, pending: pending) } catch { return nil }
        inferredSpeakerWords[id] = pending.isEmpty ? nil : pending
        let offer = isolatedSpeakers[id]?[speaker]
        if offer != nil { isolatedSpeakers[id]?[speaker] = nil }
        return Confirmation(revision: reviewRevision, mediaID: id, words: words, offer: offer)
    }

    /// Any newer review, transcript save or recording swap invalidates this token.
    func undoConfirmation(_ confirmation: Confirmation) -> Bool {
        guard reviewRevision == confirmation.revision else { return false }
        let pending = (inferredSpeakerWords[confirmation.mediaID] ?? []).union(confirmation.words)
        do { try saveReview(confirmation.mediaID, pending: pending) } catch { return false }
        inferredSpeakerWords[confirmation.mediaID] = pending
        if let offer = confirmation.offer {
            isolatedSpeakers[offer.mediaID, default: [:]][offer.speaker] = offer
        }
        return true
    }

    private struct Guess: Equatable {
        let range: TimeRange
        let speaker: Int

        init?(_ file: Transcript?, at index: Int) {
            guard let file, file.words.indices.contains(index), let id = file.words[index].speaker,
                  file.words[index].speakerCleared != true else { return nil }
            range = file.words[index].range
            speaker = id
        }
    }
    private func saveReview(_ id: UUID, pending: Set<Int>) throws {
        guard var review = reviews[id] else { throw StaleTranscript() }
        try review.save(pending)
        reviews[id] = review
    }

    private static func labelled(_ value: Transcript) -> Set<Int> {
        Set(value.words.indices.filter { Guess(value, at: $0) != nil })
    }

    /// A transcript is still usable if the private receipt is missing or
    /// damaged. Never use such words as confirmed training or audition examples.
    private func bindReview(_ value: Transcript, source: String?, data: Data = Data(),
                            hash: SpeakerReviewReceipt.DocumentHash? = nil) {
        let id = value.mediaID
        guard value.words.contains(where: { $0.speaker != nil }) else {
            reviews[id] = nil
            inferredSpeakerWords[id] = nil
            return
        }
        let review = SpeakerReviewReceipt(file(id), source: source, hash: hash ?? .init(data), count: value.words.count)
        reviews[id] = review
        do { try saveReview(id, pending: inferredSpeakerWords[id] ?? []) }
        catch { inferredSpeakerWords[id] = Self.labelled(value) }
    }

    /// Call only after the disk write succeeds. Editing text or renaming a
    /// person leaves the assignment alone. Explicitly picking even the same
    /// number confirms the selected words, not every word with that number.
    private func updateGuesses(_ file: Transcript, streams: [Int]?, inferred: Bool,
                               edited: Set<Int> = []) {
        let id = file.mediaID, old = all[id]
        if isolatedSpeakers[id] != nil { isolatedSpeakers[id] = nil }
        let prior = inferredSpeakerWords[id] ?? []
        var kept: Set<Int> = []
        for i in file.words.indices where !edited.contains(i) {
            guard let guess = Guess(file, at: i) else { continue }
            if let old {
                // A timing change, shifted word or different microphone cannot
                // establish provenance. A rename or spelling fix can retain it.
                if streams != routes[id] || prior.contains(i) || Guess(old, at: i) != guess { kept.insert(i) }
            } else if inferred { kept.insert(i) }
        }
        inferredSpeakerWords[id] = kept.isEmpty ? nil : kept
    }

    private var sources: [UUID: String] = [:]
    // Local to the editable project. Portable archives use the actual filename
    // saved in StoredTranscript and never need the optimiser's history.
    private var originals: [String: String] = [:]
    private var sourceMap: URL {
        folder.deletingLastPathComponent().appendingPathComponent(".optimized-audio-sources.json")
    }

    /// Read-only work for opening from the projects list. No source switching,
    /// backup cleanup or receipt writes before the editor owns the project.
    struct Preparation: Sendable {
        fileprivate struct File: Sendable {
            let owner: MediaFileIdentity
            let record: StoredTranscript?
            let hash: SpeakerReviewReceipt.DocumentHash?
            let review: SpeakerReviewReceipt?
            let pending: Set<Int>?

            init(_ url: URL, id: UUID, owner: MediaFileIdentity, cached: File? = nil) {
                if let cached, cached.owner == owner, cached.review?.current != false {
                    self = cached
                    return
                }
                self.owner = owner
                if let cached, cached.owner == owner {
                    // A confirmation changed but the transcript did not.
                    record = cached.record
                    hash = cached.hash
                } else if let data = try? Data(contentsOf: url),
                          let stored = try? JSONDecoder().decode(StoredTranscript.self, from: data),
                          stored.value.mediaID == id {
                    record = stored
                    hash = stored.value.words.contains(where: { $0.speaker != nil }) ? .init(data) : nil
                } else {
                    record = nil
                    hash = nil
                }
                if let hash, let stored = record {
                    let words = stored.value.words
                    let receipt = SpeakerReviewReceipt(url, source: stored.source, hash: hash, count: words.count)
                    review = receipt
                    let guesses = receipt?.pending(words) ?? TranscriptStore.labelled(stored.value)
                    pending = guesses.isEmpty ? nil : guesses
                } else {
                    review = nil
                    pending = nil
                }
            }
        }

        fileprivate var files: [URL: File] = [:]
    }

    // Limit simultaneous decoders across scenes and cancelled retries. An
    // in-progress JSONDecoder cannot stop until its current file is finished.
    private actor Reader {
        func read(_ folder: URL) throws -> Preparation {
            try Task.checkCancellation()
            var result = Preparation()
            for file in TranscriptStore.transcriptFiles(folder) {
                try Task.checkCancellation()
                guard let id = StoredTranscript.fileID(file.lastPathComponent),
                      let owner = MediaFileIdentity.readOnWorker(file) else { continue }
                result.files[file] = Preparation.File(file, id: id, owner: owner)
            }
            try Task.checkCancellation()
            return result
        }
    }

    private static let reader = Reader()

    static func prepare(folder: URL) async throws -> Preparation {
        try await reader.read(folder)
    }

    private static func transcriptFiles(_ folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    }

    init(folder: URL, media: [MediaItem] = [], prepared: Preparation? = nil) {
        self.folder = folder
        if let data = try? Data(contentsOf: sourceMap),
           let saved = try? JSONDecoder().decode([String: String].self, from: data) { originals = saved }
        var found: [UUID: Transcript] = [:]
        // Re-enumerate and recheck identities. Another window can edit the
        // transcript, confirm a speaker or relink media while decoding.
        for file in Self.transcriptFiles(folder) {
            guard let id = StoredTranscript.fileID(file.lastPathComponent),
                  let owner = MediaFileIdentity.readOnWorker(file) else { continue }
            let opened = Preparation.File(file, id: id, owner: owner, cached: prepared?.files[file])
            guard let record = opened.record, MediaFileIdentity.readOnWorker(file) == owner else { continue }
            // A legacy lowercase UUID is valid. Prefer the canonical entry
            // deterministically if the volume supports both spellings.
            if found[id] != nil, file.lastPathComponent != id.uuidString + ".json" { continue }
            existingFiles[id] = file
            confirmed.remove(id)
            found[record.value.mediaID] = record.value
            reviews[id] = opened.review
            inferredSpeakerWords[id] = opened.pending
            sources[record.value.mediaID] = record.source
            routes[record.value.mediaID] = record.streams
            if record.confirmed { confirmed.insert(record.value.mediaID) }
        }
        all = found
        // A transcript switch can reach disk before the delayed project save.
        // Reconcile only the live editor, never an export snapshot.
        let backups = media.isEmpty ? [] : backupFiles()
        var changes: [Switch] = []
        for item in media {
            let id = item.id
            if sources[id] == nil { sources[id] = item.fileName }
            guard sources[id] != item.fileName ||
                    (!backups.isEmpty && all[id] == nil && backups.contains(backupName(id, item.fileName))) else { continue }
            changes.append((id, all[id] == nil ? nil : sources[id], item.fileName))
        }
        do { try switchSources(changes) } catch {
            // Never expose a different recording's words if recovery failed.
            for change in changes {
                all[change.id] = nil
                reviews[change.id] = nil
                inferredSpeakerWords[change.id] = nil
                routes[change.id] = nil
                confirmed.remove(change.id)
            }
        }
    }

    func transcript(_ mediaID: UUID) -> Transcript? { all[mediaID] }

    /// New imports were not present when the store opened. Remember their file
    /// before saving words so Undo followed by Redo can recognize the recording.
    /// Only relink and version restoration may change an existing binding.
    func rememberAddedMedia(_ media: [MediaItem]) {
        for item in media where item.hasFile && sources[item.id] == nil {
            sources[item.id] = item.fileName
        }
    }

    private var existingFiles: [UUID: URL] = [:]
    private func file(_ mediaID: UUID) -> URL {
        existingFiles[mediaID] ?? folder.appendingPathComponent(mediaID.uuidString + ".json")
    }

    /// Keeps a transcript (replacing the one the file had).
    func save(_ transcript: Transcript, streams: [Int]? = nil) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let route = streams?.sorted() ?? routes[transcript.mediaID]
        let keep = confirmed.contains(transcript.mediaID) && route == routes[transcript.mediaID]
        let record = try StoredTranscript(transcript, streams: route, confirmed: keep, source: sources[transcript.mediaID])
        let data = try record.encoded()
        try checkCurrent([transcript.mediaID])
        try data.write(to: file(transcript.mediaID), options: .atomic)
        updateGuesses(transcript, streams: record.streams, inferred: false)
        bindReview(transcript, source: record.source, data: data)
        routes[transcript.mediaID] = record.streams
        if !keep { confirmed.remove(transcript.mediaID) }
        all[transcript.mediaID] = transcript
    }

    func checkCurrent(_ mediaIDs: Set<UUID>) throws {
        for id in mediaIDs {
            // The receipt is bound to the loaded sidecar, recording and
            // confirmation file. An unchanged triple needs no JSON decoding.
            if let review = reviews[id] {
                guard review.current else { throw StaleTranscript() }
            } else { _ = try checkedOriginal(id) }
        }
    }

    private struct StaleTranscript: LocalizedError {
        var errorDescription: String? {
            "A saved transcript changed or couldn’t be read. Reopen the project before editing the transcript again."
        }
    }

    // Each editor window has its own store. Only back up and replace the version this window analysed.
    private func checkedOriginal(_ id: UUID, relinking: Bool = false) throws -> Data? {
        if let review = reviews[id], !(relinking ? review.currentDocument : review.current) {
            throw StaleTranscript()
        }
        return try Self.checkedOriginal(at: file(id), expected: all[id], source: sources[id],
                                        streams: routes[id], confirmed: confirmed.contains(id))
    }

    /// Audition does not write to disk. Snapshot the expected record on main
    /// and check its potentially large saved words away from the transport.
    @MainActor
    func checkForAudition(_ id: UUID) async throws {
        let url = file(id), source = sources[id], streams = routes[id], chosen = confirmed.contains(id)
        guard let expected = all[id] else { throw StaleTranscript() }
        let review = reviews[id]
        try await Task.detached(priority: .userInitiated) {
            if let review {
                guard review.current else { throw StaleTranscript() }
                return
            }
            _ = try Self.checkedOriginal(at: url, expected: expected, source: source,
                                         streams: streams, confirmed: chosen)
        }.value
    }

    private static func checkedOriginal(at url: URL, expected: Transcript?, source: String?,
                                        streams: [Int]?, confirmed: Bool) throws -> Data? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile && expected == nil {
            return nil
        } catch { throw StaleTranscript() }
        guard let expected, let record = try? JSONDecoder().decode(StoredTranscript.self, from: data),
              record.source == nil || record.source == source,
              record.value == expected, record.streams == streams, record.confirmed == confirmed else { throw StaleTranscript() }
        return data
    }

    /// Both URLs are in the same project folder. rename atomically installs an already
    /// written file. A failed operation leaves the previous transcript in place.
    private func replace(_ destination: URL, with staged: URL) throws {
        let result = staged.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to -> Int32 in
                guard let from, let to else { return EINVAL }
                return rename(from, to) == 0 ? 0 : errno
            }
        }
        if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
    }

    private struct Replacement: Sendable {
        let destination: URL
        let expected: Transcript?
        let streams: [Int]?
        let confirmed: Bool
        let review: SpeakerReviewReceipt?
        let next: StoredTranscript
    }

    private struct Staged: Sendable {
        let original: MediaFileIdentity?
        let replacement: MediaFileIdentity
        let hash: SpeakerReviewReceipt.DocumentHash?
    }

    private func replacements(_ changes: [UUID: Transcript], streams: [UUID: [Int]] = [:],
                              chosen: Set<UUID> = []) throws -> [UUID: Replacement] {
        var result: [UUID: Replacement] = [:]
        for (id, value) in changes {
            guard id == value.mediaID else { throw StaleTranscript() }
            let route = streams[id]?.sorted() ?? routes[id]
            let keep = (chosen.contains(id) && streams[id] != nil) || (confirmed.contains(id) && route == routes[id])
            let next = try StoredTranscript(value, streams: route, confirmed: keep, source: sources[id])
            result[id] = Replacement(destination: file(id), expected: all[id], streams: routes[id],
                                     confirmed: confirmed.contains(id), review: reviews[id], next: next)
        }
        return result
    }

    private func makeStagingFolder() throws -> URL {
        // Create here so a delayed worker cannot recreate a deleted project.
        let staging = folder.appendingPathComponent(".speakers-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        return staging
    }

    /// Only prepare files here. An editor may close, relink or change its
    /// selection while the worker encodes a whole podcast for a one-word edit.
    private static func stage(_ plan: [UUID: Replacement], at staging: URL) throws -> [UUID: Staged] {
        var result: [UUID: Staged] = [:]
        for (id, row) in plan {
            try Task.checkCancellation()
            let destination = row.destination
            let owner = MediaFileIdentity.readOnWorker(destination)
            let original: Data?
            if let review = row.review {
                guard review.current else { throw StaleTranscript() }
                original = try Data(contentsOf: destination)
            } else {
                original = try checkedOriginal(at: destination, expected: row.expected, source: row.next.source,
                                               streams: row.streams, confirmed: row.confirmed)
            }
            if let original {
                guard owner != nil else { throw StaleTranscript() }
                try original.write(to: staging.appendingPathComponent(destination.lastPathComponent))
            }
            let url = staging.appendingPathComponent(id.uuidString)
            let data = try row.next.encoded()
            try Task.checkCancellation()
            try data.write(to: url)
            guard let stamp = MediaFileIdentity.readOnWorker(url) else { throw StaleTranscript() }
            let hash = row.next.value.words.contains { $0.speaker != nil } ? SpeakerReviewReceipt.DocumentHash(data) : nil
            result[id] = Staged(original: owner, replacement: stamp, hash: hash)
        }
        return result
    }

    func saveDetected(_ changes: [UUID: Transcript], streams: [UUID: [Int]] = [:],
                      chosen: Set<UUID> = [], inferred: Bool = false,
                      editedSpeakers: [UUID: Set<Int>] = [:]) throws {
        guard !changes.isEmpty else { return }
        let plan = try replacements(changes, streams: streams, chosen: chosen)
        let folder = try makeStagingFolder()
        let staged: [UUID: Staged]
        do { staged = try Self.stage(plan, at: folder) }
        catch { try? FileManager.default.removeItem(at: folder); throw error }
        try install(plan, staged, at: folder, inferred: inferred, edited: editedSpeakers)
    }

    @MainActor
    func saveReviewed(_ changes: [UUID: Transcript], edited: [UUID: Set<Int>],
                      stillCurrent: @MainActor () -> Bool) async throws {
        try Task.checkCancellation()
        let version = reviewRevision, plan = try replacements(changes), folder = try makeStagingFolder()
        let worker = Task.detached(priority: .userInitiated) { try Self.stage(plan, at: folder) }
        let staged: [UUID: Staged]
        do {
            staged = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: { worker.cancel() }
            try Task.checkCancellation()
            guard stillCurrent(), version == reviewRevision else { throw StaleTranscript() }
        } catch { try? FileManager.default.removeItem(at: folder); throw error }
        try install(plan, staged, at: folder, inferred: false, edited: edited)
    }

    /// Publish the entire set only after every write and freshness check succeeds.
    private func install(_ plan: [UUID: Replacement], _ staged: [UUID: Staged], at staging: URL,
                         inferred: Bool, edited: [UUID: Set<Int>]) throws {
        let fm = FileManager.default
        var retainBackup = false
        defer { if !retainBackup { try? fm.removeItem(at: staging) } }
        for (id, row) in plan {
            guard let stage = staged[id], row.review?.current != false,
                  row.destination == file(id), row.next.source == sources[id],
                  MediaFileIdentity.readOnWorker(row.destination) == stage.original,
                  MediaFileIdentity.readOnWorker(staging.appendingPathComponent(id.uuidString)) == stage.replacement
            else { throw StaleTranscript() }
        }
        var installed: [UUID] = []
        do {
            for id in plan.keys {
                let destination = file(id)
                let replacement = staging.appendingPathComponent(id.uuidString)
                if all[id] != nil {
                    try replace(destination, with: replacement)
                } else {
                    try fm.moveItem(at: replacement, to: destination)
                }
                installed.append(id)
            }
        } catch {
            for id in installed {
                let destination = file(id)
                let backup = staging.appendingPathComponent(destination.lastPathComponent)
                do {
                    if fm.fileExists(atPath: backup.path) {
                        try replace(destination, with: backup)
                        if let original = all[id], let data = try? Data(contentsOf: destination) {
                            bindReview(original, source: sources[id], data: data)
                        }
                    } else {
                        try fm.removeItem(at: destination)
                    }
                } catch { retainBackup = true }
            }
            throw error
        }
        for (id, row) in plan {
            let record = row.next
            updateGuesses(record.value, streams: record.streams, inferred: inferred, edited: edited[id] ?? [])
            bindReview(record.value, source: record.source, hash: staged[id]?.hash)
            routes[id] = record.streams
            if record.confirmed { confirmed.insert(id) } else { confirmed.remove(id) }
        }
        all.merge(plan.mapValues { $0.next.value }) { _, detected in detected }
    }

    // The copied filename identifies a particular recording across versions and
    // restarts. Hash it for a bounded, path-safe backup name and verify it on read.
    private var backups: URL { folder.deletingLastPathComponent().appendingPathComponent("Previous Transcripts") }
    private func recording(_ id: UUID, _ source: String) -> String {
        originals[id.uuidString + "/" + source] ?? source
    }

    /// Only the same file or copies explicitly paired by the optimiser qualify.
    /// A different media ID, a similar name or matching stream numbers cannot link files.
    func sameRecording(id: UUID, source: String, candidate: String) -> Bool {
        !source.isEmpty && !candidate.isEmpty && recording(id, source) == recording(id, candidate)
    }

    private func backupName(_ id: UUID, _ source: String) -> String {
        let digest = TransferHashing.sha256(Array(recording(id, source).utf8))
        return id.uuidString + "-" + TransferEncoding.hex(digest) + ".json"
    }

    /// Only the optimiser may register two copies of the same sound. A normal
    /// relink, even with identical track names and order, remains independent.
    func useOptimizedCopy(_ id: UUID, from source: String, to copy: String) throws {
        guard !source.isEmpty, !copy.isEmpty, source != copy,
              sources[id] == nil || sources[id] == source else { throw StaleTranscript() }
        try checkCurrent([id])
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let key = id.uuidString + "/" + copy
        let saved: [String: String]
        do { saved = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: sourceMap)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { saved = [:] }
        guard saved[key] == nil else { throw StaleTranscript() }
        originals = saved
        originals[key] = recording(id, source)
        do {
            try JSONEncoder().encode(originals).write(to: sourceMap, options: .atomic)
            try switchSources([(id, source, copy)])
        } catch {
            originals = saved
            try? JSONEncoder().encode(originals).write(to: sourceMap, options: .atomic)
            throw error
        }
    }

    private func backupFiles() -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: backups.path)) ?? [])
    }

    private typealias Switch = (id: UUID, from: String?, to: String?)

    func followRelinkHistory(from before: Project, to after: Project) throws {
        guard before.media != after.media else { return }
        var names = sources
        for item in before.media { names[item.id] = item.fileName }
        let changes: [Switch] = after.media.compactMap { item in
            let from = names[item.id]
            guard from != item.fileName else { return nil }
            return (item.id, from, item.fileName)
        }
        try switchSources(changes)
    }

    /// Staging a recovery copy may unlink a missing recording. Its edited
    /// words and chosen streams still belong to that same offline item.
    func markNewlyOffline(from original: Project, to copy: Project) throws {
        for item in original.media where item.hasFile && !item.fileName.isEmpty {
            let id = item.id
            guard copy.mediaItem(id)?.fileName == "", let record = all[id] else { continue }
            guard sources[id] == item.fileName else { throw StaleTranscript() }
            try checkCurrent([id])
            let detached = try StoredTranscript(record, streams: routes[id], confirmed: confirmed.contains(id), source: "")
            let data = try detached.encoded()
            try data.write(to: file(id), options: .atomic)
            bindReview(record, source: "", data: data)
            sources[id] = ""
        }
    }

    func archiveForRelink(_ id: UUID, from source: String? = nil, restoring target: String? = nil) throws {
        try switchSources([(id, source ?? sources[id], target)])
    }

    /// Preflight the entire version, including stale-window checks. Keep each
    /// outgoing transcript recoverable until every replacement has succeeded.
    private func switchSources(_ changes: [Switch]) throws {
        guard !changes.isEmpty else { return }
        let fm = FileManager.default
        var rebound: [UUID: (original: Data, record: StoredTranscript)] = [:]
        var incoming: [UUID: (URL, StoredTranscript, rebind: Bool)] = [:]
        var outgoing: [UUID: (URL, Data)] = [:]
        var restored: [UUID: Set<Int>] = [:]
        var changedRecordings: Set<UUID> = []
        for (id, from, to) in changes {
            // Relink must remain possible after losing the source. A newer
            // transcript or review in a second window still blocks this swap.
            if let original = try checkedOriginal(id, relinking: true) {
                let record = try JSONDecoder().decode(StoredTranscript.self, from: original)
                if let from, let to, recording(id, from) == recording(id, to) {
                    guard reviews[id]?.current != false else { throw StaleTranscript() }
                    let next = try StoredTranscript(record.value, streams: record.streams, confirmed: record.confirmed,
                                                    source: to)
                    rebound[id] = (original, next)
                    continue
                }
                if reviews[id]?.current == false { changedRecordings.insert(id) }
                let source = from ?? UUID().uuidString
                let bound = try StoredTranscript(record.value, streams: record.streams, confirmed: record.confirmed,
                                                source: source)
                outgoing[id] = (backups.appendingPathComponent(backupName(id, source)), try bound.encoded())
            }
            guard let to else { continue }
            let url = backups.appendingPathComponent(backupName(id, to))
            let data: Data
            do { data = try Data(contentsOf: url) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { continue }
            let record = try JSONDecoder().decode(StoredTranscript.self, from: data)
            guard record.value.mediaID == id, let source = record.source,
                  recording(id, source) == recording(id, to) else { throw StaleTranscript() }
            if record.value.words.contains(where: { $0.speaker != nil }) {
                let receipt = SpeakerReviewReceipt(url, source: source, data: data, count: record.value.words.count)
                restored[id] = receipt?.pending(record.value.words) ?? Self.labelled(record.value)
            }
            incoming[id] = (url, try StoredTranscript(record.value, streams: record.streams,
                                                      confirmed: record.confirmed, source: to), source != to)
        }
        if !outgoing.isEmpty { try fm.createDirectory(at: backups, withIntermediateDirectories: true) }
        if !incoming.isEmpty { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        for (id, pair) in outgoing {
            let (backup, data) = pair
            try data.write(to: backup, options: .atomic)
            if reviews[id] != nil, let value = all[id],
               var receipt = SpeakerReviewReceipt(backup, source: sources[id], data: data, count: value.words.count) {
                let pending = changedRecordings.contains(id) ? Self.labelled(value) : (inferredSpeakerWords[id] ?? [])
                try receipt.save(pending)
            }
        }
        var installed: [UUID] = []
        do {
            for (id, _, _) in changes {
                if let change = rebound[id] {
                    try change.record.encoded().write(to: file(id), options: .atomic)
                } else if let (url, record, rebind) = incoming[id] {
                    if rebind { try record.encoded().write(to: url, options: .atomic) }
                    if outgoing[id] != nil { try replace(file(id), with: url) }
                    else { try fm.moveItem(at: url, to: file(id)) }
                } else if outgoing[id] != nil {
                    try fm.removeItem(at: file(id))
                } else { continue }
                installed.append(id)
            }
        } catch {
            for id in installed.reversed() {
                if let change = rebound[id] {
                    if let original = all[id], (try? change.original.write(to: file(id), options: .atomic)) != nil {
                        bindReview(original, source: sources[id], data: change.original)
                    }
                    continue
                }
                if let (url, record, _) = incoming[id], (try? fm.moveItem(at: file(id), to: url)) != nil,
                   let pending = restored[id], let data = try? Data(contentsOf: url),
                   var receipt = SpeakerReviewReceipt(url, source: record.source, data: data, count: record.value.words.count) {
                    try? receipt.save(pending)
                }
                if let (url, data) = outgoing[id], let original = all[id],
                   (try? fm.moveItem(at: url, to: file(id))) != nil {
                    if changedRecordings.contains(id) { inferredSpeakerWords[id] = Self.labelled(original) }
                    bindReview(original, source: sources[id], data: data)
                }
            }
            throw error
        }
        var active = all
        for (id, _, to) in changes {
            isolatedSpeakers[id] = nil
            let next = rebound[id]?.record ?? incoming[id]?.1
            // Only optimised copies keep the current evidence. Other
            // recordings have independent receipts, including across Undo.
            if rebound[id] == nil {
                let pending = restored[id] ?? []
                inferredSpeakerWords[id] = pending.isEmpty ? nil : pending
            }
            reviews[id] = nil
            if let next, next.value.words.contains(where: { $0.speaker != nil }) {
                if let data = try? Data(contentsOf: file(id)) {
                    bindReview(next.value, source: to, data: data)
                } else {
                    inferredSpeakerWords[id] = Self.labelled(next.value)
                }
            }
            sources[id] = to
            if next?.confirmed == true { confirmed.insert(id) } else { confirmed.remove(id) }
            routes[id] = next?.streams
            active[id] = next?.value
        }
        if !installed.isEmpty { all = active }
    }

    func remove(_ mediaID: UUID) {
        guard (try? checkedOriginal(mediaID)) != nil else { return }
        do { try FileManager.default.removeItem(at: file(mediaID)) } catch { return }
        if let receipt = reviews.removeValue(forKey: mediaID) { try? FileManager.default.removeItem(at: receipt.file) }
        confirmed.remove(mediaID)
        isolatedSpeakers[mediaID] = nil
        inferredSpeakerWords[mediaID] = nil
        routes[mediaID] = nil
        all[mediaID] = nil
    }
}

/// Listens to one media file's sound with the same recogniser as the captions (`TimelineTranscriber`), giving its
/// words timed in the file's own time. The file is put alone in a composition, so nothing else on the timeline
/// (music, other voices) is heard, and its volume and effects don't matter. `streams`: which of the file's sound
/// tracks (AudioStreams.swift: a game recording's microphone, `MediaItem.likelyVoiceStreams`); nil, all of them.
enum MediaTranscriber {
    static func transcribe(_ entry: MediaLibrary.Loaded, locale: Locale, streams: [Int]? = nil, onDeviceOnly: Bool = false,
                           progress: @escaping (Double) -> Void) async throws -> [TranscribedWord] {
        try await listen(entry, locale: locale, streams: streams, onDeviceOnly: onDeviceOnly, progress: progress).words
    }

    static func listen(_ entry: MediaLibrary.Loaded, locale: Locale, streams: [Int]? = nil, onDeviceOnly: Bool,
                       watchPrivacy: Bool = false, gameDialogue: Bool = false,
                       progress: @escaping (Double) -> Void) async throws -> TimelineTranscriber.Outcome {
        let all = entry.streams
        let indices = streams ?? Array(all.indices)
        guard !indices.isEmpty, indices.allSatisfy(all.indices.contains), Set(indices).count == indices.count
        else { throw TimelineTranscriber.Failure.noSound }
        let tracks = indices.map { all[$0] }
        let composition = AVMutableComposition()
        var end = CMTime.zero
        for audio in tracks {
            var range = CMTimeRange(start: .zero, duration: entry.length.cm)
            if let own = try? await audio.load(.timeRange), own.duration.isNumeric, own.duration > .zero {
                range = CMTimeRangeGetIntersection(range, otherRange: own)
            }
            guard range.duration.isNumeric, range.duration > .zero else { continue }
            guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw TimelineTranscriber.Failure.mixdownFailed }
            // At the same time as in the file, so the words come back in the file's time.
            try track.insertTimeRange(range, of: audio, at: range.start)
            end = max(end, range.end)
        }
        guard end > .zero else { throw TimelineTranscriber.Failure.noSound }
        let range = CMTimeRange(start: .zero, end: end)
        let built = BuiltTimeline(composition: composition, videoComposition: AVMutableVideoComposition(),
                                  audioMix: AVMutableAudioMix(), duration: Time(range.end))
        let outcome = try await TimelineTranscriber.listen(built, locale: locale, onDeviceOnly: onDeviceOnly,
                                                           watchPrivacy: watchPrivacy, gameDialogue: gameDialogue,
                                                           detectMixedSpeakers: false, progress: progress)
        if let failure = TimelineTranscriber.explain(outcome) { throw failure }
        return outcome
    }
}
