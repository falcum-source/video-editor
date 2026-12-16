import AVFoundation
import EditorCore
import ImageIO

/// The timeline as AVFoundation plays and exports it.
struct BuiltTimeline {
    let composition: AVMutableComposition
    let videoComposition: AVMutableVideoComposition
    let audioMix: AVMutableAudioMix
    let duration: Time
    /// How its compositor draws (HDR.swift): SDR, SDR with the engine's tone mapping, or HDR.
    var color: ColorPipeline = .sdr
    /// Ordered opened sources. Snapshot copies keep their identity even
    /// without file metadata. A new probe at the same URL must reopen.
    var sourceLoads: [UUID] = []
    /// Only finished exports pin the chosen microphone files.
    var exportAudio: ExportAudioSources?
}

enum CompositionBuilder {
    /// Turns a project into a composition. Fast (no file is read: the media is already open in the library), so it
    /// runs after every edit. `media`: which file to read for each item (`MediaResolver`); nil, the originals, as
    /// export always reads.
    /// `meters`: where the lanes' levels go while it plays (the player's timeline only).
    /// `color`: how to draw (an export's dynamic range, `ResolvedExport.colorPipeline`); nil, as the project is.
    static func build(_ project: Project, library: MediaLibrary, filler: MediaLibrary.Loaded?,
                      media resolver: MediaResolver? = nil, meters: AudioMeterBus? = nil,
                      color: ColorPipeline? = nil, measuredSources: AudioScanSources? = nil,
                      exportAudio: ExportAudioSources? = nil) -> BuiltTimeline? {
        // No resolver: export (and thumbnails), which read the originals and want the best picture.
        let finalQuality = resolver == nil
        let resolver = resolver ?? .originals(library)
        let duration = project.duration
        guard duration > .zero else { return nil }
        let composition = AVMutableComposition()
        var mixes: [AVMutableAudioMixInputParameters] = []
        /// Track and orientation from the same snapshot. Don't resolve the
        /// file again per render segment if a relink races this build.
        var laneOf: [UUID: (CMPersistentTrackID, CGImagePropertyOrientation)] = [:]
        var continuousVideo: UUID?
        var sourceFrame: Time?
        var maskSources: [UUID: SubjectMaskInputs] = [:]
        var sourceLoads: [UUID] = []
        var requiredLanes = Set<CMPersistentTrackID>()
        var insertedClips = 0
        let pipeline = color ?? project.colorPipeline()
        /// Slowed clips mixed with their next frame: the track that plays it a frame ahead (TimeRemapRenderer.swift).
        var blendOf: [UUID: SlowMotionBlend] = [:]
        /// Clips whose motion blur measures movement in the picture: the track that plays it a frame behind.
        var previousOf: [UUID: ShiftedLane] = [:]
        let frame = project.settings.frameRate.frame
        // Compound clips' content as tracks of their own (Nesting.swift): their media goes on lanes like any.
        let protectedAudio = project.censoredMediaIDs
        let flat = project.flattenedProtectingAudio(protectedAudio)
        let sound = ClipSoundIndex(flat.tracks)
        // Every caption gets a media entry. Look up its index once instead
        // of scanning the whole bin per clip and again per render segment.
        let mediaIndices = Dictionary(project.media.indices.lazy.map { (project.media[$0].id, $0) },
                                      uniquingKeysWith: { first, _ in first })
        func mediaItem(_ id: UUID) -> MediaItem? {
            mediaIndices[id].map { project.media[$0] }
        }

        for (trackIndex, track) in flat.tracks.enumerated() {
            // Two lanes per kind: a clip that a transition brings in goes on the other lane than the clip before
            // it, so both can play during the transition.
            var videoLanes: [AVMutableCompositionTrack?] = [nil, nil]
            /// Each lane's clips one media frame ahead, for smooth slow motion; made when first needed.
            var blendLanes: [AVMutableCompositionTrack?] = [nil, nil]
            /// Each lane's motion-blurred clips one media frame behind, for optical flow; made when first needed.
            var previousLanes: [AVMutableCompositionTrack?] = [nil, nil]
            // The mixer (MixRouting.swift): every way the track's sound reaches the master, its output and its
            // sends, none when it isn't heard. Each gets lanes of its own (a send plays the clips a second time),
            // whose taps run the path's stages: track effects, fader and pan, send level, submixes, master.
            let paths = AudioPath.plan(flat.mixPaths(for: track), track: track, metered: meters != nil,
                                       sends: flat.mix.track(track.id)?.sends ?? [])
            // Per path, audio lanes 0 and 1 as above for the first (or only) stream a clip plays; a clip playing
            // several streams of its file (`Clip.allAudioStreams`) puts its k-th on lane `lane + 2k`
            // (AudioStreams.swift). Every stream lane goes through the path's taps like any other.
            var audioLanes = paths.map { _ in [Int: AVMutableCompositionTrack]() }
            var mixes2 = paths.map { _ in [Int: AVMutableAudioMixInputParameters]() }
            /// The clips with audio effects on each audio lane, for its effects tap.
            var programs = paths.map { _ in [Int: AudioLaneProgram]() }
            var lane = 0
            let played = flat.playedTransitions(trackIndex: trackIndex)
            let incoming = Dictionary(played.map { ($0.incoming.id, $0) }, uniquingKeysWith: { a, _ in a })
            let outgoing = Dictionary(played.map { ($0.outgoing.id, $0) }, uniquingKeysWith: { a, _ in a })
            for clip in track.clips where clip.isEnabled {
                let into = incoming[clip.id], outOf = outgoing[clip.id]
                if into != nil { lane ^= 1 }
                guard let item = mediaItem(clip.mediaID), item.kind == .video || item.kind == .audio,
                      let media = resolver.entry(item.id) else { continue }
                // How far the clip plays past its edges for its transitions.
                let before = into.map { clip.start - $0.window.start } ?? .zero
                let after = outOf.map { $0.window.end - clip.end } ?? .zero
                let reversedCopy = clip.reversed ? library.reversed.entry(item.id) : nil
                sourceLoads.append(media.loadID)
                if let reversedCopy { sourceLoads.append(reversedCopy.loadID) }
                var hold = reversedCopy?.video == nil ? media.hold : (reversedCopy?.hold ?? media.hold)
                if hold.nominal == nil { hold.nominal = item.frameRate?.frame }
                let piece = Handles(clip: clip, before: before, after: after, mediaLength: media.length, frame: frame,
                                    hold: hold)

                if track.kind == .video, !track.hidden, let from = media.video {
                    if videoLanes[lane] == nil {
                        videoLanes[lane] = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                    }
                    if let to = videoLanes[lane], piece.insert(from, reversed: reversedCopy?.video, into: to, freezeEdges: true) {
                        laneOf[clip.id] = (to.trackID, Compositor.orientation(media.preferredTransform))
                        // Trust the inserted timeline mapping, not the file's
                        // advertised length or nominal frame rate. Keep filler
                        // for cuts, missing media, handles and retimed pieces.
                        if continuousVideo == nil, item.kind == .video, clip.start == .zero,
                           clip.end == duration, before == .zero, after == .zero,
                           clip.speed == 1, !clip.isRemapped {
                            let pieces = to.segments
                            if pieces.count == 1, let segment = pieces.first, !segment.isEmpty,
                               segment.timeMapping.target.start == .zero,
                               segment.timeMapping.target.duration == duration.cm {
                                continuousVideo = clip.id
                                if !finalQuality, segment.timeMapping.source.duration == duration.cm {
                                    // Use the selected decoder's timing, never the project's
                                    // metadata fallback or an original's metadata for a proxy.
                                    sourceFrame = media.hold.uniqueFrame(for: frame)
                                }
                            }
                        }
                        let pictureID: UUID
                        if let reversedCopy, reversedCopy.video != nil { pictureID = reversedCopy.loadID }
                        else { pictureID = media.loadID }
                        // Use the same asset as the inserted track, even if a relink races this build.
                        if let revision = media.fileIdentity,
                           clip.effects.contains(where: { $0.enabled && $0.kind == .removeBackground }) {
                            let key = Compositor.pictureKey(clip, url: media.asset.url, revision: revision,
                                                            reverseLoad: reversedCopy?.video == nil ? nil : pictureID,
                                                            pipeline: pipeline)
                            maskSources[clip.id] = SubjectMaskInputs(source: key, effects: clip.effects,
                                                                    redacted: clip.movesTrackedRedaction)
                        }
                        blendOf[clip.id] = TimeRemapRenderer.blendTrack(
                            for: clip, item: item, loadID: pictureID, before: before, after: after, mediaLength: media.length, from: from,
                            reversedFrom: reversedCopy?.video, lane: &blendLanes[lane], composition: composition, frame: frame, hold: hold)
                        previousOf[clip.id] = TimeRemapRenderer.previousFrameTrack(
                            for: clip, item: item, loadID: pictureID, before: before, after: after, mediaLength: media.length, from: from,
                            reversedFrom: reversedCopy?.video, lane: &previousLanes[lane], composition: composition, frame: frame, hold: hold)
                    } else if clip.freeze || before > .zero || after > .zero {
                        // Never export an empty gap in place of a held picture.
                        return nil
                    }
                }
                // A clip at volume 0 is left out, unless keyframes make it heard later. A video clip whose sound is
                // a linked clip on an audio track is left out too: that clip plays the sound (`playsOwnSound`).
                // The file's sound track(s) the clip plays (`Clip.audioStream`; the first for older projects).
                if !paths.isEmpty, !clip.muted, clip.volume > 0 || clip.keyframes.volume.contains(where: { $0.value > 0 }),
                   sound.playsOwnSound(clip, on: track.kind, item: item),
                   !protectedAudio.contains(item.id) || media.matchesCensorTracks(of: item) {
                    let required = exportAudio?.inputs[clip.id]
                    let tracks = media.audio(for: clip)
                    if let required {
                        guard required.loadID == media.loadID, required.reverseID == reversedCopy?.loadID,
                              !tracks.isEmpty, tracks.lazy.map({ Int($0.track.trackID) }).elementsEqual(required.trackIDs)
                        else { return nil }
                        insertedClips += 1
                    }
                    // The clip and its transition handles are the same for every
                    // microphone and send. Only the mixer's gain varies by path.
                    lazy var volume = Volume(clip, in: into?.window, out: outOf?.window)
                    let ramp = AudioRampMap(clip, before: before, after: after, mediaLength: media.length,
                                            hold: hold, step: Time(flicks: frame.flicks * TimeRemapRenderer.stepFrames))
                    for k in paths.indices {
                        for (n, source) in tracks.enumerated() {
                            let l = lane + 2 * n
                            if audioLanes[k][l] == nil,
                               let made = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                                audioLanes[k][l] = made
                                let mix = AVMutableAudioMixInputParameters(track: made)
                                mix.audioTimePitchAlgorithm = .spectral
                                mixes2[k][l] = mix
                                programs[k][l] = AudioLaneProgram()
                            }
                            let reversedFrom = reversedCopy?.audio(stream: source.stream)
                            if let to = audioLanes[k][l],
                               piece.insert(source.track, reversed: reversedFrom, into: to, freezeEdges: false,
                                            requiredRange: required == nil ? nil : exportAudio?.range, audioRamp: ramp),
                               let mix = mixes2[k][l] {
                                if required != nil { requiredLanes.insert(to.trackID) }
                                measuredSources?.include(item, source: media,
                                                         reverse: reversedFrom == nil ? nil : reversedCopy?.loadID)
                                let boost = volume.shape(mix, gain: paths[k].rampGain)
                                programs[k][l]?.add(clip, boost: boost, stream: source.stream, into: into, outOf: outOf,
                                                    envelope: volume.points, ramp: ramp)
                            } else if required != nil {
                                // Preview can play a gap. A finished mix needs every
                                // selected microphone on every audible mixer path.
                                return nil
                            }
                        }
                    }
                }
            }
            // A track nothing could be put on is taken out again: an empty track can stop the whole timeline
            // from playing or exporting.
            for l in 0..<2 {
                if let made = videoLanes[l], made.segments.isEmpty { composition.removeTrack(made) }
                if let made = blendLanes[l], made.segments.isEmpty { composition.removeTrack(made) }
                if let made = previousLanes[l], made.segments.isEmpty { composition.removeTrack(made) }
            }
            for k in paths.indices {
                for l in audioLanes[k].keys.sorted() {
                    guard let made = audioLanes[k][l] else { continue }
                    if made.segments.isEmpty {
                        if requiredLanes.contains(made.trackID) { return nil }
                        composition.removeTrack(made)
                    } else if let mix = mixes2[k][l], var program = programs[k][l] {
                        // Only lanes with audio effects, gain over 1, a mixer stage that does something or meters
                        // get a tap: the others cost nothing extra.
                        program.stages = paths[k].stages(meters: meters)
                        if let meters {
                            program.meters = meters
                            program.meterSlot = meters.slot()
                        }
                        if program.needsTap {
                            mix.audioTapProcessor = AudioEffectsTap.make(program)
                            // Never knowingly export uncensored speech if a tap could not be made.
                            if mix.audioTapProcessor == nil && (requiredLanes.contains(made.trackID)
                                || program.pieces.contains(where: { !$0.censors.isEmpty })) {
                                return nil
                            }
                        }
                        mixes.append(mix)
                    }
                }
            }
        }

        // A relink between validation and building can remove a whole source.
        if let exportAudio, insertedClips != exportAudio.inputs.count { return nil }

        // A tiny black video repeated under everything: frames with no video in them (a gap, or only pictures)
        // need some track, or nothing is drawn. Repeated rather than stretched, so no piece plays at an odd speed.
        let segments = RenderPlan.videoSegments(project)
        var fillerID = kCMPersistentTrackID_Invalid
        if let filler, let from = filler.video, filler.length > .zero,
           !PlainPlayback.covers(segments, duration: duration, video: continuousVideo),
           let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let length = filler.length
            var at = Time.zero
            var covered = true
            while at < duration {
                let piece = min(length, duration - at)
                if (try? track.insertTimeRange(CMTimeRange(start: .zero, duration: piece.cm), of: from, at: at.cm)) == nil {
                    covered = false
                    break
                }
                at += piece
            }
            if covered {
                fillerID = track.trackID
                sourceLoads.append(filler.loadID)
            } else { composition.removeTrack(track) }
        }

        var stillTickets: [UUID: StillTicket] = [:]
        var redactions: [UUID: RedactionWindows] = [:]
        func frameLayer(_ layer: RenderSegment.Layer) -> FrameLayer? {
            let clip = layer.clip
            guard let item = mediaItem(clip.mediaID) else { return nil }
            let source: FrameLayer.Source
            switch item.kind {
            case .image:
                if let animation = item.animation, animation.isAnimated {
                    source = .animated(library.url(item), animation)
                } else {
                    let url = library.url(item)
                    let ticket = stillTickets[item.id] ?? StillTicket()
                    stillTickets[item.id] = ticket
                    source = .still(url, ticket: ticket)
                    if maskSources[clip.id] == nil,
                       clip.effects.contains(where: { $0.enabled && $0.kind == .removeBackground }) {
                        let key = Compositor.pictureKey(clip, url: url, pipeline: pipeline)
                        maskSources[clip.id] = SubjectMaskInputs(source: key, effects: clip.effects)
                    }
                }
            case .title:
                guard let title = CaptionTimelineBounds.drawingTitle(for: clip, frame: frame) else { return nil }
                source = clip.graphic.map { FrameLayer.Source.graphic($0, title) } ?? .title(title)
            case .video:
                guard let (id, orientation) = laneOf[clip.id] else { return nil }
                source = .track(id, orientation: orientation)
            case .audio: return nil
            case .adjustment: source = .adjustment
            case .sequence: source = .nested((layer.nested ?? []).compactMap(frameLayer))
            }
            // A title, an adjustment layer and a nested sequence are drawn the frame's size; a file's own size
            // against the project's, for `FitMode.original`.
            let original = item.kind == .title || item.kind == .adjustment || item.kind == .sequence ? 1
                : CGFloat(item.width) / CGFloat(max(1, project.settings.width))
            if clip.masks.count >= RedactionWindows.minimum, redactions[clip.id] == nil {
                redactions[clip.id] = RedactionWindows(clip.masks)
            }
            return FrameLayer(source: source, clip: clip, transition: layer.transition, original: original,
                              blend: blendOf[clip.id], previous: previousOf[clip.id], maskInputs: maskSources[clip.id],
                              redactions: redactions[clip.id])
        }

        var instructions: [FrameInstruction] = segments.map { segment in
            let layers: [FrameLayer] = segment.layers.compactMap(frameLayer)
            let singleSource = segments.count == 1 && layers.count == 1 && layers.first?.clip.id == continuousVideo
            return FrameInstruction(timeRange: segment.range.cm, layers: layers, frame: project.settings.frameRate.frame,
                                    filler: fillerID, finalQuality: finalQuality, sourceFrame: singleSource ? sourceFrame : nil)
        }

        // The preview plays stretches rendered ahead of time as one plain picture (RenderCache/RenderSubstitution.swift).
        if let rendered = resolver.rendered {
            instructions = RenderSubstitution.apply(rendered, project: project, composition: composition, instructions: instructions,
                                                    frame: project.settings.frameRate.frame, filler: fillerID)
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.customVideoCompositorClass = Compositor.compositorClass(for: pipeline)
        videoComposition.renderSize = CGSize(width: project.settings.width, height: project.settings.height)
        videoComposition.frameDuration = project.settings.frameRate.frameCM
        // What the finished frames are: Rec. 709, or BT.2020 HLG / PQ in an HDR pipeline. For SDR (`.sdr`) this
        // also makes AVFoundation hand the compositor every file's frames in Rec. 709, iPhone HDR video brought
        // down by the system; the other pipelines take sources as recorded (`supportsHDRSourceFrames`).
        let tags = HDRRenderer.compositionColor(pipeline)
        videoComposition.colorPrimaries = tags.primaries
        videoComposition.colorTransferFunction = tags.transfer
        videoComposition.colorYCbCrMatrix = tags.matrix
        videoComposition.instructions = instructions

        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = mixes
        return BuiltTimeline(composition: composition, videoComposition: videoComposition, audioMix: audioMix, duration: duration,
                             color: pipeline, sourceLoads: sourceLoads, exportAudio: exportAudio)
    }
}

/// One of a track's mix paths as the composition plays it. With no automation or effects on the path or clips,
/// and no strip meters to feed, the order of gains doesn't matter: the path's gains go into the clips' volume
/// curves (`rampGain`) and its lanes may need no tap at all. Otherwise the gains stay in the tap, after the clips'
/// effects, as in Premiere (clip effects work on the sound before the track's fader).
struct AudioPath {
    let path: MixPath
    /// Multiplies the clips' volume curves.
    let rampGain: Double

    var postFaderSend = false

    static func plan(_ paths: [MixPath], track: Track, metered: Bool, sends: [AudioSend] = []) -> [AudioPath] {
        let clipEffects = track.clips.contains { $0.censors != nil || $0.audioEffects.contains(where: \.enabled) }
        return paths.map { path -> AudioPath in
            if metered {
                let post = sends.contains { $0.id == path.send && !$0.preFader }
                return AudioPath(path: path, rampGain: 1, postFaderSend: post)
            }
            guard !clipEffects else { return AudioPath(path: path, rampGain: 1) }
            let folded = path.foldingGains()
            return AudioPath(path: folded.path, rampGain: folded.gain)
        }
    }

    /// The lane program's stages; a slot on `meters` for each metered track or submix strip (the master is the
    /// lane's own `meterSlot`).
    func stages(meters: AudioMeterBus?) -> [AudioLaneProgram.Stage] {
        path.stages.map { stage -> AudioLaneProgram.Stage in
            var slot: AudioMeterBus.Slot? = nil
            if let meters, stage.metered, let strip = stage.strip, strip != .master { slot = meters.slot(for: strip) }
            // One point replaces the static setting everywhere. Keep it on the
            // vectorized path, reserving per-sample work for moving controls.
            let gain = stage.gainKeyframes.first?.value ?? stage.gain
            let pan = stage.panKeyframes.first?.value ?? stage.pan
            return AudioLaneProgram.Stage(
                effects: stage.effects, gain: Float(gain), pan: pan, meterSlot: slot,
                gainAutomation: stage.gainKeyframes.count > 1 ? Animatable(value: gain, keyframes: stage.gainKeyframes) : nil,
                panAutomation: stage.panKeyframes.count > 1 ? Animatable(value: pan, keyframes: stage.panKeyframes) : nil,
                // Pre-fader sends share a track identity but bypass its controls.
                liveStrip: meters != nil && (stage.metered || postFaderSend) ? stage.strip : nil
            )
        }
    }
}

/// A clip's piece of a file, with the extra it plays before and after itself during transitions. Where the file has
/// no more, a picture holds its edge frame (sound is silent there).
private struct Handles {
    let clip: Clip
    let before: Time
    let after: Time
    let mediaLength: Time
    /// The project's frame (how finely a speed ramp is cut).
    let frame: Time
    let hold: PictureHold

    /// Puts it on a composition track (`reversed`: the same kind of track of the file's reversed copy, if made).
    /// False if nothing could be put there.
    func insert(_ from: AVAssetTrack, reversed: AVAssetTrack?, into to: AVMutableCompositionTrack,
                freezeEdges: Bool, requiredRange: TimeRange? = nil, audioRamp: AudioRampMap? = nil) -> Bool {
        if let audioRamp {
            guard !clip.reversed || reversed != nil else { return false }
            return TimeRemapRenderer.insert(audioRamp.pieces, from: from, reversedFrom: reversed, into: to,
                                            video: false, requiredRange: requiredRange)
        }
        // Ramps, reverse and freeze frames: many pieces (TimeRemapRenderer.swift).
        if clip.isRemapped {
            return TimeRemapRenderer.insert(clip, before: before, after: after, mediaLength: mediaLength, from: from,
                                            reversedFrom: reversed, into: to, video: freezeEdges, frame: self.frame, hold: hold,
                                            requiredRange: requiredRange)
        }
        let speed = clip.speed
        let sourceStart = clip.sourceStart, sourceEnd = clip.sourceStart + clip.sourceDuration
        // The part of each handle the file has, in the file's time and on the timeline.
        let earlier = min(before.scaled(by: speed), sourceStart)
        let later = max(.zero, min(after.scaled(by: speed), mediaLength - sourceEnd))
        let earlierOnTimeline = speed == 1 ? earlier : earlier.scaled(by: 1 / speed)
        let laterOnTimeline = speed == 1 ? later : later.scaled(by: 1 / speed)

        let tail = freezeEdges ? hold.shortTail(clip, mediaLength: mediaLength, frame: frame) : nil
        let missing = tail.map { clip.end - $0.end } ?? .zero
        let source = CMTimeRange(start: (sourceStart - earlier).cm, duration: (clip.sourceDuration + earlier + later - missing).cm)
        let at = clip.start - earlierOnTimeline
        let length = clip.duration + earlierOnTimeline + laterOnTimeline
        // Insert in chronological order. Inserting a missing lead handle
        // after the body can move the body later than its linked sound.
        let bounds = TimeRange(start: sourceStart - earlier, end: sourceEnd + later)
        func insertHold(at time: Time, place: Time, duration: Time) -> Bool {
            guard freezeEdges, duration > .zero else { return true }
            guard let picture = hold.source(at: time, within: bounds),
                  (try? to.insertTimeRange(picture.cm, of: from, at: place.cm)) != nil else { return false }
            to.scaleTimeRange(CMTimeRange(start: place.cm, duration: picture.duration.cm), toDuration: duration.cm)
            return true
        }
        guard insertHold(at: bounds.start, place: clip.start - before, duration: before - earlierOnTimeline),
              (try? to.insertTimeRange(source, of: from, at: at.cm)) != nil else { return false }
        if let tail {
            to.scaleTimeRange(tail.cm, toDuration: (clip.end - tail.start).cm)
        } else if source.duration != length.cm {
            to.scaleTimeRange(CMTimeRange(start: at.cm, duration: source.duration), toDuration: length.cm)
        }
        guard insertHold(at: bounds.end, place: clip.end + laterOnTimeline, duration: after - laterOnTimeline) else { return false }
        return true
    }
}

/// A clip's loudness over time (`Clip.loudness`: volume and its keyframes, fades, transition crossfades), times
/// its track's mixer gain, as the mix's volume ramps. Volumes over 1 are taken as 1 by the mix, so the curve is
/// scaled down under 1 and the rest given back: the returned boost, which the lane's tap applies.
private struct Volume {
    let points: [LoudnessPoint]
    private let peak: Double

    init(_ clip: Clip, in into: TimeRange?, out outOf: TimeRange?) {
        let points = clip.loudness(rise: into, fall: outOf)
        self.points = points
        peak = points.lazy.map(\.gain).max() ?? 1
    }

    func shape(_ mix: AVMutableAudioMixInputParameters, gain: Double) -> Double {
        guard let first = points.first else { return 1 }
        let loudest = peak * gain
        let headroom = max(1, loudest.isFinite ? loudest : 1)
        let scale = gain / headroom
        mix.setVolume(Float(first.gain * scale), at: first.time.cm)
        for (a, b) in zip(points, points.dropFirst()) where b.time > a.time {
            mix.setVolumeRamp(fromStartVolume: Float(a.gain * scale), toEndVolume: Float(b.gain * scale),
                              timeRange: TimeRange(start: a.time, end: b.time).cm)
        }
        return headroom
    }
}
