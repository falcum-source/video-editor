import Foundation

extension Project {
    /// Media items an import left without a file (`fileName` ""), which the user still has to point at a file.
    public var unlinkedMedia: [MediaItem] { media.filter { $0.fileName.isEmpty && $0.kind != .title } }

    /// Points a media item at a real file, keeping its id so every clip that uses it stays. `file` describes the
    /// file as the app read it (its name in the project's media folder, length, size, rate, sound); its own id is
    /// ignored. `timecodeStart` is the file's starting timecode, for media whose clip places are timecodes
    /// (`ImportedMedia.sourceTimesAreTimecode`, from an EDL); pass nil otherwise.
    ///
    /// Clips that now ask for more than the file has are shortened, and those left with nothing, or on a kind of
    /// track the file can't be on (a sound file on a video track), are taken out. Gives what changed, for the user.
    @discardableResult
    public mutating func relink(_ mediaID: UUID, to file: MediaItem, timecodeStart: Time? = nil) throws -> [String] {
        guard let m = media.firstIndex(where: { $0.id == mediaID }), media[m].kind != .title else {
            throw EditError.noSuchMedia
        }
        var item = file
        item.id = mediaID
        if item.name.isEmpty { item.name = media[m].name }
        media[m] = item
        var shortened = 0, removed = 0
        let slack = Time(flicks: 64)
        for t in tracks.indices {
            let kind = tracks[t].kind
            var kept: [Clip] = []
            for var clip in tracks[t].clips {
                guard clip.mediaID == mediaID else { kept.append(clip); continue }
                guard Project.fits(item, on: kind) else { removed += 1; continue }
                if item.kind == .image {
                    clip.sourceStart = .zero; clip.speed = 1
                    kept.append(clip); continue
                }
                if let tc = timecodeStart { clip.sourceStart -= tc }
                if clip.sourceStart < .zero {
                    // Starts before the file does: start later on the timeline instead.
                    let skip = settings.frameRate.ceil(Time(flicks: Int64((Double(-clip.sourceStart.flicks) / clip.speed).rounded(.up))))
                    guard skip + frame <= clip.duration else { removed += 1; continue }
                    clip.start += skip
                    clip.duration -= skip
                    clip.sourceStart = max(.zero, clip.sourceStart + skip.scaled(by: clip.speed))
                    clip.transitionIn = nil
                    shortened += 1
                }
                let left = item.duration - clip.sourceStart
                if clip.sourceDuration > left + slack {
                    let length = Time(flicks: frames(in: max(.zero, left), speed: clip.speed) * frame.flicks)
                    guard length >= frame else { removed += 1; continue }
                    clip.duration = length
                    shortened += 1
                }
                clampFades(&clip)
                kept.append(clip)
            }
            tracks[t].clips = kept
        }
        // Clips shortened or taken out one by one: a link that no longer matches comes apart.
        repairLinks()
        var notes: [String] = []
        if shortened > 0 { notes.append("\(shortened) clip\(shortened == 1 ? " was" : "s were") shortened to fit \(item.name).") }
        if removed > 0 { notes.append("\(removed) clip\(removed == 1 ? " was" : "s were") taken out: \(item.name) doesn't have what \(removed == 1 ? "it needs" : "they need").") }
        return notes
    }
}
