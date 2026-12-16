import EditorCore

/// All draws of a given effect kind share the same allowed ranges. Keep
/// just those constants, never the last frame, parameters or timeline.
/// The current snapshot and clock belong to this one draw only.
struct EffectSample: Sendable {
    private static let bounds = Dictionary(uniqueKeysWithValues: EffectKind.allCases.map { kind in
        (kind, Dictionary(uniqueKeysWithValues: kind.parameters.map { ($0.key, $0.range) }))
    })

    private let effect: Effect
    private let time: Time
    private let ranges: [String: ClosedRange<Double>]

    init(_ effect: Effect, at time: Time) {
        self.effect = effect
        self.time = time
        ranges = Self.bounds[effect.kind] ?? [:]
    }

    func callAsFunction(_ key: String, at other: Time? = nil) -> Double {
        let frame = other ?? time
        if let value = effect.parameters[key]?.value(at: frame), let range = ranges[key], range.contains(value) {
            return value
        }
        // Core handles missing values, malformed input and overshooting curves.
        return effect.value(key, at: frame)
    }
}
