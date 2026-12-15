import XCTest
@testable import EditorCore

final class ZZDebugTests: VoiceEnhanceTests {
    func testDebugSwitch() {
        let t = self

        let input: [Float] = (0..<Int(2 * rate)).map { i in
            let t = Double(i) / rate
            return Float(0.2 * sin(2 * .pi * 220 * t) + 0.1 * sin(2 * .pi * 660 * t))
        }
        for variant in 0..<3 {
            let e = t.enhancer(0)
            let y = t.run(e, input) { ($0 / 9) % 2 == 0 ? 0 : (variant == 2 ? 0.2 : 1) }[0]
            var top: [(Double, Int)] = []
            for i in Int(0.3 * rate)..<(y.count - 2) {
                let r = abs(Double(y[i + 2]) - 2 * Double(y[i + 1]) + Double(y[i]))
                top.append((r, i))
            }
            top.sort { $0.0 > $1.0 }
            print("variant", variant, top.prefix(8).map { ($0.0, $0.1, ($0.1 / 512 / 9) % 2, $0.1 % (512 * 9)) })
        }
    }
}
