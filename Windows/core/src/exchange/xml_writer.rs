//! An XML document being written, as `XMLOut` in Core/Sources/EditorCore/Exchange/XMLWriter.swift: attributes keep
//! their order (editors and people read these files), children are elements or one run of text. Elements live in
//! one list and are named by their place in it, so an exporter can keep an element and add to it later (a clip's
//! connected clips and markers are added once the whole storyline is known).

/// An element of a `Doc`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct El(pub usize);

#[derive(Clone, Debug, Default)]
struct Node {
    name: String,
    attributes: Vec<(String, String)>,
    children: Vec<El>,
    text: Option<String>,
}

#[derive(Clone, Debug, Default)]
pub struct Doc {
    nodes: Vec<Node>,
}

impl Doc {
    pub fn new() -> Doc { Doc::default() }

    /// A new element, not yet anywhere.
    pub fn make(&mut self, name: &str, attributes: &[(&str, String)]) -> El {
        self.nodes.push(Node {
            name: name.into(),
            attributes: attributes.iter().map(|(k, v)| (k.to_string(), v.clone())).collect(),
            children: vec![],
            text: None,
        });
        El(self.nodes.len() - 1)
    }

    /// A new element holding only text, e.g. `<name>A</name>`, not yet anywhere.
    pub fn make_text(&mut self, name: &str, attributes: &[(&str, String)], text: &str) -> El {
        let el = self.make(name, attributes);
        self.nodes[el.0].text = Some(text.into());
        el
    }

    /// Sets an attribute (replacing one of the same name).
    pub fn set(&mut self, el: El, key: &str, value: impl Into<String>) {
        let value = value.into();
        let attrs = &mut self.nodes[el.0].attributes;
        match attrs.iter_mut().find(|a| a.0 == key) {
            Some(a) => a.1 = value,
            None => attrs.push((key.into(), value)),
        }
    }

    pub fn get(&self, el: El, key: &str) -> Option<&str> {
        self.nodes[el.0].attributes.iter().find(|a| a.0 == key).map(|a| a.1.as_str())
    }

    pub fn add(&mut self, parent: El, child: El) -> El {
        self.nodes[parent.0].children.push(child);
        child
    }

    pub fn add_all(&mut self, parent: El, children: &[El]) {
        self.nodes[parent.0].children.extend_from_slice(children);
    }

    /// A child holding only text.
    pub fn add_text(&mut self, parent: El, name: &str, text: &str) -> El {
        let el = self.make_text(name, &[], text);
        self.add(parent, el)
    }

    /// A new child element.
    pub fn element(&mut self, parent: El, name: &str, attributes: &[(&str, String)]) -> El {
        let el = self.make(name, attributes);
        self.add(parent, el)
    }

    /// The whole document: the XML declaration, an optional doctype and `root`, indented by four spaces.
    pub fn document(&self, root: El, doctype: Option<&str>) -> String {
        let mut out = String::from("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
        if let Some(d) = doctype { out += &format!("<!DOCTYPE {d}>\n"); }
        self.write(root, &mut out, 0);
        out
    }

    fn write(&self, el: El, out: &mut String, depth: usize) {
        let node = &self.nodes[el.0];
        let pad = "    ".repeat(depth);
        out.push_str(&pad);
        out.push('<');
        out.push_str(&node.name);
        for (k, v) in &node.attributes {
            out.push_str(&format!(" {k}=\"{}\"", escape(v, true)));
        }
        if node.children.is_empty() && node.text.is_none() {
            out.push_str("/>\n");
            return;
        }
        out.push('>');
        if let Some(t) = &node.text { out.push_str(&escape(t, false)); }
        if node.children.is_empty() {
            out.push_str(&format!("</{}>\n", node.name));
            return;
        }
        out.push('\n');
        for &c in &node.children { self.write(c, out, depth + 1); }
        out.push_str(&pad);
        out.push_str(&format!("</{}>\n", node.name));
    }
}

/// Text made safe for XML; characters XML 1.0 can't hold at all (most control characters) are dropped.
pub fn escape(s: &str, attribute: bool) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' if attribute => out.push_str("&quot;"),
            '\n' if attribute => out.push_str("&#10;"),
            '\r' => out.push_str(if attribute { "&#13;" } else { "\r" }),
            '\t' => out.push_str(if attribute { "&#9;" } else { "\t" }),
            _ => {
                let v = c as u32;
                if v < 0x20 && v != 0x0A { continue; }
                if v == 0xFFFE || v == 0xFFFF { continue; }
                out.push(c);
            }
        }
    }
    out
}
