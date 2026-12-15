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
            // A track nothing could be put on is taken out again: an empty track can stop the whole timeline
            // from playing or exporting.
            if let made = video, made.segments.isEmpty { composition.removeTrack(made); video = nil }
            if let made = audio, made.segments.isEmpty { composition.removeTrack(made); audio = nil; mix = nil }
            if let video { videoTrackIDs[track.id] = video.trackID }
            if let mix { mixes.append(mix) }
        }

        // A tiny black video repeated under everything: frames with no video in them (a gap, or only pictures)
        // need some track, or nothing is drawn. Repeated rather than stretched, so no piece plays at an odd speed.
        var fillerID = kCMPersistentTrackID_Invalid
        if let filler, let from = filler.video, filler.length > .zero,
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
            if covered { fillerID = track.trackID } else { composition.removeTrack(track) }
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
        videoComposition.frameDuration = project.settings.frameRate.frameCM
        // The compositor draws in Rec. 709. Said here too, so AVFoundation hands it every file's frames in that
        // colour space (iPhone HDR video included) and tags the finished frames with it.
        videoComposition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        videoComposition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        videoComposition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        videoComposition.instructions = instructions

        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = mixes
        return BuiltTimeline(composition: composition, videoComposition: videoComposition, audioMix: audioMix, duration: duration)
    }
}
