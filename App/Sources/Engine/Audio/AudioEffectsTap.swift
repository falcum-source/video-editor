import AVFoundation
import Darwin
import MediaToolbox
import EditorCore

/// Puts a lane's audio effects into an audio mix: an MTAudioProcessingTap on the lane's mix parameters
/// (`audioTapProcessor`) that runs `AudioLaneRenderer` on the sound as it plays or exports: the clips' effects, then
/// the lane's mixer stages (track, send, submix and master effects, faders and pans). It sits after the mix's own
/// volume ramps (post-effects).
///
/// The tap's state lives in `AudioEffectsTapContext`, handed over as the tap's storage: retained when the tap is
/// made, released in its finalize callback. AVFoundation calls prepare (with the sound's format) before the first
/// process call and unprepare after the last; process runs on the audio thread and never allocates or locks.
enum AudioEffectsTap {
    /// A new tap for one lane, or nil when it can't be made (the lane then plays without its effects). Each player
    /// item or export needs its own, as the tap holds the state of the sound going through it.
    static func make(_ program: AudioLaneProgram) -> MTAudioProcessingTap? {
        guard program.needsTap else { return nil }
        let context = Unmanaged.passRetained(AudioEffectsTapContext(program))
        var callbacks = MTAudioProcessingTapCallbacks(
            version: Int32(kMTAudioProcessingTapCallbacksVersion_0),
            clientInfo: context.toOpaque(),
            init: { _, clientInfo, storageOut in
                // The context retained in `make` becomes the tap's storage.
                storageOut.pointee = clientInfo
            },
            finalize: { tap in
                Unmanaged<AudioEffectsTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, maxFrames, format in
                Unmanaged<AudioEffectsTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue().prepare(maxFrames: Int(maxFrames), format: format.pointee)
            },
            unprepare: { tap in
                Unmanaged<AudioEffectsTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue().unprepare()
            },
            process: { tap, frames, _, bufferList, framesOut, flagsOut in
                var timeRange = CMTimeRange.invalid
                let status = MTAudioProcessingTapGetSourceAudio(tap, frames, bufferList, flagsOut, &timeRange, framesOut)
                guard status == noErr else {
                    framesOut.pointee = 0
                    return
                }
                Unmanaged<AudioEffectsTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue()
                    .process(bufferList, frames: Int(framesOut.pointee), timeRange: timeRange, flags: flagsOut.pointee)
            })
        let made = created { MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                                        MTAudioProcessingTapCreationFlags(kMTAudioProcessingTapCreationFlag_PostEffects), $0) }
        guard made.status == noErr, let tap = made.tap else {
            // The tap never took the context: give back the retain made above.
            context.release()
            return nil
        }
        return adopt(tap)
    }

    /// Calls a Create function with a place for its result. Generic so it builds whether the SDK hands the tap back
    /// as a managed reference or as `Unmanaged` (it has been both).
    private static func created<T>(_ create: (UnsafeMutablePointer<T?>) -> OSStatus) -> (status: OSStatus, tap: T?) {
        var out: T?
        let status = create(&out)
        return (status, out)
    }

    private static func adopt(_ tap: MTAudioProcessingTap) -> MTAudioProcessingTap { tap }
    private static func adopt(_ tap: Unmanaged<MTAudioProcessingTap>) -> MTAudioProcessingTap { tap.takeRetainedValue() }
}

/// The tap's state. prepare/unprepare and process are never called at the same time (AVFoundation's promise), so it
/// needs no lock.
final class AudioEffectsTapContext {
    let program: AudioLaneProgram
    private let protectsWords: Bool
    private var renderer: AudioLaneRenderer?
    private var interleaved = false
    /// One block of `maxFrames` samples per channel, for interleaved sound.
    private var planar: UnsafeMutablePointer<Float>?
    private let channels: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    /// Where the next buffer should start if playback runs on; anything else is a jump (a seek).
    private var expected: Time?
    /// The lane's momentary loudness, for the meters (made in `prepare`).
    private var loudness: LoudnessMeter?

    init(_ program: AudioLaneProgram) {
        self.program = program
        protectsWords = program.pieces.contains { !$0.censors.isEmpty }
        channels = .allocate(capacity: AudioFormat.maxChannels)
    }

    deinit {
        unprepare()
        channels.deallocate()
    }

    func prepare(maxFrames: Int, format: AudioStreamBasicDescription) {
        unprepare()
        // Only 32-bit float linear PCM. Unknown formats pass through unless this lane protects speech.
        guard format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32, format.mSampleRate > 0, maxFrames > 0,
              format.mChannelsPerFrame >= 1, format.mChannelsPerFrame <= UInt32(AudioFormat.maxChannels) else { return }
        let channelCount = Int(format.mChannelsPerFrame)
        interleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0 && channelCount > 1
        if interleaved {
            planar = .allocate(capacity: maxFrames * channelCount)
            planar?.initialize(repeating: 0, count: maxFrames * channelCount)
        }
        renderer = AudioLaneRenderer(program, format: AudioFormat(sampleRate: format.mSampleRate, channels: channelCount,
                                                                  maxFrames: maxFrames))
        if program.meters != nil, program.meterSlot != nil {
            loudness = LoudnessMeter(sampleRate: format.mSampleRate, channels: channelCount, keepsHistory: false,
                                     truePeak: false)
        }
        expected = nil
    }

    func unprepare() {
        renderer = nil
        loudness = nil
        planar?.deallocate()
        planar = nil
        expected = nil
    }

    func process(_ bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int, timeRange: CMTimeRange,
                 flags: MTAudioProcessingTapFlags) {
        guard frames > 0 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        guard let renderer, frames <= renderer.format.maxFrames else { reject(buffers); return }
        let format = renderer.format
        // A format switch may hand us a partial layout. Never run a stereo
        // meter on just one new pointer and a stale (or uninitialized) second.
        let stride = interleaved ? format.channels : 1
        guard buffers.count == (interleaved ? 1 : format.channels) else { reject(buffers); return }
        for buffer in buffers {
            guard buffer.mData != nil, Int(buffer.mNumberChannels) == stride,
                  Int(buffer.mDataByteSize) >= frames * stride * MemoryLayout<Float>.size else {
                reject(buffers)
                return
            }
        }

        // Where this buffer is on the timeline, and how far apart its samples are (not one sample's length at
        // other playback rates).
        // A discontinuity can invalidate the old clock. Neither the previous
        // position nor zero can safely locate protected words after a seek.
        if protectsWords && !timeRange.start.isNumeric { reject(buffers); return }
        let start: Time
        var flicksPerSample = Double(Time.perSecond) / format.sampleRate
        if timeRange.start.isNumeric {
            start = Time(timeRange.start)
            if timeRange.duration.isNumeric, timeRange.duration > .zero {
                flicksPerSample = Double(Time(timeRange.duration).flicks) / Double(frames)
            }
        } else {
            start = expected ?? .zero
        }
        // A seek, or the start of the sound: whatever the effects still held belongs elsewhere.
        let startOfStream = flags & MTAudioProcessingTapFlags(kMTAudioProcessingTapFlag_StartOfStream) != 0
        if startOfStream || expected.map({ abs(($0 - start).flicks) > Int64(flicksPerSample * 2) }) ?? true {
            renderer.reset()
            loudness?.reset()
        }
        expected = start + Time(flicks: Int64((Double(frames) * flicksPerSample).rounded()))

        let count = format.channels
        if interleaved {
            guard let planar, let data = buffers[0].mData else { reject(buffers); return }
            let samples = data.assumingMemoryBound(to: Float.self)
            for c in 0..<count {
                channels[c] = planar + c * format.maxFrames
                VectorOps.gather(samples + c, stride: stride, into: channels[c], frames)
            }
            renderer.render(channels, count: count, frames: frames, start: start, flicksPerSample: flicksPerSample)
            finishLane(count: count, frames: frames)
            for c in 0..<count { VectorOps.scatter(channels[c], into: samples + c, stride: stride, frames) }
        } else {
            for c in 0..<count {
                guard let data = buffers[c].mData else { reject(buffers); return }
                channels[c] = data.assumingMemoryBound(to: Float.self)
            }
            renderer.render(channels, count: count, frames: frames, start: start, flicksPerSample: flicksPerSample)
            finishLane(count: count, frames: frames)
        }
    }

    /// A skipped buffer breaks continuity. If the lane contains censored
    /// speech, passing unprocessed audio through could disclose the original.
    private func reject(_ buffers: UnsafeMutableAudioBufferListPointer) {
        expected = nil
        guard protectsWords else { return }
        for buffer in buffers {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
    }

    /// After the clips' effects and the mixer stages (the renderer): the lane's levels for the master meter.
    private func finishLane(count: Int, frames: Int) {
        if let meters = program.meters, let slot = program.meterSlot, let loudness {
            loudness.process(planar: UnsafePointer(channels), frames: frames)
            // A one-channel lane plays on both sides: twice the power of one channel.
            let power = meanSquare(lufs: loudness.momentary) * (count == 1 ? 2 : 1)
            meters.add(slot: slot, channels: UnsafePointer(channels), count: count, frames: frames, momentaryPower: power)
        }
    }
}
