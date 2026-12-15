import Foundation

/// A colour look-up table read from (or written as) an Adobe / Resolve `.cube` file.
///
/// A 3D table maps every colour to a new one; a 1D table maps each channel on its own. Values are kept as written;
/// `domainMin` / `domainMax` say which input colours the table covers (0…1 for nearly every file).
public struct CubeLUT: Hashable, Sendable {
    public enum Kind: String, Hashable, Codable, Sendable { case oneD, threeD }

    /// The largest 3D table read (65 is the largest size in common use; larger ones are rare and very big).
    public static let max3DSize = 65
    /// The largest 1D table read.
    public static let max1DSize = 65_536

    public var title: String?
    public var kind: Kind
    /// Entries per side (3D: size³ entries in all; 1D: size entries).
    public var size: Int
    /// The input colour at the table's first entry, per channel.
    public var domainMin: SIMD3<Double>
    /// The input colour at the table's last entry, per channel (each above its minimum).
    public var domainMax: SIMD3<Double>
    /// RGB triples, as many as entries. 3D: red changes fastest, then green, then blue (the file's order).
    public var values: [Float]

    public init(title: String? = nil, kind: Kind, size: Int, domainMin: SIMD3<Double> = .init(repeating: 0),
                domainMax: SIMD3<Double> = .init(repeating: 1), values: [Float]) {
        self.title = title; self.kind = kind; self.size = size
        self.domainMin = domainMin; self.domainMax = domainMax; self.values = values
    }

    /// Entries in the table.
    public var entryCount: Int { kind == .threeD ? size * size * size : size }

    // MARK: Making one

    /// A 3D table made by running a colour function over an even grid of 0…1 colours.
    public static func generate(size: Int, title: String? = nil,
                                _ transform: (SIMD3<Double>) -> SIMD3<Double>) -> CubeLUT {
        let n = max(2, size)
        var values = [Float]()
        values.reserveCapacity(n * n * n * 3)
        let step = 1 / Double(n - 1)
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    let out = transform(SIMD3(Double(r) * step, Double(g) * step, Double(b) * step))
                    values.append(Float(out.x)); values.append(Float(out.y)); values.append(Float(out.z))
                }
            }
        }
        return CubeLUT(title: title, kind: .threeD, size: n, values: values)
    }

    // MARK: Using one

    /// The table's colour for an input colour: trilinear for a 3D table, linear per channel for a 1D one. Inputs
    /// outside the domain take the nearest edge.
    public func apply(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        let span = domainMax - domainMin
        var p = (rgb - domainMin) / span
        p = p.clamped(lowerBound: .init(repeating: 0), upperBound: .init(repeating: 1)) * Double(size - 1)
        switch kind {
        case .oneD:
            var out = SIMD3<Double>()
            for c in 0..<3 {
                let i0 = min(Int(p[c]), size - 2), f = p[c] - Double(i0)
                let a = Double(values[i0 * 3 + c]), b = Double(values[(i0 + 1) * 3 + c])
                out[c] = a + (b - a) * f
            }
            return out
        case .threeD:
            let r0 = min(Int(p.x), size - 2), g0 = min(Int(p.y), size - 2), b0 = min(Int(p.z), size - 2)
            let fr = p.x - Double(r0), fg = p.y - Double(g0), fb = p.z - Double(b0)
            func at(_ r: Int, _ g: Int, _ b: Int) -> SIMD3<Double> {
                let i = ((b * size + g) * size + r) * 3
                return SIMD3(Double(values[i]), Double(values[i + 1]), Double(values[i + 2]))
            }
            func mix(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ t: Double) -> SIMD3<Double> { a + (b - a) * t }
            let c00 = mix(at(r0, g0, b0), at(r0 + 1, g0, b0), fr)
            let c10 = mix(at(r0, g0 + 1, b0), at(r0 + 1, g0 + 1, b0), fr)
            let c01 = mix(at(r0, g0, b0 + 1), at(r0 + 1, g0, b0 + 1), fr)
            let c11 = mix(at(r0, g0 + 1, b0 + 1), at(r0 + 1, g0 + 1, b0 + 1), fr)
            return mix(mix(c00, c10, fg), mix(c01, c11, fg), fb)
        }
    }

    /// The table as Core Image's colour cube wants it: `side`³ RGBA floats, red fastest, for inputs 0…1. A 3D table
    /// of that size over 0…1 is copied as it is; anything else (a 1D table, another domain or size) is sampled.
    public func colorCubeData(side: Int) -> [Float] {
        let n = max(2, side)
        var out = [Float]()
        out.reserveCapacity(n * n * n * 4)
        if kind == .threeD, size == n, domainMin == .init(repeating: 0), domainMax == .init(repeating: 1) {
            for i in 0..<(n * n * n) {
                out.append(values[i * 3]); out.append(values[i * 3 + 1]); out.append(values[i * 3 + 2]); out.append(1)
            }
            return out
        }
        let step = 1 / Double(n - 1)
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    let c = apply(SIMD3(Double(r) * step, Double(g) * step, Double(b) * step))
                    out.append(Float(c.x)); out.append(Float(c.y)); out.append(Float(c.z)); out.append(1)
                }
            }
        }
        return out
    }

    // MARK: Text

    /// The table as `.cube` text.
    public func cubeText() -> String {
        var lines: [String] = []
        if let title { lines.append("TITLE \"\(title.replacingOccurrences(of: "\"", with: "'"))\"") }
        lines.append(kind == .threeD ? "LUT_3D_SIZE \(size)" : "LUT_1D_SIZE \(size)")
        if domainMin != .init(repeating: 0) || domainMax != .init(repeating: 1) {
            lines.append("DOMAIN_MIN \(domainMin.x) \(domainMin.y) \(domainMin.z)")
            lines.append("DOMAIN_MAX \(domainMax.x) \(domainMax.y) \(domainMax.z)")
        }
        var text = lines.joined(separator: "\n") + "\n"
        text.reserveCapacity(text.utf8.count + values.count * 9)
        for i in 0..<entryCount {
            text += "\(CubeLUT.number(values[i * 3])) \(CubeLUT.number(values[i * 3 + 1])) \(CubeLUT.number(values[i * 3 + 2]))\n"
        }
        return text
    }

    private static func number(_ v: Float) -> String {
        // Six decimals is the precision the format is normally written with.
        let s = String(format: "%.6f", Double(v))
        return s == "-0.000000" ? "0.000000" : s
    }

    /// Reads `.cube` text: `TITLE`, `LUT_1D_SIZE` or `LUT_3D_SIZE`, `DOMAIN_MIN` / `DOMAIN_MAX` (or Resolve's
    /// `LUT_1D_INPUT_RANGE` / `LUT_3D_INPUT_RANGE`), `#` comments, then one `r g b` line per entry. Other keywords
    /// some programs add are skipped.
    public static func parse(_ text: String) throws -> CubeLUT {
        var title: String?
        var size1D: Int?, size3D: Int?
        var domainMin = SIMD3<Double>(repeating: 0), domainMax = SIMD3<Double>(repeating: 1)
        var values: [Float] = []
        var expected = 0
        var lineNumber = 0
        var dataStarted = false

        func fail(_ message: String) -> CubeLUTError { CubeLUTError(line: lineNumber, message) }

        func numbers(_ parts: ArraySlice<Substring>, count: Int, keyword: Substring) throws -> [Double] {
            guard parts.count == count else {
                throw fail("\(keyword) needs \(count) number\(count == 1 ? "" : "s").")
            }
            return try parts.map {
                guard let v = Double($0), v.isFinite else { throw fail("\"\($0)\" after \(keyword) isn't a number.") }
                return v
            }
        }

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }) {
            lineNumber += 1
            var line = rawLine[...]
            if lineNumber == 1, line.first == "\u{FEFF}" { line = line.dropFirst() }
            // TITLE keeps everything after it (a quoted name may hold a #).
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if trimmed.hasPrefix("TITLE") {
                guard !dataStarted else { throw fail("TITLE comes after the table's numbers.") }
                var name = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if name.hasPrefix("\""), let end = name.dropFirst().firstIndex(of: "\"") {
                    name = String(name[name.index(after: name.startIndex)..<end])
                }
                title = name
                continue
            }
            if let hash = line.firstIndex(of: "#") { line = line[..<hash] }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = parts.first else { continue }

            if let c = first.first, c.isLetter {
                guard !dataStarted else { throw fail("\(first) comes after the table's numbers.") }
                let rest = parts.dropFirst()
                switch first {
                case "LUT_1D_SIZE", "LUT_3D_SIZE":
                    let is3D = first == "LUT_3D_SIZE"
                    guard rest.count == 1, let n = Int(rest.first!) else { throw fail("\(first) needs one whole number.") }
                    guard size1D == nil, size3D == nil else { throw fail("The table's size is given twice.") }
                    let limit = is3D ? max3DSize : max1DSize
                    guard n >= 2, n <= limit else {
                        throw fail("\(first) \(n) isn't supported (2 to \(limit)).")
                    }
                    if is3D { size3D = n; expected = n * n * n } else { size1D = n; expected = n }
                    values.reserveCapacity(expected * 3)
                case "DOMAIN_MIN":
                    let v = try numbers(rest, count: 3, keyword: first)
                    domainMin = SIMD3(v[0], v[1], v[2])
                case "DOMAIN_MAX":
                    let v = try numbers(rest, count: 3, keyword: first)
                    domainMax = SIMD3(v[0], v[1], v[2])
                case "LUT_1D_INPUT_RANGE", "LUT_3D_INPUT_RANGE":
                    let v = try numbers(rest, count: 2, keyword: first)
                    domainMin = SIMD3(repeating: v[0]); domainMax = SIMD3(repeating: v[1])
                default:
                    // LUT_IN_VIDEO_RANGE and other makers' own keywords: not needed to read the table.
                    break
                }
                continue
            }

            guard expected > 0 else { throw fail("Numbers come before LUT_3D_SIZE or LUT_1D_SIZE.") }
            dataStarted = true
            guard parts.count == 3 else { throw fail("Each line of the table needs 3 numbers (red, green, blue).") }
            guard values.count < expected * 3 else {
                throw fail("The table has more than the \(expected) lines its size says.")
            }
            for part in parts {
                guard let v = Float(part), v.isFinite else { throw fail("\"\(part)\" isn't a number.") }
                values.append(v)
            }
        }

        lineNumber = 0
        guard expected > 0 else { throw CubeLUTError(line: nil, "This isn't a .cube file: it has no LUT_3D_SIZE or LUT_1D_SIZE.") }
        guard values.count == expected * 3 else {
            throw CubeLUTError(line: nil, "The table has \(values.count / 3) lines; its size needs \(expected).")
        }
        for c in 0..<3 where !(domainMin[c] < domainMax[c]) {
            throw CubeLUTError(line: nil, "DOMAIN_MIN must be below DOMAIN_MAX in every channel.")
        }
        return CubeLUT(title: title?.isEmpty == true ? nil : title, kind: size3D != nil ? .threeD : .oneD,
                       size: size3D ?? size1D ?? 2, domainMin: domainMin, domainMax: domainMax, values: values)
    }
}

/// Why a `.cube` file couldn't be read, in words for the user.
public struct CubeLUTError: Error, LocalizedError, Hashable, Sendable {
    /// The file's line (from 1), when the problem is on one.
    public var line: Int?
    public var message: String

    public init(line: Int?, _ message: String) { self.line = line; self.message = message }

    public var errorDescription: String? {
        line.map { "Line \($0): \(message)" } ?? message
    }
}
