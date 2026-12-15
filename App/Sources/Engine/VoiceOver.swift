import AVFoundation
import EditorCore

/// Records the microphone into one file at a time, for voice-overs. Used from the main thread.
final class VoiceOverRecorder: NSObject, AVAudioRecorderDelegate {
    /// Whether it is recording, and how loud the microphone is (0…1). Called on the main queue.
    var onChange: ((_ recording: Bool, _ level: Float) -> Void)?
    /// The recording stopped by itself (a phone call, headphones unplugged, an error). What was recorded is kept:
    /// the owner finishes it as if it had been stopped. Called on the main queue.
    var onStoppedByItself: (() -> Void)?

    /// The file being recorded, or the one just stopped.
    private(set) var url: URL?
    /// Where on the timeline the recording started.
    private(set) var startTime: Time = .zero
    private var recorder: AVAudioRecorder?
    private var meterTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    /// True while `stop` is stopping it, so the recorder's own report isn't taken for a stop by itself.
    private var stopping = false

    var isRecording: Bool { recorder != nil }

    /// How long it has recorded so far.
    var elapsed: TimeInterval { recorder?.currentTime ?? 0 }

    /// Asks for the microphone the first time; afterwards says what the user chose.
    static func requestPermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }

    /// Starts recording an AAC file (48 kHz, mono) at `url`.
    func start(to url: URL, at time: Time) throws {
        guard recorder == nil else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP])
        try session.setActive(true)
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 48_000.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 128_000,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        let made: AVAudioRecorder
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            made = try AVAudioRecorder(url: url, settings: settings)
        } catch {
            restoreSession()
            throw error
        }
        made.delegate = self
        made.isMeteringEnabled = true
        guard made.prepareToRecord(), made.record() else {
            made.deleteRecording()
            restoreSession()
            throw CocoaError(.fileWriteUnknown)
        }
        recorder = made
        self.url = url
        startTime = time
        stopping = false
        watchSession()
        let timer = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in self?.meter() }
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
        onChange?(true, 0)
    }

    /// Stops and gives back the file; nil if nothing was recording.
    @discardableResult
    func stop() -> URL? {
        guard let recorder else { return nil }
        stopping = true
        recorder.stop()
        self.recorder = nil
        meterTimer?.invalidate()
        meterTimer = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        restoreSession()
        onChange?(false, 0)
        return url
    }

    /// Stops and deletes the file.
    func cancel() {
        if let url = stop() { try? FileManager.default.removeItem(at: url) }
        url = nil
    }

    private func meter() {
        guard let recorder else { return }
        recorder.updateMeters()
        // Decibels below full scale; -50 dB and quieter shows as nothing.
        let power = recorder.averagePower(forChannel: 0)
        let level = power.isFinite ? min(1, max(0, (power + 50) / 50)) : 0
        onChange?(true, level)
    }

    /// Sound plays with the silent switch on again, as the player wants it.
    private func restoreSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
    }

    private func watchSession() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session,
                                            queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if raw.flatMap(AVAudioSession.InterruptionType.init) == .began { self?.stoppedByItself() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session,
                                            queue: .main) { [weak self] note in
            // Setting the category also reports a route change: only a device coming or going stops it.
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            switch raw.flatMap(AVAudioSession.RouteChangeReason.init) {
            case .oldDeviceUnavailable, .newDeviceAvailable: self?.stoppedByItself()
            default: break
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                            object: session, queue: .main) { [weak self] _ in
            self?.stoppedByItself()
        })
    }

    private func stoppedByItself() {
        guard recorder != nil, !stopping else { return }
        onStoppedByItself?()
    }

    // MARK: AVAudioRecorderDelegate

    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, recorder === self.recorder else { return }
            self.stoppedByItself()
        }
    }

    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, recorder === self.recorder else { return }
            self.stoppedByItself()
        }
    }
}
