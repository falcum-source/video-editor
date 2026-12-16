#if DEBUG
import EditorCore
import UIKit

/// Only for -demo -demoGameDialogue. All images and timings are generated
/// locally. The tone provides a timeline source without speech permissions.
@MainActor
enum GameDialogueDemo {
    static let rate = FrameRate.fps60
    static let words: [TranscribedWord] = {
        let cues: [(String, Int64, Int64, Int)] = [
            ("Déjà", 0, 22, 0), ("vu...", 24, 30, 0),
            ("You", 66, 18, 1), ("too?", 86, 28, 1),
            ("Lights", 120, 21, 0), ("out!", 143, 22, 0),
            ("Hear", 225, 22, 1), ("that?", 250, 30, 1),
            ("I'm", 290, 16, 0), ("leavin'!", 308, 30, 0),
            ("Wait!", 342, 30, 1),
            ("On", 402, 15, 1), ("three...", 420, 31, 1),
            ("Go!", 460, 27, 0)
        ]
        return cues.map { text, start, count, speaker in
            TranscribedWord(text: text, start: rate.time(ofFrame: start), duration: rate.time(ofFrame: count),
                            speaker: speaker)
        }
    }()

    static func make(in store: ProjectStore) async throws -> Project {
        let settings = ProjectSettings(width: 1280, height: 720, frameRate: rate)
        var project = try store.create(name: "Night signal", settings: settings)
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let subjects = ProcessInfo.processInfo.arguments.contains("-demoDialogueSubjects")
        let sky = scratch.appendingPathComponent(subjects ? "Lookout.mov" : "Lookout.png")
        let tone = scratch.appendingPathComponent("Signal.m4a")
        if subjects {
            try await DialogueDemoSubjects.make(at: sky, landscape: landscape())
        } else {
            try landscape().write(to: sky)
        }
        try SampleMedia.makeTone(at: tone, seconds: 9, frequency: 110)
        let image = try await library.importFile(at: sky, name: "Lookout")
        let signal = try await library.importFile(at: tone, name: "Signal")
        project.media = [image, signal]
        guard let v = project.videoTracks.first?.id, let a = project.audioTracks.first?.id else {
            throw SampleMedia.Failure.cannotWrite
        }
        let picture = try project.insert(media: image.id, inTrack: v, at: .zero)
        try project.trimEnd(picture.id, to: Time(seconds: 9))
        let sound = try project.insert(media: signal.id, inTrack: a, at: .zero)
        try project.adjust(sound.id) { $0.volume = 0.02 }

        let style = GameDialogue.preset.style
        let lines = GameDialogue.lines(words, style: style, frameRate: rate)
        let track = try project.addCaptions(timed: lines, style: style)
        GameDialogue.finish(in: &project, trackID: track, style: style)
        if subjects, let first = project.track(track)?.clips.first {
            // Only the opening line has manual motion. Tracking it must ask
            // before replacing these keys. Keep the initial view bottom-centred.
            for (time, x, y) in [(first.start, -0.04, 0.28), (rate.time(ofFrame: 44), 0.0, 0.30)] {
                try project.setKeyframe(.x, of: first.id, at: time, value: x)
                try project.setKeyframe(.y, of: first.id, at: time, value: y)
            }
        }
        try store.save(project)
        let transcripts = TranscriptStore(folder: store.folder(project.id).appendingPathComponent("Transcripts"),
                                          media: project.media)
        try transcripts.save(Transcript(mediaID: signal.id, locale: "en-US", words: words.map {
            TranscriptWord(text: $0.text, start: $0.start, duration: $0.duration, speaker: $0.speaker)
        }, speakers: ["Nova", "Rowan"]))
        return project
    }

    static func selectOpeningLine(in model: EditorModel) async {
        await model.fillMediaDetails()
        await model.fillAudioStreams()
        await model.open()
        guard let line = model.project.tracks.first(where: { $0.isCaptions })?.clips.first else { return }
        model.select(line.id)
        model.player.seek(to: rate.time(ofFrame: 44))
    }

    /// A moonlit ridge and lookout. The frame contains no faces, so the
    /// untracked caption demonstrates the preset's bottom-centre position.
    private static func landscape() -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: 1280, height: 720), format: format).pngData { renderer in
            let c = renderer.cgContext
            func colour(_ rgb: Int, alpha: CGFloat = 1) -> CGColor {
                UIColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                        blue: CGFloat(rgb & 255) / 255, alpha: alpha).cgColor
            }
            func shape(_ rgb: Int, _ points: [(CGFloat, CGFloat)]) {
                c.setFillColor(colour(rgb))
                c.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
                c.fillPath()
            }
            let sky = [colour(0x101632), colour(0x395692), colour(0xed9989)] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: sky, locations: nil) {
                c.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: 495), options: .drawsAfterEndLocation)
            }
            for i in 1...112 {
                c.setFillColor(colour(0xcce9ff, alpha: CGFloat(i % 5 + 1) / 6))
                c.fillEllipse(in: CGRect(x: (i * 331) % 1280, y: (i * i * 47) % 282, width: 2, height: 2))
            }
            c.saveGState()
            c.setShadow(offset: .zero, blur: 62, color: colour(0x9adeff))
            c.setFillColor(colour(0xffedcc))
            c.fillEllipse(in: CGRect(x: 733, y: 96, width: 178, height: 178))
            c.restoreGState()
            for layer in 0...3 {
                let tint = [0x425483, 0x293d69, 0x172d4e, 0x0a172d][layer]
                let floor = CGFloat(300 + 93 * layer)
                var ridge: [(CGFloat, CGFloat)] = [(0, 720)]
                for x in stride(from: 0, through: 1280, by: 40) {
                    let phase = CGFloat(x) / 105 + CGFloat(layer) * 3
                    ridge.append((CGFloat(x), floor + 52 * cos(phase) + 23 * sin(phase * 2.7)))
                }
                shape(tint, ridge + [(1280, 720)])
                if layer < 2 { continue }
                for i in 0...64 {
                    let x = CGFloat(i * 20)
                    let h = CGFloat((i * 59 + layer * 17) % 88 + 40)
                    let y = floor + 55 + 52 * cos(x / 105 + CGFloat(layer) * 3)
                    shape(tint, [(x - h * 0.22, y), (x, y - h), (x + h * 0.22, y)])
                }
            }
            let rail = 0x111e39
            for x: CGFloat in [353, 434] {
                c.setFillColor(colour(rail))
                c.fill(CGRect(x: x, y: 297, width: 12, height: 230))
            }
            shape(rail, [(324, 253), (399, 216), (474, 253)])
            c.fill(CGRect(x: 340, y: 250, width: 118, height: 58))
            c.fill(CGRect(x: 315, y: 300, width: 168, height: 10))
            c.fill(CGRect(x: 405, y: 160, width: 4, height: 80))
            c.setFillColor(colour(0xff6b4c))
            c.fillEllipse(in: CGRect(x: 401, y: 154, width: 12, height: 12))
            for x in [349, 376, 403, 430] {
                c.setFillColor(colour(0xffcd84))
                c.fill(CGRect(x: x, y: 260, width: 20, height: 27))
            }
        }
    }
}
#endif
