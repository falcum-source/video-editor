import Foundation

/// An XML element being written: attributes keep their order (editors and people read these files), children are
/// elements or one run of text. The reverse of `XMLTree`, for the exchange exporters.
final class XMLOut {
    let name: String
    private(set) var attributes: [(String, String)] = []
    private(set) var children: [XMLOut] = []
    var text: String?

    init(_ name: String, _ attributes: [(String, String)] = [], text: String? = nil) {
        self.name = name
        self.attributes = attributes
        self.text = text
    }

    /// Sets an attribute (replacing one of the same name); nil leaves it out.
    func set(_ key: String, _ value: String?) {
        guard let value else { return }
        if let i = attributes.firstIndex(where: { $0.0 == key }) { attributes[i].1 = value } else { attributes.append((key, value)) }
    }

    subscript(_ key: String) -> String? { attributes.first { $0.0 == key }?.1 }

    @discardableResult
    func add(_ child: XMLOut) -> XMLOut { children.append(child); return child }

    func add(_ children: [XMLOut]) { self.children += children }

    /// A child holding only text, e.g. `<name>A</name>`.
    @discardableResult
    func add(_ name: String, _ text: String) -> XMLOut { add(XMLOut(name, text: text)) }

    @discardableResult
    func element(_ name: String, _ attributes: [(String, String)] = []) -> XMLOut { add(XMLOut(name, attributes)) }

    /// The whole document: the XML declaration, an optional doctype and this element, indented by four spaces.
    func document(doctype: String?) -> String {
        var out = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        if let doctype { out += "<!DOCTYPE \(doctype)>\n" }
        write(into: &out, depth: 0)
        return out
    }

    private func write(into out: inout String, depth: Int) {
        let pad = String(repeating: "    ", count: depth)
        out += pad + "<" + name
        for (key, value) in attributes { out += " \(key)=\"\(XMLOut.escape(value, attribute: true))\"" }
        if children.isEmpty, text == nil {
            out += "/>\n"
            return
        }
        out += ">"
        if let text { out += XMLOut.escape(text, attribute: false) }
        if children.isEmpty {
            out += "</\(name)>\n"
            return
        }
        out += "\n"
        for child in children { child.write(into: &out, depth: depth + 1) }
        out += pad + "</\(name)>\n"
    }

    /// Text made safe for XML; characters XML 1.0 can't hold at all (most control characters) are dropped.
    static func escape(_ s: String, attribute: Bool) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for scalar in s.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"" where attribute: out += "&quot;"
            case "\n" where attribute: out += "&#10;"
            case "\r": out += attribute ? "&#13;" : "\r"
            case "\t": out += attribute ? "&#9;" : "\t"
            default:
                let v = scalar.value
                if v < 0x20 && v != 0x0A { continue }
                if v == 0xFFFE || v == 0xFFFF { continue }
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}
