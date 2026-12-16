import Foundation

/// Assign names once, before writing references. The XML, EDL and package
/// must all refer to the same file even on a case-insensitive volume.
enum ExchangeFileNames {
    static func timeline(_ name: String, format: ExchangeFormat) -> String {
        leaf(clean(name), suffix: "." + format.fileExtension, fallback: "Project")
    }

    static func media(_ items: [MediaItem], preferred: [UUID: String]) -> [UUID: String] {
        var choices: [(id: UUID, stem: String, suffix: String, first: String)] = []
        var reserved = Set<String>()
        for item in items where item.hasFile {
            var stem = clean(preferred[item.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            if stem.isEmpty { stem = clean(item.name) }
            let source = item.fileName.isEmpty ? stem : item.fileName
            let ext = clean((source as NSString).pathExtension)
            if !ext.isEmpty, (stem as NSString).pathExtension.lowercased() == ext.lowercased() {
                stem = clean((stem as NSString).deletingPathExtension)
            }
            // A malformed extension alone can exceed the filesystem limit.
            let suffix = ext.isEmpty || bytes("Media \(Int.max)." + ext) > 255 ? "" : "." + ext
            let first = leaf(stem, suffix: suffix, fallback: "Media")
            choices.append((item.id, stem, suffix, first))
            reserved.insert(key(first))
        }

        var names: [UUID: String] = [:]
        var taken = Set<String>()
        var next: [String: Int] = [:]
        for choice in choices {
            let original = key(choice.first)
            var name = choice.first
            if !taken.insert(original).inserted {
                // Two takes called "Host" must not use a later real "Host 2".
                var n = next[original] ?? 2
                repeat {
                    name = leaf(choice.stem, suffix: " \(n)" + choice.suffix, fallback: "Media")
                    n += 1
                } while reserved.contains(key(name)) || !taken.insert(key(name)).inserted
                next[original] = n
            }
            names[choice.id] = name
        }
        return names
    }

    private static let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\u{FFFE}\u{FFFF}")
        .union(.controlCharacters).union(.newlines)
    private static let edge = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))

    private static func clean(_ name: String) -> String {
        let safe = String(String.UnicodeScalarView(name.unicodeScalars.map { forbidden.contains($0) ? "-" : $0 }))
        // A combining mark can make a leading dot part of a larger character.
        var text = safe[...]
        while let first = text.unicodeScalars.first, edge.contains(first) { text.removeFirst() }
        while let last = text.unicodeScalars.last, edge.contains(last) { text.removeLast() }
        return String(text)
    }

    private static func key(_ name: String) -> String { name.lowercased().uppercased() }

    private static func reservedDevice(_ stem: String) -> Bool {
        let first = String(stem.unicodeScalars.prefix { $0 != "." })
            .trimmingCharacters(in: .whitespaces).uppercased()
        if ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"].contains(first) { return true }
        return first.count == 4 && (first.hasPrefix("COM") || first.hasPrefix("LPT")) &&
            first.last.map { "123456789¹²³".contains($0) } == true
    }

    private static func bytes(_ text: String) -> Int {
        max(text.utf8.count, text.decomposedStringWithCanonicalMapping.utf8.count)
    }

    /// Keep the original 120-character stem cap. Allow the complete component
    /// to fit 255 UTF-8 bytes even after decomposing accented characters.
    private static func leaf(_ text: String, suffix: String, fallback: String) -> String {
        let room = 255 - bytes(suffix)
        var stem = String(text.prefix(120))
        while bytes(stem) > room { stem.removeLast() }
        stem = clean(stem)
        if stem.isEmpty { stem = fallback }
        if reservedDevice(stem) {
            while bytes(stem) >= room { stem.removeLast() }
            stem = "_" + clean(stem)
        }
        return stem + suffix
    }
}
