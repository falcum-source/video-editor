import EditorCore
import Foundation

/// Receipts live in private app storage, outside projects and archives.
/// Never infer an unfinished take by enumerating a user's media files.
struct VoiceOverReceipt: Codable, Equatable, Identifiable, Sendable {
    let project: UUID
    let id: UUID
    let date: Date
    let fileID: String
    var closedFile: String?
    var name: String { id.uuidString + ".m4a" }

    func referenced(in snapshot: Project) -> Bool {
        snapshot.media.contains { $0.id == id || $0.fileName.caseInsensitiveCompare(name) == .orderedSame }
    }
}

struct PendingVoiceOver: Equatable, Identifiable, Sendable {
    let receipt: VoiceOverReceipt
    let identity: MediaFileIdentity
    var id: UUID { receipt.id }
}

/// The same project can be open in several windows. Keep active recordings,
/// probes and unsaved edits out of every other window's recovery list.
final class VoiceOverRecovery {
    private static let lock = NSLock()
    private static var busy = Set<UUID>()
    // Keep ownership even if low storage prevents writing the crash receipt.
    private static var captures = [UUID: VoiceOverReceipt]()
    private var held = Set<UUID>()
    private var unwritten = Set<UUID>()
    private var reserved = [UUID: VoiceOverReceipt]()
    private let project: UUID
    private let media: URL
    private let directory: URL

    init(project: UUID, media: URL, storage: URL? = nil) {
        self.project = project
        self.media = media
        let root = storage ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        directory = root.appendingPathComponent("VoiceOverRecovery", isDirectory: true)
            .appendingPathComponent(project.uuidString, isDirectory: true)
    }

    deinit {
        for id in held { release(id) }
    }

    private func claim(_ id: UUID) -> Bool {
        guard Self.lock.withLock({ Self.busy.insert(id).inserted }) else { return false }
        held.insert(id)
        return true
    }

    @discardableResult
    func release(_ id: UUID) -> Bool {
        guard held.remove(id) != nil else { return true }
        // A failed probe can outlast a low-storage interruption. Retry while
        // this window still has exclusive ownership of the original bytes.
        if unwritten.contains(id), let receipt = Self.lock.withLock({ Self.captures[id] }),
           let current = file(id), current.fileID == receipt.fileID,
           receipt.closedFile == nil || current.identity.renderToken == receipt.closedFile {
            persist(receipt)
        }
        Self.lock.withLock {
            Self.captures[id] = nil
            Self.busy.remove(id)
        }
        reserved[id] = nil
        return unwritten.remove(id) == nil
    }

    private func marker(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }
    func recording(_ id: UUID) -> URL { media.appendingPathComponent(id.uuidString + ".m4a") }

    private func read(_ id: UUID) -> VoiceOverReceipt? {
        let url = marker(id)
        guard MediaFileIdentity.readOnWorker(url) != nil,
              let data = try? Data(contentsOf: url), data.count <= 2048,
              let receipt = try? JSONDecoder().decode(VoiceOverReceipt.self, from: data),
              receipt.id == id, receipt.project == project else { return nil }
        return receipt
    }

    private func file(_ id: UUID) -> (fileID: String, identity: MediaFileIdentity)? {
        let url = recording(id)
        guard let identity = MediaFileIdentity.readOnWorker(url),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let volume = attributes[.systemNumber] as? NSNumber,
              let number = attributes[.systemFileNumber] as? NSNumber else { return nil }
        var fileID = "\(volume):\(number)"
        #if canImport(Darwin)
        // APFS exposes a stable birth time. Linux Foundation maps creation
        // date to change time, which advances as the recorder writes.
        guard let birth = attributes[.creationDate] as? Date else { return nil }
        fileID += ":\(birth.timeIntervalSinceReferenceDate.bitPattern)"
        #endif
        return (fileID, identity)
    }

    /// Record the file the microphone actually opened. The inode and birth
    /// time stay fixed as samples are written. Seal its final state on Stop.
    func began(_ id: UUID) {
        guard let file = file(id), claim(id) else { return }
        let receipt = VoiceOverReceipt(project: project, id: id, date: Date(), fileID: file.fileID)
        Self.lock.withLock { Self.captures[id] = receipt }
        persist(receipt)
    }

    // The directory itself may not have fit at Start. A retry may seal our
    // own receipt, but must never replace another capture's entry.
    private func persist(_ receipt: VoiceOverReceipt) {
        let id = receipt.id
        unwritten.insert(id)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: marker(id).path) {
                guard let old = read(id), old.fileID == receipt.fileID, old.date == receipt.date,
                      old.closedFile == nil else { return }
            }
            try JSONEncoder().encode(receipt).write(to: marker(id), options: .atomic)
            unwritten.remove(id)
        } catch { return } // The in-memory receipt still permits placement.
    }

    func stopped(_ id: UUID) {
        guard held.contains(id), var receipt = Self.lock.withLock({ Self.captures[id] }),
              receipt.closedFile == nil, let file = file(id), file.fileID == receipt.fileID else { return }
        receipt.closedFile = file.identity.renderToken
        Self.lock.withLock { Self.captures[id] = receipt }
        persist(receipt)
    }

    /// Only the recorder that opened the file can place or cancel it. Files
    /// can replace a recording at the same URL during asynchronous probing.
    func sealedCapture(_ id: UUID, in snapshot: Project) -> MediaFileIdentity? {
        guard held.contains(id), let receipt = Self.lock.withLock({ Self.captures[id] }),
              snapshot.id == project, !receipt.referenced(in: snapshot), let file = file(id),
              file.fileID == receipt.fileID, file.identity.renderToken == receipt.closedFile else { return nil }
        return file.identity
    }

    func discardCapture(_ id: UUID, in snapshot: Project) throws {
        defer { release(id) }
        guard sealedCapture(id, in: snapshot) != nil else { throw CocoaError(.fileReadUnknown) }
        try FileManager.default.removeItem(at: recording(id))
        forget(id)
    }

    func forget(_ id: UUID) {
        guard held.contains(id) else { return }
        unwritten.remove(id)
        if let owned = reserved[id] ?? Self.lock.withLock({ Self.captures[id] }), let old = read(id),
           old.fileID == owned.fileID, old.date == owned.date, old.closedFile == nil || old == owned {
            try? FileManager.default.removeItem(at: marker(id))
        }
        release(id)
    }

    /// Called only for an actual saved snapshot, or a deliberate undo.
    /// Never scan the file system from the project's save debounce.
    func committed(_ snapshot: Project, copyOf original: UUID? = nil) {
        guard !held.isEmpty, (original ?? snapshot.id) == project else { return }
        for id in held where snapshot.mediaItem(id)?.fileName == recording(id).lastPathComponent { forget(id) }
    }

    func undo(from before: Project, to after: Project) {
        for id in held where before.mediaItem(id) != nil && after.mediaItem(id) == nil { forget(id) }
    }

    private func candidate(_ id: UUID, in snapshot: Project) -> PendingVoiceOver? {
        guard snapshot.id == project, let receipt = read(id),
              !receipt.referenced(in: snapshot),
              let file = file(id), file.fileID == receipt.fileID,
              receipt.closedFile == nil || receipt.closedFile == file.identity.renderToken else { return nil }
        return PendingVoiceOver(receipt: receipt, identity: file.identity)
    }

    /// Only the voice-over panel asks for receipts. Recheck on action too.
    func pending(in snapshot: Project, saved: Project? = nil) -> [PendingVoiceOver] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return files.compactMap { name -> PendingVoiceOver? in
            guard name.hasSuffix(".json"), let id = UUID(uuidString: String(name.dropLast(5))),
                  marker(id).lastPathComponent == name, !Self.lock.withLock({ Self.busy.contains(id) }) else { return nil }
            // A crash after the atomic project write but before cleanup
            // can leave a receipt for an already committed recording.
            if let saved, saved.id == project, let receipt = read(id), receipt.referenced(in: saved) {
                if saved.mediaItem(id)?.fileName == receipt.name {
                    Self.lock.withLock {
                        if !Self.busy.contains(id) { try? FileManager.default.removeItem(at: marker(id)) }
                    }
                }
                return nil
            }
            return candidate(id, in: snapshot)
        }.sorted { $0.receipt.date > $1.receipt.date }
    }

    func reserve(_ take: PendingVoiceOver, in snapshot: Project) -> Bool {
        guard claim(take.id) else { return false }
        guard candidate(take.id, in: snapshot) == take else { release(take.id); return false }
        reserved[take.id] = take.receipt
        return true
    }

    func matches(_ take: PendingVoiceOver, in snapshot: Project) -> Bool {
        held.contains(take.id) && candidate(take.id, in: snapshot) == take
    }

    /// A version can reference a take even after it has left the current
    /// timeline. Check only when a matching unfinished recording exists.
    private func unversioned(_ names: Set<String>) throws -> Set<String> {
        var result = names
        let folder = media.deletingLastPathComponent().appendingPathComponent(VersionIndex.folderName)
        guard !names.isEmpty, FileManager.default.fileExists(atPath: folder.path) else { return result }
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            guard file.pathExtension == "json", UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil
            else { continue }
            let version = try ProjectFile.decode(Data(contentsOf: file))
            for item in version.media { result.remove(item.fileName.lowercased()) }
            if result.isEmpty { break }
        }
        return result
    }

    /// Include recordings in progress in other windows, which are deliberately
    /// hidden from the recovery UI. Never classify ordinary unused media as a take.
    func privateRecordings(in snapshot: Project) throws -> Set<String> {
        guard snapshot.id == project else { throw CocoaError(.fileReadCorruptFile) }
        var receipts = Self.lock.withLock { Self.captures.filter { $0.value.project == project } }
        if FileManager.default.fileExists(atPath: directory.path) {
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
                guard name.hasSuffix(".json"), let id = UUID(uuidString: String(name.dropLast(5))),
                      marker(id).lastPathComponent == name, receipts[id] == nil else { continue }
                receipts[id] = read(id)
            }
        }
        let names = receipts.values.compactMap { receipt -> String? in
            guard !receipt.referenced(in: snapshot), let current = file(receipt.id),
                  current.fileID == receipt.fileID,
                  receipt.closedFile == nil || receipt.closedFile == current.identity.renderToken else { return nil }
            return receipt.name.lowercased()
        }
        return try unversioned(Set(names))
    }

    func discard(_ take: PendingVoiceOver, in snapshot: Project, exports: ExportSourceHolds) throws {
        guard !exports.protectsRecording(project: project, name: take.receipt.name),
              try !unversioned([take.receipt.name.lowercased()]).isEmpty,
              reserve(take, in: snapshot) else { throw CocoaError(.fileReadUnknown) }
        defer { release(take.id) }
        try FileManager.default.removeItem(at: recording(take.id))
        forget(take.id)
    }
}
