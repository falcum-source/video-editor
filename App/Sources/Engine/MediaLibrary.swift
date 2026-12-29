import AVFoundation
import EditorCore
import ImageIO
import UniformTypeIdentifiers

/// The opened media files of a project: each file's tracks are loaded once, so rebuilding the timeline after an
/// edit needs no waiting.
final class MediaLibrary {
    struct Loaded {
        /// A fallback cache identity for assets without a file revision.
        /// Copying the entry preserves it. A new probe gets a fresh value.
        let loadID = UUID()
        let asset: AVURLAsset
        let video: AVAssetTrack?
        let audio: AVAssetTrack?
        let naturalSize: CGSize
        let preferredTransform: CGAffineTransform
        /// How long the file plays.
        let length: Time
        /// Every sound track of the file, in its order (`MediaItem.audioStreams`); `audio` is the first.
        var audioTracks: [AVAssetTrack] = []
        var fileIdentity: MediaFileIdentity? = nil
        var hold = PictureHold()

        /// The file's sound tracks (just `audio` for an entry made without the list).
        var streams: [AVAssetTrack] { audioTracks.isEmpty ? (audio.map { [$0] } ?? []) : audioTracks }

        /// Old projects can know fewer streams than a fresh probe finds.
        func canPlay(_ item: MediaItem) -> Bool {
            if item.kind == .video, video == nil || naturalSize.width <= 0 || naturalSize.height <= 0 { return false }
            return streams.count >= item.audioStreamCount
        }

        /// The sound track a stream index plays (nil when the file has no such track).
        func audio(stream: Int) -> AVAssetTrack? {
            let all = streams
            return all.indices.contains(stream) ? all[stream] : nil
        }

        /// The sound tracks a clip plays, with their stream indexes (`Clip.audioStream`).
        func audio(for clip: Clip) -> [(stream: Int, track: AVAssetTrack)] {
            let all = streams
            return clip.audioStreams(of: all.count).map { ($0, all[$0]) }
        }
    }

    let folder: URL
    /// Reversed copies of files, for reversed clips (ReverseProxy.swift).
    let reversed = ReversedMedia()
    private var loaded: [UUID: Loaded] = [:]
    private let lock = NSLock()
    // A restore can replace just the sound at an unchanged file name.
    // Picture revisions alone cannot vouch for a playing timeline.
    private var generation: UInt64 = 0
    var sourceGeneration: UInt64 { lock.withLock { generation } }
    private var photoFiles: [String: MediaFileIdentity] = [:]
    private var videoFiles: [UUID: MediaFileIdentity] = [:]
    private var revisions: PictureRevisions?
    var pictureRevisions: PictureRevisions {
        lock.withLock {
            if let revisions { return revisions }
            let snapshot = PictureRevisions(photoFiles, videos: videoFiles)
            revisions = snapshot
            return snapshot
        }
    }

    func photoRevision(_ name: String) -> MediaFileIdentity? {
        lock.withLock { photoFiles[name] }
    }

    func recordPhotos(_ changes: [(String, MediaFileIdentity?)]) {
        lock.withLock {
            for (name, revision) in changes where photoFiles[name] != revision {
                generation &+= 1
                revisions = nil
                photoFiles[name] = revision
            }
        }
    }

    init(folder: URL) { self.folder = folder }

    func url(_ item: MediaItem) -> URL { folder.appendingPathComponent(item.fileName) }

    func entry(_ id: UUID) -> Loaded? {
        lock.lock(); defer { lock.unlock() }
        return loaded[id]
    }

    /// Opens every video and audio file of the project that isn't open yet, or whose file changed (an optimised
    /// copy took its place, or that was undone).
    func open(_ items: [MediaItem]) async {
        guard !Task.isCancelled else { return }
        let names = Set(items.filter { $0.kind == .image && !$0.fileName.isEmpty }.map(\.fileName))
        if !names.isEmpty {
            let found = await Task.detached(priority: Task.currentPriority) { [folder] in
                names.map { ($0, MediaFileIdentity.readOnWorker(folder.appendingPathComponent($0))) }
            }.value
            guard !Task.isCancelled else { return }
            recordPhotos(found)
        }
        let checks = await checkSources(items, restoring: false)
        guard !Task.isCancelled else { return }
        for check in checks where check.changed { _ = publish(check) }
    }

    struct SourceCheck {
        let item: MediaItem
        let previous: UUID?
        let next: Loaded?
        let replacedFile: Bool
        var changed: Bool { previous != next?.loadID }

        init(item: MediaItem, current: Loaded?, samePath: Bool, candidate: Loaded?,
             revision: MediaFileIdentity?, restoring: Bool) {
            self.item = item
            previous = current?.loadID
            replacedFile = samePath && current?.fileIdentity != revision
            // An initial open keeps the per-track privacy guards. On a
            // switch never restore a different microphone by index.
            guard let revision, let candidate, candidate.fileIdentity == revision, candidate.canPlay(item),
                  !(restoring || replacedFile) || candidate.matchesCensorTracks(of: item) else {
                next = nil
                return
            }
            next = candidate
        }
    }

    /// Reuse unchanged tracks. Limit cold probes on iPhone, then check
    /// the whole batch again before offering any files for playback.
    func checkSources(_ items: [MediaItem], restoring: Bool) async -> [SourceCheck] {
        let files = items.filter { $0.kind == .video || $0.kind == .audio }
        guard !files.isEmpty, !Task.isCancelled else { return [] }
        let previous = lock.withLock { files.map { loaded[$0.id] } }
        let paths = files.map(url)
        let names = Set(files.lazy.map(\.fileName).filter { !$0.isEmpty })
        let before = await fileRevisions(names)
        let samePath = zip(previous, paths).map { current, path in
            guard let location = current?.asset.url else { return false }
            return location == path || location.standardizedFileURL == path.standardizedFileURL
        }
        let pending = files.indices.filter { i in
            let item = files[i]
            guard let revision = before[item.fileName] else { return false }
            guard samePath[i], let entry = previous[i] else { return true }
            return entry.fileIdentity != revision || entry.length != item.duration || !entry.canPlay(item)
        }

        @Sendable func read(_ index: Int) async -> Loaded {
            let item = files[index]
            return await Self.readTracks(item, at: paths[index], revision: before[item.fileName])
        }
        var entries = previous
        var waiting = pending.makeIterator()
        while let first = waiting.next() {
            guard !Task.isCancelled else { return [] }
            if !BackgroundWork.shared.isPaused, !ProcessInfo.processInfo.isLowPowerModeEnabled,
               let second = waiting.next() {
                async let parallel = read(second)
                entries[first] = await read(first)
                entries[second] = await parallel
            } else {
                entries[first] = await read(first)
            }
        }
        guard !Task.isCancelled else { return [] }
        // A later probe can outlive a replacement of an earlier recording,
        // even one that was already open when the batch started.
        let after = pending.isEmpty ? before : await fileRevisions(names)
        guard !Task.isCancelled else { return [] }
        return files.indices.map { i in
            let item = files[i]
            let revision = after[item.fileName]
            return SourceCheck(item: item, current: previous[i], samePath: samePath[i],
                               candidate: before[item.fileName] == revision ? entries[i] : nil,
                               revision: revision, restoring: restoring)
        }
    }

    private func fileRevisions(_ names: Set<String>) async -> [String: MediaFileIdentity] {
        await Task.detached(priority: Task.currentPriority) { [folder] in
            var found: [String: MediaFileIdentity] = [:]
            for name in names {
                found[name] = MediaFileIdentity.readOnWorker(folder.appendingPathComponent(name))
            }
            return found
        }.value
    }

    /// Saving a safety copy can outlive a file replacement, even for
    /// cached tracks. Check the accepted recordings before restoring.
    func verifyRestoreSources(_ checks: [SourceCheck]) async throws {
        let names = Set(checks.compactMap { $0.next == nil ? nil : $0.item.fileName })
        guard !names.isEmpty else { return }
        let current = await fileRevisions(names)
        try Task.checkCancellation()
        for check in checks {
            if let source = check.next, source.fileIdentity != current[check.item.fileName] {
                throw MediaImportStorage.Changed()
            }
        }
    }

    /// Do not let a slow probe overwrite a later relink or another opener.
    @discardableResult
    func publish(_ check: SourceCheck) -> Bool {
        // The caller checks cancellation before committing the batch. Do
        // not stop halfway through a synchronous history restoration.
        lock.withLock {
            let id = check.item.id
            guard loaded[id]?.loadID == check.previous else { return false }
            let path = url(check.item).standardizedFileURL
            recent.removeAll { $0.asset.url.standardizedFileURL == path }
            installLocked(check.next, for: id, discarding: path)
            return true
        }
    }

    /// Probe a replacement without changing the source used by the player or export.
    func prepare(_ item: MediaItem) async -> Loaded {
        let path = url(item)
        let revision = await MediaFileIdentity.read(path)
        let made = await Self.readTracks(item, at: path, revision: revision)
        guard !Task.isCancelled, let revision, await MediaFileIdentity.read(path) == revision else {
            return Loaded(asset: made.asset, video: nil, audio: nil, naturalSize: .zero,
                          preferredTransform: .identity, length: item.duration)
        }
        return made
    }

    private static func readTracks(_ item: MediaItem, at url: URL, revision: MediaFileIdentity?) async -> Loaded {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let video = try? await asset.loadTracks(withMediaType: .video).first
        let audio = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        return await load(asset, video: video, audio: audio, length: item.duration, fileIdentity: revision)
    }

    /// Keep a bounded set of recent sources so Undo and Redo can switch tracks before the
    /// player rebuilds. Older entries are reopened by MediaManager on demand.
    private var recent: [Loaded] = []

    /// A cached waveform may be queried just before Undo reinstalls the
    /// source. Only the exact loaded revision can identify the right peaks.
    func waveformSource(_ item: MediaItem) -> Loaded? {
        let expected = url(item)
        let snapshot = lock.withLock { (loaded[item.id], recent) }
        if let current = snapshot.0, current.asset.url == expected { return current }
        let path = expected.standardizedFileURL
        if let current = snapshot.0, current.asset.url.standardizedFileURL == path { return current }
        return snapshot.1.last { $0.asset.url.standardizedFileURL == path }
    }

    func install(_ entry: Loaded?, for id: UUID) {
        lock.withLock { installLocked(entry, for: id) }
    }

    private func installLocked(_ entry: Loaded?, for id: UUID, discarding: URL? = nil) {
        if loaded[id]?.loadID != entry?.loadID { generation &+= 1 }
        if let previous = loaded[id], previous.asset.url != entry?.asset.url,
           previous.asset.url.standardizedFileURL != discarding {
            recent.append(previous)
            if recent.count > 16 { recent.removeFirst() }
        }
        if let copy = reversed.entry(id),
           entry?.fileIdentity != copy.sourceRevision ||
           (copy.sourceLength != nil && entry?.length != copy.sourceLength) ||
           (!copy.sourceTrackIDs.isEmpty && entry?.streams.map({ Int($0.trackID) }) != copy.sourceTrackIDs) {
            reversed.forget(id)
        }
        let video = entry?.video == nil ? nil : entry?.fileIdentity
        if videoFiles[id] != video {
            videoFiles[id] = video
            revisions = nil
        }
        loaded[id] = entry
    }

    /// Recheck after encoding. A fresh probe can replace the tracks during a
    /// reverse job without changing either the media ID or the source URL.
    func installReversed(_ copy: ReversedMedia.Copy, for item: MediaItem) -> Bool {
        lock.withLock {
            if !item.matchesAudioTrackIDs(copy.sourceTrackIDs) {
                guard copy.video != nil, copy.audio == nil, copy.audioStreams.isEmpty else { return false }
            }
            guard let original = loaded[item.id], original.fileIdentity == copy.sourceRevision,
                  original.asset.url.standardizedFileURL == url(item).standardizedFileURL,
                  copy.sourceLength == nil || (original.length == copy.sourceLength && item.duration == copy.sourceLength),
                  copy.sourceTrackIDs.isEmpty || original.streams.map({ Int($0.trackID) }) == copy.sourceTrackIDs else { return false }
            reversed.set(copy, for: item.id)
            generation &+= 1
            return true
        }
    }

    func selectSource(_ item: MediaItem) {
        let target = url(item).standardizedFileURL
        lock.withLock {
            guard loaded[item.id]?.asset.url.standardizedFileURL != target else { return }
            let index = recent.lastIndex {
                $0.asset.url.standardizedFileURL == target && $0.length == item.duration &&
                    $0.canPlay(item) && $0.matchesCensorTracks(of: item)
            }
            let cached = index.map { recent.remove(at: $0) }
            installLocked(cached, for: item.id)
        }
    }

    /// Reads what the timeline builder needs from an opened file.
    static func load(_ asset: AVURLAsset, video: AVAssetTrack?, audio: [AVAssetTrack], length: Time,
                     fileIdentity: MediaFileIdentity? = nil) async -> Loaded {
        var size = CGSize.zero, transform = CGAffineTransform.identity
        if let video, let (s, t) = try? await video.load(.naturalSize, .preferredTransform) { size = s; transform = t }
        return Loaded(asset: asset, video: video, audio: audio.first, naturalSize: size, preferredTransform: transform,
                      length: length, audioTracks: audio, fileIdentity: fileIdentity, hold: await PictureHold.load(video))
    }

    /// Opens a file that isn't part of a project (the black filler video).
    static func open(_ url: URL) async -> Loaded? {
        let identity = await MediaFileIdentity.read(url)
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let duration = try? await asset.load(.duration), duration.isNumeric, duration > .zero else { return nil }
        let video = try? await asset.loadTracks(withMediaType: .video).first
        let audio = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        guard video != nil || !audio.isEmpty else { return nil }
        return await load(asset, video: video, audio: audio, length: Time(duration), fileIdentity: identity)
    }

    enum ImportFailure: LocalizedError {
        /// A picture the system can't read.
        case unreadablePicture
        /// A file with no picture or sound in it, or one that plays for no time.
        case noPictureOrSound

        var errorDescription: String? {
            switch self {
            case .unreadablePicture: return "the picture can't be read"
            case .noPictureOrSound: return "no video or sound was found in it"
            }
        }
    }

    /// Copies a file into the project and reads what it is. The original is left alone, unless `moving`: a
    /// temporary file of the app's own is moved in instead, which is quicker for a large video.
    func importFile(at source: URL, name: String? = nil, moving: Bool = false) async throws -> MediaItem {
        let staged = try await stageImport(at: source, name: name, moving: moving)
        if let playback = staged.playback { install(playback, for: staged.item.id) }
        return staged.item
    }

    struct Staged {
        let item: MediaItem
        let playback: Loaded?
        let revision: MediaFileIdentity
    }

    /// Only for a staged item that hasn't been published in the project.
    /// If Files has replaced it since the probe, leave the new recording alone.
    func discard(_ staged: Staged) {
        let target = url(staged.item)
        recordPhotos([(staged.item.fileName, nil)])
        if MediaFileIdentity.readOnWorker(target) == staged.revision {
            try? FileManager.default.removeItem(at: target)
        }
    }

    /// Keep the exact tracks verified during import. The caller publishes them only after accepting the batch.
    func stageImport(at source: URL, name: String? = nil, moving: Bool = false,
                     expected: MediaFileIdentity? = nil, id: UUID = UUID(),
                     progress: (@Sendable (Double) -> Void)? = nil) async throws -> Staged {
        let ext = source.pathExtension.isEmpty ? "mov" : source.pathExtension.lowercased()
        let fileName = id.uuidString + "." + ext
        let target = folder.appendingPathComponent(fileName)
        let revision = try await MediaImportStorage.install(source, at: target, moving: moving,
                                                            expected: expected, progress: progress)
        do {
            try Task.checkCancellation()
            let staged = try await describe(target, id: id, name: name ?? source.deletingPathExtension().lastPathComponent,
                                            revision: revision)
            try Task.checkCancellation()
            guard MediaFileIdentity.readOnWorker(target) == revision else { throw MediaImportStorage.Changed() }
            return staged
        } catch {
            recordPhotos([(fileName, nil)])
            if MediaFileIdentity.readOnWorker(target) == revision { try? FileManager.default.removeItem(at: target) }
            throw error
        }
    }

    private func describe(_ url: URL, id: UUID, name: String, revision: MediaFileIdentity) async throws -> Staged {
        let type = UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .image) == true {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw ImportFailure.unreadablePicture }
            let animation = AnimatedImage.animation(of: source)
            let index = StillImage.index(source, animated: animation != nil)
            guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  var w = props[kCGImagePropertyPixelWidth] as? Int, var h = props[kCGImagePropertyPixelHeight] as? Int
            else { throw ImportFailure.unreadablePicture }
            // Orientations 5–8 are turned a quarter: the picture is shown upright, so its sides swap.
            if let o = props[kCGImagePropertyOrientation] as? Int, (5...8).contains(o) { swap(&w, &h) }
            var item = MediaItem(id: id, name: name, kind: .image, fileName: url.lastPathComponent, duration: .zero,
                                 width: w, height: h)
            // An animated GIF, APNG or WebP plays its frames by the clip's clock (AnimatedImages.swift).
            item.animation = animation
            recordPhotos([(item.fileName, revision)])
            return Staged(item: item, playback: nil, revision: revision)
        }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        var duration = try await asset.load(.duration)
        let video = try await asset.loadTracks(withMediaType: .video).first
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let audio = audioTracks.first
        // A file is as long as its longest track. Where the sound runs on a little after the last picture, a clip
        // reaching the file's end would end on frames with nothing in them, so such a video is as long as its
        // picture. A longer stretch of sound alone (a second or more) is kept.
        if let video, let picture = try? await video.load(.timeRange), picture.end.isNumeric, picture.end > .zero {
            let over = duration - picture.end
            if over > CMTime(value: 1, timescale: 1000), over < CMTime(value: 1, timescale: 1) { duration = picture.end }
        }
        guard duration.isNumeric, duration > .zero, video != nil || audio != nil else { throw ImportFailure.noPictureOrSound }
        var item = MediaItem(id: id, name: name, kind: video != nil ? .video : .audio, fileName: url.lastPathComponent,
                             duration: Time(duration), hasAudio: audio != nil)
        // Every sound track (game, microphone, voice chat…), each can be placed on its own (AudioStreams.swift).
        // An empty list records a verified silent video. Only legacy files still need discovery.
        item.audioStreams = await MediaLibrary.audioStreams(of: audioTracks)
        var naturalSize = CGSize.zero
        var preferredTransform = CGAffineTransform.identity
        if let video {
            let (size, transform, rate) = try await video.load(.naturalSize, .preferredTransform, .nominalFrameRate)
            guard let upright = ImportGeometry.upright(width: size.width, height: size.height, a: transform.a,
                                                        b: transform.b, c: transform.c, d: transform.d) else {
                throw ImportFailure.noPictureOrSound
            }
            naturalSize = size
            preferredTransform = transform
            item.width = upright.width
            item.height = upright.height
            if rate.isFinite, rate > 0, Double(rate) < Double(Int64.max) / 1000 { item.frameRate = MediaLibrary.frameRate(rate) }
            // HDR or not (HLG, PQ, Dolby Vision), for the project's colour suggestion and tone mapping (HDR.swift).
            item.color = await MediaLibrary.colorInfo(of: video)
        }
        let playback = Loaded(asset: asset, video: video, audio: audio, naturalSize: naturalSize,
                              preferredTransform: preferredTransform, length: item.duration, audioTracks: audioTracks,
                              fileIdentity: revision, hold: await PictureHold.load(video))
        guard playback.canPlay(item) else { throw ImportFailure.noPictureOrSound }
        return Staged(item: item, playback: playback, revision: revision)
    }

    /// What each sound track of a file is: its id, channels, name and language where the file gives them, and length.
    static func audioStreams(of tracks: [AVAssetTrack]) async -> [MediaAudioStream] {
        var out: [MediaAudioStream] = []
        for (index, track) in tracks.enumerated() {
            var stream = MediaAudioStream(index: index, trackID: Int(track.trackID))
            if let formats = try? await track.load(.formatDescriptions), let format = formats.first,
               let basic = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                stream.channels = Int(basic.mChannelsPerFrame)
            }
            if let range = try? await track.load(.timeRange), range.duration.isNumeric { stream.duration = Time(range.duration) }
            if let enabled = try? await track.load(.isEnabled) { stream.enabled = enabled }
            let tag = (try? await track.load(.extendedLanguageTag)) ?? nil
            let code = (try? await track.load(.languageCode)) ?? nil
            // "und" (undetermined) is what most recorders write: no language.
            if let language = tag ?? code, !language.isEmpty, language != "und" { stream.language = language }
            stream.name = await trackName(track)
            out.append(stream)
        }
        return out
    }

    /// A track's name where the file has one (QuickTime's track name, a title, or a handler name other than the
    /// usual "Core Media Audio" / "SoundHandler").
    static func trackName(_ track: AVAssetTrack) async -> String? {
        guard let metadata = try? await track.load(.metadata) else { return nil }
        let ids: [AVMetadataIdentifier] = [.quickTimeUserDataTrackName, .commonIdentifierTitle,
                                           .quickTimeMetadataDisplayName, .iTunesMetadataSongName]
        for id in ids {
            for entry in AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: id) {
                if let text = try? await entry.load(.stringValue) {
                    let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let generic = ["core media audio", "soundhandler", "sound handler", "apple sound media handler"]
                    if !name.isEmpty, !generic.contains(name.lowercased()) { return name }
                }
            }
        }
        return nil
    }

    /// What a video track's picture is, from its format description: transfer function, primaries, bit depth,
    /// and Dolby Vision (a 'dvh1' / 'dvhe' track, or one with a Dolby Vision configuration box, as iPhones write).
    static func colorInfo(of track: AVAssetTrack) async -> MediaColorInfo? {
        guard let formats = try? await track.load(.formatDescriptions), let format = formats.first else { return nil }
        let ext = (CMFormatDescriptionGetExtensions(format) as? [String: Any]) ?? [:]
        let transfer = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String
        let primaries = ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String
        let depth = (ext[kCMFormatDescriptionExtension_BitsPerComponent as String] as? NSNumber)?.intValue
        let atoms = (ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any]) ?? [:]
        let codec = CMFormatDescriptionGetMediaSubType(format)
        // 'dvh1' and 'dvhe': Dolby Vision HEVC.
        let dolbyCodecs: Set<FourCharCode> = [0x6476_6831, 0x6476_6865]
        let dolby = dolbyCodecs.contains(codec) || ["dvcC", "dvvC", "dvwC"].contains { atoms[$0] != nil }
        return MediaColorInfo.detect(transferFunction: transfer, primaries: primaries, dolbyVision: dolby, bitDepth: depth)
    }

    static func frameRate(_ fps: Float) -> FrameRate {
        let known: [FrameRate] = [.ntsc24, .fps24, .fps25, .ntsc30, .fps30, .fps50, .ntsc60, .fps60, FrameRate(120), FrameRate(240)]
        if let match = known.first(where: { abs($0.framesPerSecond - Double(fps)) < 0.005 }) { return match }
        return FrameRate(Int64((Double(fps) * 1000).rounded()), 1000)
    }
}

extension PictureHold {
    /// Loaded once per asset, never from the main-thread composition builder.
    static func load(_ video: AVAssetTrack?) async -> PictureHold {
        guard let video else { return PictureHold() }
        var timing = PictureHold()
        if let span = try? await video.load(.timeRange), span.start.isNumeric,
           span.duration.isNumeric, span.duration > .zero {
            timing.track = TimeRange(start: Time(span.start), duration: Time(span.duration))
        }
        if let shortest = try? await video.load(.minFrameDuration), shortest.isNumeric, shortest > .zero {
            timing.minimum = Time(shortest)
        }
        if let rate = try? await video.load(.nominalFrameRate), rate.isFinite, rate > 0, rate < 1_000_000 {
            timing.nominal = MediaLibrary.frameRate(rate).frame
        }
        return timing
    }
}
