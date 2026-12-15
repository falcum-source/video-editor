import Foundation

// The bytes of a 3GPP timed text ("tx3g", mov_text) track: the format a soft subtitle track and a chapter track
// use in .mp4 and .mov files. The engine wraps them in CMSampleBuffers for AVAssetWriter. Spec: 3GPP TS 26.245.

public enum TimedText {
    /// One sample of the track: its text ("" for nothing shown) and when.
    public struct Sample: Hashable, Sendable {
        public var text: String
        public var range: TimeRange
        public init(text: String, range: TimeRange) { self.text = text; self.range = range }
    }

    /// Samples that cover the whole window, end to end, as a text track must: each cue's text, cut where the next
    /// one starts (samples can't overlap), with empty samples in the gaps. Cues outside the window are left out.
    public static func samples(_ cues: [(text: String, range: TimeRange)], window: TimeRange) -> [Sample] {
        guard window.duration > .zero else { return [] }
        let sorted = cues.filter { $0.range.end > window.start && $0.range.start < window.end && $0.range.duration > .zero }
            .sorted { $0.range.start < $1.range.start }
        var out: [Sample] = []
        var cursor = window.start
        for (i, cue) in sorted.enumerated() {
            let start = max(cue.range.start, cursor)
            var end = min(cue.range.end, window.end)
            if i + 1 < sorted.count { end = min(end, max(sorted[i + 1].range.start, start)) }
            guard end > start else { continue }
            if start > cursor { out.append(Sample(text: "", range: TimeRange(start: cursor, end: start))) }
            out.append(Sample(text: cue.text, range: TimeRange(start: start, end: end)))
            cursor = end
        }
        if cursor < window.end { out.append(Sample(text: "", range: TimeRange(start: cursor, end: window.end))) }
        return out
    }

    /// A sample's data: the text's length in UTF-8 bytes (16 bits, big-endian), then the text. Longer texts are
    /// cut (on a character) to 65 535 bytes.
    public static func sampleData(_ text: String) -> [UInt8] {
        var bytes = Array(text.utf8)
        if bytes.count > Int(UInt16.max) {
            var cut = ""
            for ch in text {
                if cut.utf8.count + String(ch).utf8.count > Int(UInt16.max) { break }
                cut.append(ch)
            }
            bytes = Array(cut.utf8)
        }
        return be16(UInt16(bytes.count)) + bytes
    }

    /// The "tx3g" sample description (with its size and type header): white text on nothing, centred at the
    /// bottom of a box the size of the picture, in the default sans-serif font.
    public static func sampleDescription(width: Int, height: Int, fontSize: Int? = nil) -> [UInt8] {
        let w = Int16(clamping: width), h = Int16(clamping: height)
        let size = UInt8(clamping: fontSize ?? max(12, height / 18))
        var body: [UInt8] = []
        body += [0, 0, 0, 0, 0, 0]                      // reserved
        body += be16(1)                                 // data reference index
        body += be32(0)                                 // display flags
        body += [1]                                     // horizontal justification: centre
        body += [UInt8(bitPattern: -1)]                 // vertical justification: bottom
        body += [0, 0, 0, 0]                            // background colour: none
        body += be16(0) + be16(0) + be16(UInt16(bitPattern: h)) + be16(UInt16(bitPattern: w))   // text box
        // Default style: every character, font 1, plain, the size, opaque white.
        body += be16(0) + be16(0) + be16(1) + [0, size] + [255, 255, 255, 255]
        let name = Array("Sans-Serif".utf8)
        let ftab = be16(1) + be16(1) + [UInt8(name.count)] + name
        body += be32(UInt32(8 + ftab.count)) + Array("ftab".utf8) + ftab
        return be32(UInt32(8 + body.count)) + Array("tx3g".utf8) + body
    }

    static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    static func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
}
