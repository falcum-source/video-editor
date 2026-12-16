import EditorCore
import Foundation

/// The creative looks a project can use: the built-in ones (made in code) and `.cube` files imported into the
/// project. Imported files are kept in the project's folder, `<project>/LUTs/<id>.cube`, with their names in
/// `LUTs/index.json`, so duplicating a project (which copies its folder) keeps its looks and a clip refers to a look
/// by id only. Parsed tables are cached for drawing. Safe from any thread.
final class LUTLibrary: @unchecked Sendable {
    static let shared = LUTLibrary()

    /// A `.cube` file brought into a project.
    struct Imported: Identifiable, Hashable, Codable {
        let id: UUID
        var name: String
        /// The file's own TITLE, if any.
        var title: String?
        var size: Int
        var is3D: Bool

        var reference: LUTReference { .imported(id, name: name) }
    }

    enum Failure: LocalizedError {
        case unreadable
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .unreadable: return "That file couldn't be read."
            case .tooLarge: return "That file is too large for a .cube look."
            }
        }
    }

    private let lock = NSLock()
    /// Folders that hold looks of open projects: tables are looked for there first.
    private var folders: [URL] = []
    /// Where an imported look's file was found, by id.
    private var places: [UUID: URL] = [:]
    private let cubes = NSCache<NSString, ColorCube>()
    // A cube may be parsed off the drawing queue while its file is being removed.
    private var removalGeneration: UInt = 0
    /// Where projects are kept, searched for a look whose project folder wasn't registered (a project opened by
    /// other means): the app's Documents/Projects, as `ProjectStore.shared` has it (not asked of the store itself,
    /// which belongs to the main thread). Settable for tests.
    var projectsRoot: URL? {
        get { lock.withLock { root } }
        set { lock.withLock { root = newValue } }
    }
    private var root: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
        .appendingPathComponent("Projects", isDirectory: true)

    init() {
        // A 64³ cube is 4 MB.
        cubes.totalCostLimit = 64 << 20
    }

    /// `<project folder>/LUTs`.
    static func folder(inProject projectFolder: URL) -> URL {
        projectFolder.appendingPathComponent("LUTs", isDirectory: true)
    }

    /// Lets the drawing find the looks in this folder.
    func register(_ folder: URL) {
        lock.withLock { if !folders.contains(folder) { folders.append(folder) } }
    }

    // MARK: Importing

    /// Reads a `.cube` file (a `CubeLUTError` says what is wrong with it) and copies it into the folder. Slow for
    /// large files: call it off the main thread.
    func importFile(at url: URL, into folder: URL) throws -> Imported {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        // A 65³ table written with long numbers is about 12 MB.
        guard size < 64 << 20 else { throw Failure.tooLarge }
        guard let data = try? Data(contentsOf: url) else { throw Failure.unreadable }
        let text = String(decoding: data, as: UTF8.self)
        let lut = try CubeLUT.parse(text)
        let id = UUID()
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = LUTLibrary.file(id, in: folder)
        try data.write(to: file, options: .atomic)
        let name = lut.title ?? url.deletingPathExtension().lastPathComponent
        let item = Imported(id: id, name: name.isEmpty ? "Look" : name, title: lut.title, size: lut.size,
                            is3D: lut.kind == .threeD)
        // The new file is already visible to the directory scan as an unindexed look.
        var index = list(in: folder).filter { $0.id != id }
        index.append(item)
        do {
            try writeIndex(index, in: folder)
        } catch {
            try? files.removeItem(at: file)
            throw error
        }
        register(folder)
        lock.withLock { places[id] = file }
        cubes.setObject(ColorCube(lut), forKey: id.uuidString as NSString, cost: Self.cost(lut))
        return item
    }

    /// Copies an imported look from one project's folder of looks to another's, with its name (a clip pasted into
    /// another project). Nothing is copied when the target has it already. True when the target has it afterwards.
    @discardableResult
    func copyLook(_ id: UUID, from source: URL, to target: URL) -> Bool {
        let files = FileManager.default
        let to = LUTLibrary.file(id, in: target)
        if files.fileExists(atPath: to.path) { return true }
        let from = LUTLibrary.file(id, in: source)
        do {
            try files.createDirectory(at: target, withIntermediateDirectories: true)
            try files.copyItem(at: from, to: to)
        } catch {
            return false
        }
        if let entry = list(in: source).first(where: { $0.id == id }) {
            var index = list(in: target).filter { $0.id != id }
            index.append(entry)
            try? writeIndex(index, in: target)
        }
        register(target)
        return true
    }

    /// The looks imported into a project, in the order they came in. Files without an entry in the index (put
    /// there by hand) are listed by their file name.
    func list(in folder: URL) -> [Imported] {
        var items: [Imported] = []
        if let data = try? Data(contentsOf: LUTLibrary.indexFile(in: folder)),
           let read = try? JSONDecoder().decode([Imported].self, from: data) {
            items = read
        }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let present = Set(files.compactMap { name -> UUID? in
            guard name.hasSuffix(".cube") else { return nil }
            return UUID(uuidString: String(name.dropLast(5)))
        })
        // Older imports could save the unindexed "Look" placeholder followed by its actual
        // metadata. Keep the last entry for each file, preserving the order of imports.
        var seen = Set<UUID>()
        items = items.reversed().filter { present.contains($0.id) && seen.insert($0.id).inserted }.reversed()
        for id in present.subtracting(items.map(\.id)).sorted(by: { $0.uuidString < $1.uuidString }) {
            items.append(Imported(id: id, name: "Look", title: nil, size: 0, is3D: true))
        }
        return items
    }

    /// Removes an imported look from a project.
    func remove(_ id: UUID, from folder: URL) throws {
        let file = LUTLibrary.file(id, in: folder)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        // Invalidate even if the index rewrite fails. Its directory scan drops missing files.
        lock.withLock {
            places[id] = nil
            removalGeneration &+= 1
            cubes.removeObject(forKey: id.uuidString as NSString)
        }
        try writeIndex(list(in: folder).filter { $0.id != id }, in: folder)
    }

    // MARK: Drawing

    /// The cube for a look; nil when an imported file is missing or no longer reads.
    func cube(for reference: LUTReference) -> ColorCube? {
        // Table identity is independent of UUID spelling, intensity, and the grade around it.
        let imported = reference.importedID
        let key = (imported?.uuidString ?? reference.id) as NSString
        if let cube = cubes.object(forKey: key) { return cube }
        let generation = lock.withLock { removalGeneration }
        let lut: CubeLUT
        if let look = reference.builtInLook {
            lut = look.cube()
        } else if let id = imported, let file = place(of: id),
                  let data = try? Data(contentsOf: file), let read = try? CubeLUT.parse(String(decoding: data, as: UTF8.self)) {
            lut = read
        } else {
            return nil
        }
        let cube = ColorCube(lut)
        return lock.withLock {
            if let ready = cubes.object(forKey: key) { return ready }
            if generation == removalGeneration {
                cubes.setObject(cube, forKey: key, cost: Self.cost(lut))
            }
            return cube
        }
    }

    /// The parsed table of a look (for analysis in the core), not cached.
    func table(for reference: LUTReference) -> CubeLUT? {
        if let look = reference.builtInLook { return look.cube() }
        guard let id = reference.importedID, let file = place(of: id), let data = try? Data(contentsOf: file) else { return nil }
        return try? CubeLUT.parse(String(decoding: data, as: UTF8.self))
    }

    private func place(of id: UUID) -> URL? {
        let (known, registered, root) = lock.withLock { (places[id], folders, self.root) }
        let files = FileManager.default
        if let known, files.fileExists(atPath: known.path) { return known }
        var found: URL?
        for folder in registered {
            let file = LUTLibrary.file(id, in: folder)
            if files.fileExists(atPath: file.path) { found = file; break }
        }
        // Ids are unique, so the same file in any project (a duplicate has a copy) is the same look.
        if found == nil, let root,
           let projects = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            for project in projects {
                let file = LUTLibrary.file(id, in: LUTLibrary.folder(inProject: project))
                if files.fileExists(atPath: file.path) { found = file; break }
            }
        }
        if let found { lock.withLock { places[id] = found } }
        return found
    }

    // MARK: Files

    private static func file(_ id: UUID, in folder: URL) -> URL {
        folder.appendingPathComponent(id.uuidString + ".cube", isDirectory: false)
    }

    private static func indexFile(in folder: URL) -> URL {
        folder.appendingPathComponent("index.json", isDirectory: false)
    }

    private func writeIndex(_ items: [Imported], in folder: URL) throws {
        try JSONEncoder().encode(items).write(to: LUTLibrary.indexFile(in: folder), options: .atomic)
    }

    private static func cost(_ lut: CubeLUT) -> Int {
        let side = lut.kind == .threeD ? min(lut.size, 64) : 64
        return side * side * side * 16
    }
}
