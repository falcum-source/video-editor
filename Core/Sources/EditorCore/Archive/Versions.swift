import Foundation

// Saved versions of a project: copies of its project.json kept in the project's `Versions/` folder, one file per
// version (`<id>.json`, exactly as `ProjectFile` writes a project) and a list of them (`index.json`,
// `VersionIndex`). The app takes one every few minutes of editing, one before each risky operation, and one when
// the user asks ("Save version"). Automatic ones are pruned (the newest `automaticLimit` are kept); named ones stay
// until the user removes them. Plain JSON, so the Windows app can read the same folder.

public enum VersionKind: String, Codable, CaseIterable, Sendable {
    /// Taken by itself every few minutes of editing.
    case automatic
    /// Taken right before an operation that changes much at once (nest, remove unused media, normalise…).
    case beforeOperation
    /// Saved by the user, with a name.
    case manual
}

public struct ProjectVersion: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    /// "Before Nest", "Auto-save", or the user's name for it.
    public var name: String
    public var kind: VersionKind
    public var created: Date
    /// The project's name and size at the time, for the list.
    public var projectName: String
    public var duration: Time
    public var clipCount: Int
    /// The project file's size in bytes, and a fingerprint of its bytes (`VersionIndex.fingerprint`), so the same
    /// project isn't kept twice in a row.
    public var byteCount: Int
    public var fingerprint: String

    public init(id: UUID = UUID(), name: String, kind: VersionKind, created: Date, project: Project,
                byteCount: Int, fingerprint: String) {
        self.id = id; self.name = name; self.kind = kind; self.created = created
        projectName = project.name
        duration = project.duration
        clipCount = project.tracks.reduce(0) { $0 + $1.clips.count }
        self.byteCount = byteCount
        self.fingerprint = fingerprint
    }

    /// Its file in the Versions folder.
    public var fileName: String { id.uuidString + ".json" }

    /// Kept until the user removes it.
    public var isPinned: Bool { kind == .manual }
}

public struct VersionIndex: Hashable, Codable, Sendable {
    public static let currentFormat = 1
    public static let folderName = "Versions"
    public static let indexFileName = "index.json"
    /// How many automatic and before-operation versions are kept; older ones go first.
    public static let automaticLimit = 50
    /// How often an automatic version is taken while the project is being edited.
    public static let automaticInterval: TimeInterval = 5 * 60

    public var format: Int
    /// Newest first.
    public private(set) var versions: [ProjectVersion]

    public init(versions: [ProjectVersion] = []) {
        format = VersionIndex.currentFormat
        self.versions = versions.sorted { $0.created > $1.created }
    }

    public var newest: ProjectVersion? { versions.first }
    public var newestAutomatic: ProjectVersion? { versions.first { $0.kind == .automatic } }

    public func version(_ id: UUID) -> ProjectVersion? { versions.first { $0.id == id } }

    /// Adds a version (in date order) and prunes. Gives the versions pruned, whose files the caller removes.
    @discardableResult
    public mutating func add(_ version: ProjectVersion, limit: Int = VersionIndex.automaticLimit,
                             maxAge: TimeInterval? = nil, now: Date = Date()) -> [ProjectVersion] {
        versions.removeAll { $0.id == version.id }
        let at = versions.firstIndex { $0.created <= version.created } ?? versions.count
        versions.insert(version, at: at)
        return prune(limit: limit, maxAge: maxAge, now: now)
    }

    @discardableResult
    public mutating func remove(_ id: UUID) -> ProjectVersion? {
        guard let i = versions.firstIndex(where: { $0.id == id }) else { return nil }
        return versions.remove(at: i)
    }

    /// Renames a version (which then counts as the user's own and is kept). False for a blank name or no such
    /// version.
    @discardableResult
    public mutating func rename(_ id: UUID, to name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let i = versions.firstIndex(where: { $0.id == id }) else { return false }
        versions[i].name = uniqueName(name, except: id)
        versions[i].kind = .manual
        return true
    }

    /// Keeps the newest `limit` versions that aren't pinned, and drops any of them older than `maxAge`. Pinned
    /// (named) versions are never pruned. Gives what went.
    @discardableResult
    public mutating func prune(limit: Int = VersionIndex.automaticLimit, maxAge: TimeInterval? = nil,
                               now: Date = Date()) -> [ProjectVersion] {
        var kept: [ProjectVersion] = [], gone: [ProjectVersion] = []
        var unpinned = 0
        for v in versions {
            if v.isPinned { kept.append(v); continue }
            let tooOld = maxAge.map { now.timeIntervalSince(v.created) > $0 } ?? false
            if unpinned < max(0, limit) && !tooOld {
                unpinned += 1
                kept.append(v)
            } else {
                gone.append(v)
            }
        }
        versions = kept
        return gone
    }

    /// Whether an automatic version is due: none yet, or the last one is `interval` old.
    public func automaticIsDue(now: Date = Date(), interval: TimeInterval = VersionIndex.automaticInterval) -> Bool {
        guard let last = newestAutomatic ?? newest else { return true }
        return now.timeIntervalSince(last.created) >= interval
    }

    /// Whether the newest version already holds exactly these bytes.
    public func isUnchanged(fingerprint: String) -> Bool { newest?.fingerprint == fingerprint }

    // MARK: Names

    /// A name for a new version: the user's (trimmed) or, when blank, "Version N"; made unique with " 2", " 3"…
    public func manualName(_ wanted: String) -> String {
        let name = wanted.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return uniqueName(name) }
        var n = versions.filter { $0.kind == .manual }.count + 1
        while versions.contains(where: { $0.name == "Version \(n)" }) { n += 1 }
        return "Version \(n)"
    }

    /// "Before Nest" for an operation's name.
    public static func beforeName(_ operation: String) -> String {
        let op = operation.trimmingCharacters(in: .whitespacesAndNewlines)
        return op.isEmpty ? "Before a change" : "Before " + op
    }

    public static let automaticName = "Auto-save"

    /// `name`, or `name 2`, `name 3`… whichever no other version has.
    public func uniqueName(_ name: String, except: UUID? = nil) -> String {
        let taken = Set(versions.filter { $0.id != except }.map(\.name))
        guard taken.contains(name) else { return name }
        var n = 2
        while taken.contains("\(name) \(n)") { n += 1 }
        return "\(name) \(n)"
    }

    // MARK: File

    /// A fingerprint of a project file's bytes (FNV-1a, 64 bits, as hex): enough to notice an unchanged project,
    /// not a security check.
    public static func fingerprint(_ data: Data) -> String {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        let hex = String(hash, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }

    public enum Failure: Error, Equatable { case newerFormat(Int) }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> VersionIndex {
        struct Head: Decodable { var format: Int }
        let format = try JSONDecoder().decode(Head.self, from: data).format
        guard format <= currentFormat else { throw Failure.newerFormat(format) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var index = try decoder.decode(VersionIndex.self, from: data)
        index.versions.sort { $0.created > $1.created }
        return index
    }

    /// The newest version whose file still reads as a project, with that project: what a damaged project can be
    /// brought back to. `read` gives a version's file, nil when it can't be read.
    public func newestReadable(_ read: (ProjectVersion) -> Data?) -> (version: ProjectVersion, project: Project)? {
        for v in versions {
            guard let data = read(v), let project = try? ProjectFile.decode(data) else { continue }
            return (v, project)
        }
        return nil
    }
}

/// What a project file on disk is like, for the launch check (crash recovery).
public enum ProjectFileHealth: Hashable, Sendable {
    case good
    /// Written by a newer app: not damaged, just not for this one. Never "recovered".
    case newerFormat(Int)
    /// There is none.
    case missing
    /// It doesn't read as a project (cut short, garbled).
    case damaged

    public static func check(_ data: Data?) -> ProjectFileHealth {
        guard let data, !data.isEmpty else { return data == nil ? .missing : .damaged }
        do {
            _ = try ProjectFile.decode(data)
            return .good
        } catch ProjectFile.Failure.newerFormat(let f) {
            return .newerFormat(f)
        } catch {
            return .damaged
        }
    }

    public var needsRecovery: Bool { self == .damaged || self == .missing }
}
