import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// A whole XML file read into memory: interchange files are small (a few megabytes at most), and walking a tree is
/// far simpler than reacting to parser events.
final class XMLNode {
    let name: String
    let attributes: [String: String]
    var children: [XMLNode] = []
    var text = ""

    init(name: String, attributes: [String: String]) { self.name = name; self.attributes = attributes }

    subscript(_ key: String) -> String? { attributes[key] }

    func child(_ name: String) -> XMLNode? { children.first { $0.name == name } }
    func children(_ name: String) -> [XMLNode] { children.filter { $0.name == name } }
    /// The trimmed text of a child element, e.g. `<name>A</name>`.
    func value(_ name: String) -> String? {
        child(name).map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
    /// Follows a path of child names, e.g. `["rate", "timebase"]`.
    func path(_ names: [String]) -> XMLNode? {
        var node: XMLNode? = self
        for name in names { node = node?.child(name) }
        return node
    }
    /// The first element with this name at any depth, this one included, in document order.
    func first(_ name: String) -> XMLNode? {
        if self.name == name { return self }
        for child in children { if let found = child.first(name) { return found } }
        return nil
    }
    func all(_ name: String, into out: inout [XMLNode]) {
        if self.name == name { out.append(self) }
        for child in children { child.all(name, into: &out) }
    }
}

enum XMLTree {
    static func parse(_ data: Data) throws -> XMLNode {
        let parser = XMLParser(data: data)
        // Interchange files never need outside entities; resolving them could read other files.
        parser.shouldResolveExternalEntities = false
        let builder = Builder()
        parser.delegate = builder
        guard parser.parse(), let root = builder.root else {
            throw ImportError.unreadable(parser.parserError.map { "\($0.localizedDescription)" } ?? "not XML")
        }
        return root
    }

    private final class Builder: NSObject, XMLParserDelegate {
        var root: XMLNode?
        var stack: [XMLNode] = []

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            let node = XMLNode(name: name, attributes: attributes)
            if let parent = stack.last { parent.children.append(node) } else if root == nil { root = node }
            stack.append(node)
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            _ = stack.popLast()
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
        func parser(_ parser: XMLParser, foundCDATA block: Data) {
            stack.last?.text += String(decoding: block, as: UTF8.self)
        }
    }
}
