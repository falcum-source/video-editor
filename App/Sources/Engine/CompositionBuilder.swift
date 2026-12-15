import AVFoundation
import EditorCore

/// The timeline as AVFoundation plays and exports it.
struct BuiltTimeline {
    let composition: AVMutableComposition
    let videoComposition: AVMutableVideoComposition
    let audioMix: AVMutableAudioMix
    let duration: Time
}

enum CompositionBuilder {
    /// Turns a project into a composition. Fast (no file is read: the media is already open in the library), so it
    /// runs after every edit.
    static func build(_ project: Project, library: MediaLibrary, filler: MediaLibrary.Loaded?) -> BuiltTimeline? {
        let duration = project.duration
        guard duration > .zero else { return nil }
        let composition = AVMutableComposition()
        var mixes: [AVMutableAudioMixInputParameters] = []
        var videoTrackIDs: [UUID: CMPersistentTrackID] = [:]

        for track in project.tracks {
            var video: AVMutableCompositionTrack?
            var audio: AVMutableCompositionTrack?
            var mix: AVMutableAudioMixInputParameters?
            for clip in track.clips {
                guard let item = project.mediaItem(clip.mediaID), item.kind != .image,
                      let media = library.entry(item.id) else { continue }
                let source = clip.sourceRange.cm
                let placed = CMTimeRange(start: clip.start.cm, duration: source.duration)
                if track.kind == .video, !track.hidden, let from = media.video {
                    if video == nil {
                        video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                    }
                    if (try? video?.insertTimeRange(source, of: from, at: clip.start.cm)) != nil, clip.speed != 1 {
                        video?.scaleTimeRange(placed, toDuration: clip.duration.cm)
                    }
                }
                if !track.muted, !clip.muted, clip.volume > 0, let from = media.audio {
                    if audio == nil {
                        audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                        mix = audio.map { AVMutableAudioMixInputParameters(track: $0) }
                        mix?.audioTimePitchAlgorithm = .spectral
                    }
                    if (try? audio?.insertTimeRange(source, of: from, at: clip.start.cm)) != nil {
                        if clip.speed != 1 { audio?.scaleTimeRange(placed, toDuration: clip.duration.cm) }
                        mix?.setVolume(Float(clip.volume), at: clip.start.cm)
                    }
                }
            }
            if let video { videoTrackIDs[track.id] = video.trackID }
            if let mix { mixes.append(mix) }
        }

        // A tiny black video stretched under everything: frames with no video in them (a gap, or only pictures)
        // need some track, or nothing is drawn.
        var fillerID = kCMPersistentTrackID_Invalid
        if let from = filler?.video, let asset = filler?.asset,
           let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let whole = CMTimeRange(start: .zero, duration: min(asset.duration, CMTime(value: 1, timescale: 1)))
            if (try? track.insertTimeRange(whole, of: from, at: .zero)) != nil {
                track.scaleTimeRange(whole, toDuration: duration.cm)
                fillerID = track.trackID
            }
        }

        let videoTracks = project.videoTracks
        let instructions: [FrameInstruction] = RenderPlan.videoSegments(project).map { segment in
            let layers: [FrameLayer] = segment.layers.compactMap { layer in
                guard let item = project.mediaItem(layer.clip.mediaID) else { return nil }
                if item.kind == .image {
                    return FrameLayer(source: .still(library.url(item)), transform: layer.clip.transform, opacity: layer.clip.opacity)
                }
                guard let id = videoTrackIDs[videoTracks[layer.trackIndex].id], let media = library.entry(item.id) else { return nil }
                return FrameLayer(source: .track(id, orientation: Compositor.orientation(media.preferredTransform)),
                                  transform: layer.clip.transform, opacity: layer.clip.opacity)
            }
            return FrameInstruction(timeRange: segment.range.cm, layers: layers, filler: fillerID)
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.customVideoCompositorClass = Compositor.self
        videoComposition.renderSize = CGSize(width: project.settings.width, height: project.settings.height)
        videoComposition.frameDuration = project.settings.frameRate.frame.cm
        videoComposition.instructions = instructions

        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = mixes
        return BuiltTimeline(composition: composition, videoComposition: videoComposition, audioMix: audioMix, duration: duration)
    }
}
