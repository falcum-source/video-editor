//! A whole XML file read into memory, as in Core/Sources/EditorCore/Import/XMLTree.swift: interchange files are
//! small (a few megabytes at most), and walking a tree is far simpler than reacting to parser events.
//!
//! The reader is a small strict one, enough for FCPXML and Final Cut Pro 7 XML: elements, attributes, text, CDATA,
//! comments, the declaration and the DOCTYPE (skipped: interchange files never need its entities, and resolving
//! outside ones could read other files). Anything not well formed is refused, as Foundation's parser does.

use super::ImportError;

#[derive(Clone, Debug, Default, PartialEq)]
pub struct XmlNode {
    pub name: String,
    pub attributes: Vec<(String, String)>,
    pub children: Vec<XmlNode>,
    /// The text directly inside this element (not its children's), whitespace included.
    pub text: String,
}

impl XmlNode {
    pub fn attr(&self, key: &str) -> Option<&str> {
        self.attributes.iter().find(|(k, _)| k == key).map(|(_, v)| v.as_str())
    }
    pub fn child(&self, name: &str) -> Option<&XmlNode> { self.children.iter().find(|c| c.name == name) }
    pub fn children_named<'a>(&'a self, name: &'a str) -> impl Iterator<Item = &'a XmlNode> + 'a {
        self.children.iter().filter(move |c| c.name == name)
    }
    /// The trimmed text of a child element, e.g. `<name>A</name>`.
    pub fn value(&self, name: &str) -> Option<String> { self.child(name).map(|c| c.text.trim().to_string()) }
    /// Follows a path of child names, e.g. `["rate", "timebase"]`.
    pub fn path(&self, names: &[&str]) -> Option<&XmlNode> {
        let mut node = self;
        for name in names { node = node.child(name)?; }
        Some(node)
    }
    /// The first element with this name at any depth, this one included, in document order.
    pub fn first(&self, name: &str) -> Option<&XmlNode> {
        if self.name == name { return Some(self); }
        self.children.iter().find_map(|c| c.first(name))
    }
    /// Every element with this name at any depth, this one included, in document order.
    pub fn all<'a>(&'a self, name: &str, out: &mut Vec<&'a XmlNode>) {
        if self.name == name { out.push(self); }
        for child in &self.children { child.all(name, out); }
    }
}

fn bad(what: &str) -> ImportError { ImportError::Unreadable(what.to_string()) }

/// Reads a whole document; its root element.
pub fn parse(data: &[u8]) -> Result<XmlNode, ImportError> {
    let text = std::str::from_utf8(data).map_err(|_| bad("The file isn't UTF-8 text."))?;
    let text = text.strip_prefix('\u{FEFF}').unwrap_or(text);
    // XML reads every line ending as a line feed.
    let text = text.replace("\r\n", "\n").replace('\r', "\n");
    Parser { s: &text, pos: 0 }.document()
}

struct Parser<'a> { s: &'a str, pos: usize }

impl Parser<'_> {
    fn rest(&self) -> &str { &self.s[self.pos..] }
    fn starts(&self, p: &str) -> bool { self.rest().starts_with(p) }
    /// Skips past the next `end`, or fails at the end of the file.
    fn skip_past(&mut self, end: &str, what: &str) -> Result<(), ImportError> {
        let i = self.rest().find(end).ok_or_else(|| bad(what))?;
        self.pos += i + end.len();
        Ok(())
    }
    fn skip_space(&mut self) {
        let n = self.rest().len() - self.rest().trim_start_matches([' ', '\t', '\n']).len();
        self.pos += n;
    }

    fn document(mut self) -> Result<XmlNode, ImportError> {
        let mut stack: Vec<XmlNode> = vec![];
        let mut root: Option<XmlNode> = None;
        while self.pos < self.s.len() {
            if self.starts("<?xml ") {
                let start = self.pos;
                self.skip_past("?>", "An unfinished XML declaration.")?;
                check_declaration(&self.s[start..self.pos])?;
            } else if self.starts("<?") {
                self.skip_past("?>", "An unfinished processing instruction.")?;
            } else if self.starts("<!--") {
                self.skip_past("-->", "An unfinished comment.")?;
            } else if self.starts("<![CDATA[") {
                self.pos += 9;
                let i = self.rest().find("]]>").ok_or_else(|| bad("An unfinished CDATA section."))?;
                let block = &self.s[self.pos..self.pos + i];
                let top = stack.last_mut().ok_or_else(|| bad("Text outside the document's element."))?;
                top.text.push_str(block);
                self.pos += i + 3;
            } else if self.starts("<!") {
                if !stack.is_empty() || root.is_some() { return Err(bad("A declaration inside the document.")); }
                self.doctype()?;
            } else if self.starts("</") {
                self.pos += 2;
                let name = self.name()?;
                self.skip_space();
                if !self.starts(">") { return Err(bad("A broken end tag.")); }
                self.pos += 1;
                let node = stack.pop().ok_or_else(|| bad("An end tag with no start."))?;
                if node.name != name { return Err(bad(&format!("</{name}> doesn't close <{}>.", node.name))); }
                match stack.last_mut() {
                    Some(parent) => parent.children.push(node),
                    None => root = Some(node),
                }
            } else if self.starts("<") {
                if root.is_some() { return Err(bad("Extra content at the end of the document.")); }
                self.pos += 1;
                let (node, closed) = self.start_tag()?;
                if closed {
                    match stack.last_mut() {
                        Some(parent) => parent.children.push(node),
                        None => root = Some(node),
                    }
                } else {
                    stack.push(node);
                }
            } else {
                let end = self.rest().find('<').map_or(self.s.len(), |i| self.pos + i);
                let raw = &self.s[self.pos..end];
                self.pos = end;
                match stack.last_mut() {
                    Some(top) => top.text.push_str(&unescape(raw)?),
                    None if raw.trim_matches([' ', '\t', '\n']).is_empty() => {}
                    None => return Err(bad("Text outside the document's element.")),
                }
            }
        }
        if !stack.is_empty() { return Err(bad("The file ends before its elements do.")); }
        root.ok_or_else(|| bad("not XML"))
    }

    /// `<!DOCTYPE …>` with an optional `[…]` part, skipped.
    fn doctype(&mut self) -> Result<(), ImportError> {
        let mut depth = 0;
        let mut quote: Option<char> = None;
        for (i, c) in self.rest().char_indices() {
            match (quote, c) {
                (Some(q), c) if c == q => quote = None,
                (Some(_), _) => {}
                (None, '"' | '\'') => quote = Some(c),
                (None, '[') => depth += 1,
                (None, ']') => depth -= 1,
                (None, '>') if depth <= 0 => { self.pos += i + 1; return Ok(()); }
                _ => {}
            }
        }
        Err(bad("An unfinished DOCTYPE."))
    }

    fn name(&mut self) -> Result<String, ImportError> {
        let len = self.rest().find(|c: char| c.is_whitespace() || matches!(c, '/' | '>' | '=' | '<' | '"' | '\''))
            .unwrap_or(self.rest().len());
        if len == 0 { return Err(bad("A tag without a name.")); }
        let name = self.rest()[..len].to_string();
        self.pos += len;
        Ok(name)
    }

    /// After `<`: the element and whether it closed itself (`/>`).
    fn start_tag(&mut self) -> Result<(XmlNode, bool), ImportError> {
        let mut node = XmlNode { name: self.name()?, ..Default::default() };
        loop {
            self.skip_space();
            if self.starts("/>") { self.pos += 2; return Ok((node, true)); }
            if self.starts(">") { self.pos += 1; return Ok((node, false)); }
            if self.pos >= self.s.len() { return Err(bad("An unfinished tag.")); }
            let key = self.name()?;
            self.skip_space();
            if !self.starts("=") { return Err(bad("An attribute without a value.")); }
            self.pos += 1;
            self.skip_space();
            let quote = self.rest().chars().next().filter(|c| *c == '"' || *c == '\'').ok_or_else(|| bad("An attribute value without quotes."))?;
            self.pos += 1;
            let end = self.rest().find(quote).ok_or_else(|| bad("An unfinished attribute value."))?;
            let raw = &self.s[self.pos..self.pos + end];
            if raw.contains('<') { return Err(bad("A '<' in an attribute value.")); }
            self.pos += end + 1;
            // Line breaks and tabs in an attribute's value read as spaces.
            let value = unescape(&raw.replace(['\n', '\t'], " "))?;
            if node.attr(&key).is_some() { return Err(bad("An attribute given twice.")); }
            node.attributes.push((key, value));
        }
    }
}

/// The declaration must give a version 1.x, such as "1.0".
fn check_declaration(decl: &str) -> Result<(), ImportError> {
    let version = decl.split_once("version").map(|(_, rest)| rest.trim_start_matches([' ', '\t', '\n']))
        .and_then(|rest| rest.strip_prefix('=')).map(|rest| rest.trim_start_matches([' ', '\t', '\n']))
        .and_then(|rest| {
            let quote = rest.chars().next().filter(|c| *c == '"' || *c == '\'')?;
            rest[1..].split(quote).next()
        });
    // XML 1.x, as libxml2 takes it: "1." and any digits.
    match version.and_then(|v| v.strip_prefix("1.")) {
        Some(minor) if minor.bytes().all(|b| b.is_ascii_digit()) => Ok(()),
        _ => Err(bad("The XML declaration doesn't give version 1.x.")),
    }
}

/// Text with its `&…;` references turned into the characters they stand for.
fn unescape(raw: &str) -> Result<String, ImportError> {
    if !raw.contains('&') { return Ok(raw.to_string()); }
    let mut out = String::with_capacity(raw.len());
    let mut rest = raw;
    while let Some(i) = rest.find('&') {
        out.push_str(&rest[..i]);
        rest = &rest[i + 1..];
        let end = rest.find(';').ok_or_else(|| bad("A '&' that starts no reference."))?;
        let name = &rest[..end];
        let c = match name {
            "lt" => '<',
            "gt" => '>',
            "amp" => '&',
            "quot" => '"',
            "apos" => '\'',
            _ => {
                let number = if let Some(hex) = name.strip_prefix("#x") {
                    u32::from_str_radix(hex, 16).ok()
                } else if let Some(dec) = name.strip_prefix('#') {
                    dec.parse::<u32>().ok()
                } else {
                    None
                };
                number.and_then(char::from_u32).filter(|c| *c != '\0')
                    .ok_or_else(|| bad(&format!("The reference &{name}; isn't known.")))?
            }
        };
        out.push(c);
        rest = &rest[end + 1..];
    }
    out.push_str(rest);
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_elements_text_and_references() {
        let root = parse(br#"<?xml version="1.0"?><!DOCTYPE x [<!ENTITY a "b">]><a k="1 &amp; 2"><!-- no -->
            <b>x &lt; y</b><c><![CDATA[<raw>]]></c><d/></a>"#).unwrap();
        assert_eq!(root.name, "a");
        assert_eq!(root.attr("k"), Some("1 & 2"));
        assert_eq!(root.value("b").as_deref(), Some("x < y"));
        assert_eq!(root.value("c").as_deref(), Some("<raw>"));
        assert!(root.child("d").is_some());
        assert_eq!(root.path(&["b"]).map(|n| n.name.as_str()), Some("b"));
        let mut all = vec![];
        root.all("d", &mut all);
        assert_eq!(all.len(), 1);
    }

    #[test]
    fn refuses_what_isnt_well_formed() {
        for text in ["<?xml version=\"-1.0\"?><a/>", "<a>", "<a></b>", "<a><b></a>", "nothing", "<a x=1/>", "<a>&nope;</a>", "<a/><b/>", ""] {
            assert!(parse(text.as_bytes()).is_err(), "{text}");
        }
    }
}
