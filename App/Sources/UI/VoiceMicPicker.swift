import EditorCore
import SwiftUI

struct VoiceMicPicker: View {
    let current: VoiceMic
    var channel: String? = nil
    let choose: (VoiceMic) -> Void

    var body: some View {
        Menu {
            Picker("Microphone profile", selection: Binding(get: { current }, set: choose)) {
                ForEach(VoiceMic.allCases, id: \.self) { mic in
                    Label(mic.title, systemImage: mic.symbol).tag(mic)
                }
            }
            .pickerStyle(.inline)
        } label: {
            let profile = Label(current.title, systemImage: current.symbol)
                .foregroundStyle(Studio.sky)
            ViewThatFits(in: .horizontal) {
                HStack { Text("Mic profile"); Spacer(minLength: 0); profile }
                VStack(alignment: .leading, spacing: 2) { Text("Mic profile"); profile }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(Studio.card)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(channel.map { "Microphone profile on \($0)" } ?? "Microphone profile")
        .accessibilityValue(current.title)
        .accessibilityHint(current.summary)
        .accessibilityIdentifier(channel.map { "mixer.microphone.\($0)" } ?? "audio.microphone")
    }
}
