import EditorCore
import SwiftUI

struct GradeScopes: View {
    let model: EditorModel
    @State private var scopes: ScopeImages?
    @State private var kind = ScopeKind.waveform
    @State private var expanded = false

    private var image: CGImage? {
        switch kind {
        case .waveform: return scopes?.waveform
        case .parade: return scopes?.parade
        case .histogram: return scopes?.histogram
        case .vectorscope: return scopes?.vectorscope
        }
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            Picker("Scope", selection: $kind) {
                ForEach(ScopeKind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .frame(minHeight: 44)
            .accessibilityLabel("Scope type")
            .accessibilityIdentifier("grade.scopeType")
            ZStack {
                Rectangle().fill(.black)
                scopeGrid
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                } else {
                    Text("Waiting for a frame").font(.caption).foregroundStyle(.secondary)
                }
            }
            .aspectRatio(kind == .vectorscope ? 1 : 1.65, contentMode: .fit)
            .frame(maxHeight: 195)
            .overlay(alignment: .bottomLeading) {
                if scopes?.toneMapped == true {
                    Text("HDR → Rec. 709")
                        .font(.caption2).foregroundStyle(.white)
                        .padding(3).background(.black.opacity(0.8))
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(kind.title)
            .accessibilityValue(scopes?.toneMapped == true ? "HDR shown in Rec. 709" : "")
        } label: {
            Label("Scopes", systemImage: "waveform.path.ecg").frame(minHeight: 44)
        }
        .onReceive(model.$scopes) { images in
            if scopes?.made != images?.made { scopes = images }
        }
        .onAppear { if expanded { model.showScopes([kind]) } }
        .onChange(of: expanded) { _, open in model.showScopes(open ? [kind] : []) }
        .onChange(of: kind) { _, chosen in if expanded { model.showScopes([chosen]) } }
        .onDisappear { if expanded { model.showScopes([]) } }
    }

    private var scopeGrid: some View {
        Canvas { context, size in
            var lines = Path()
            let columns = kind == .parade ? 3 : 4
            for i in 1..<columns {
                let x = size.width * CGFloat(i) / CGFloat(columns)
                lines.move(to: CGPoint(x: x, y: 0))
                lines.addLine(to: CGPoint(x: x, y: size.height))
            }
            for i in 1..<4 {
                let y = size.height * CGFloat(i) / 4
                lines.move(to: CGPoint(x: 0, y: y))
                lines.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(lines, with: .color(.white.opacity(0.25)), lineWidth: 1)
            if kind == .vectorscope, let side = scopes?.vectorscopeSide, side > 1 {
                let targets: [SIMD3<Double>] = [[1,0,0], [1,1,0], [0,1,0], [0,1,1], [0,0,1], [1,0,1]]
                for rgb in targets {
                    let target = ScopeAnalysis.vectorTarget(rgb * 0.75, side: side)
                    let x = size.width * target.x / Double(side - 1)
                    let y = size.height * target.y / Double(side - 1)
                    let dot = Path(ellipseIn: CGRect(x: x - 3, y: y - 3, width: 6, height: 6))
                    let colour = Color(red: rgb.x, green: rgb.y, blue: rgb.z)
                    context.stroke(dot, with: .color(colour), lineWidth: 1)
                }
            }
        }
    }
}
