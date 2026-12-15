import EditorCore
import SwiftUI

struct VoiceMicPicker: View {
    @ObservedObject var model: EditorModel
    let clipID: UUID
    let effect: AudioEffect

    var body: some View {
        Picker("Microphone", selection: Binding(
            get: { effect.voiceMic ?? .general },
            set: { model.setVoiceMic($0, of: effect.id, in: clipID) }
        )) {
            ForEach(VoiceMic.allCases, id: \.self) { mic in
                Label(mic.title, systemImage: mic.symbol).tag(mic)
            }
        }
        .pickerStyle(.menu)
        .frame(minHeight: 44)
        .accessibilityHint((effect.voiceMic ?? .general).summary)
    }
}
