import EditorCore
import Foundation
import UIKit
import UniformTypeIdentifiers
import os

// Pasting and dropping media from other apps: a GIF or picture copied in Safari, Discord, Messages or Photos, a
// video copied in Files or Photos, or any of them dragged in from Split View or Slide Over, straight into the project
// without saving it to Photos first. The kinds and the reading are MediaTransfer.swift's.
// docs/effects-and-keyframes.md, "Paste and drop media".
//
// The paste-permission prompt ("Allow Paste"): iOS asks the user the first time an app READS another app's
// clipboard contents (`itemProviders`, `image`, `string`, `url`, `items`…) on its own. Checking what KINDS are there
// (`hasImages`, `hasURLs`, `types`, `contains(pasteboardTypes:)`, `detectPatterns`) asks nothing. A paste the user
// starts with the system's own paste control (`UIPasteControl`, SwiftUI `PasteButton`), the Edit menu's Paste or a
// ⌘V key command doesn't ask either. So `canPasteMedia` only checks kinds, and the screens read the clipboard only
// from one of those.
extension EditorModel {
    /// The type identifiers paste and drop take: for `UIPasteConfiguration(acceptableTypeIdentifiers:)`, SwiftUI's
    /// `PasteButton(supportedContentTypes:)` (`acceptedMediaTypes`) and `.onDrop(of:)`. Clips copied in the editor
    /// (`ClipClipboard.typeIdentifier`) first: they go through the same paste and drop (EditorModel+Clipboard.swift).
    static var pasteableTypeIdentifiers: [String] { acceptedMediaTypes.map(\.identifier) }
    static var acceptedMediaTypes: [UTType] { [.destinovaClips] + MediaTransfer.acceptedTypes }

    /// Whether the clipboard seems to hold media (a picture, video, sound, or a link that may lead to one). Cheap
    /// and shows no prompt: it only looks at the kinds, never the contents. A link to a web page also counts; its
    /// paste then says it isn't media.
    var canPasteMedia: Bool { canPasteMedia(from: .general) }

    func canPasteMedia(from pasteboard: UIPasteboard) -> Bool {
        if pasteboard.hasImages || pasteboard.hasURLs { return true }
        let types = (pasteboard.types(forItemSet: nil) ?? []).flatMap { $0 }.compactMap(UTType.init)
        return types.contains { type in MediaTransfer.acceptedTypes.contains { type.conforms(to: $0) } }
    }

    /// Brings in every picture, video or sound on the clipboard and puts it on the timeline at the playhead, as one
    /// undo step (linked sound, fit and the first video's frame rate as for any import). Gives the new media items'
    /// ids, in the clipboard's order. Clips copied in the editor are pasted as clips instead (`pasteClips`) and
    /// give none. Reads the clipboard: call it only from a paste the user started (⌘V, the Edit menu), or iOS asks
    /// them to allow it; `UIPasteControl` and `PasteButton` hand their items to `pasteMedia(_:)` instead.
    /// `pasteProgress` shows how far it got; `message` says what couldn't be pasted.
    @MainActor
    @discardableResult
    func pasteMedia(from pasteboard: UIPasteboard = .general) async -> [UUID] {
        // Clips copied in the editor are pasted as clips (gives no media ids).
        if canPasteClips(from: pasteboard) {
            if let board = clipboardContents(from: pasteboard) { await pasteClips(board) }
            return []
        }
        let png = MediaTransfer.PasteboardPNG(pasteboard)
        let providers = pasteboard.itemProviders
        guard !providers.isEmpty else {
            message = "Nothing to paste."
            return []
        }
        return await pasteMedia(providers, pngFallback: providers.count == 1 ? png : nil)
    }

    /// The same for items the system's paste control (`UIPasteControl`'s `paste(itemProviders:)`, SwiftUI's
    /// `PasteButton`) handed over.
    @MainActor
    @discardableResult
    func pasteMedia(_ providers: [NSItemProvider]) async -> [UUID] {
        await pasteMedia(providers, pngFallback: nil)
    }

    @MainActor
    private func pasteMedia(_ providers: [NSItemProvider], pngFallback: MediaTransfer.PasteboardPNG?) async -> [UUID] {
        if await handleClipDrop(providers, at: nil, track: nil) { return [] }
        return await transfer(providers, at: nil, track: nil, verb: .paste, pngFallback: pngFallback)
    }

    /// Media dragged in from another app (`.onDrop`, `dropDestination`, `UIDropInteraction`): placed at `time` on
    /// `track` (where it was dropped on the timeline), or at the playhead on the first free tracks when nil (dropped
    /// on the media panel or the preview). A track of the wrong kind or a locked one is passed over for the first
    /// that takes the media. Several items follow each other. Gives the new media items' ids.
    @MainActor
    @discardableResult
    func importDropped(_ providers: [NSItemProvider], at time: Time?, track: UUID?) async -> [UUID] {
        // Clips dragged from another window of the app (`dragItemProvider`): pasted there, the lowest copied track
        // of the dropped-on track's kind on it.
        if await handleClipDrop(providers, at: time, track: track) { return [] }
        return await transfer(providers, at: time, track: track, verb: .drop)
    }

    /// Loading a drag from another window can finish after the user has
    /// opened a different sequence. Never redirect it to that new timeline.
    @MainActor
    private func handleClipDrop(_ providers: [NSItemProvider], at time: Time?, track: UUID?) async -> Bool {
        guard providers.contains(where: { $0.hasItemConformingToTypeIdentifier(ClipClipboard.typeIdentifier) })
        else { return false }
        player.pause()
        let destination = rootProject, path = timelinePath, playhead = player.time
        guard let board = await clipboard(in: providers) else {
            message = "Couldn’t read the copied clips."
            return true
        }
        guard !Task.isCancelled, !retired else { return true }
        guard !player.isPlaying, player.time == playhead, destination == rootProject, path == timelinePath else {
            message = "The timeline changed during paste. Try again."
            return true
        }
        let kind = track.flatMap { project.track($0)?.kind }
        await pasteClips(board, at: time ?? playhead, videoTrack: kind == .video ? track : nil, audioTrack: kind == .audio ? track : nil)
        return true
    }

    enum TransferVerb {
        case paste, drop

        var namePrefix: String { self == .paste ? "Pasted" : "Dropped" }
        var word: String { self == .paste ? "paste" : "add" }
    }

    @MainActor
    private func transfer(_ providers: [NSItemProvider], at time: Time?, track: UUID?, verb: TransferVerb,
                          pngFallback: MediaTransfer.PasteboardPNG? = nil) async -> [UUID] {
        guard !providers.isEmpty else {
            if verb == .paste { message = "Nothing to paste." }
            return []
        }
        // A task of its own, so it runs to its end even if the screen that started it goes away.
        return await Task { @MainActor in
            await self.runTransfer(providers, at: time, track: track, verb: verb, pngFallback: pngFallback)
        }.value
    }

    @MainActor
    private func runTransfer(_ providers: [NSItemProvider], at time: Time?, track: UUID?, verb: TransferVerb,
                             pngFallback: MediaTransfer.PasteboardPNG?) async -> [UUID] {
        imports += 1
        defer { imports -= 1 }
        let destination = time ?? player.time, path = timelinePath
        let progress = pasteProgress
        progress.begin(providers.count)
        let generation = progress.generation
        defer { progress.end() }
        var used = Set(rootProject.media.map(\.name))
        var batch: MediaImportBatch
        do { batch = try MediaImportBatch(root: store.root) }
        catch { message = "Couldn’t prepare the import. Check available storage."; return [] }
        defer { batch.cleanUp() }
        var failures: [Error] = []
        for (index, provider) in providers.enumerated() {
            if isGone { break }
            progress.item(index)
            // The names are worked out here, on the main thread, before the reading goes off it.
            var names: [MediaTransfer.Kind: String] = [:]
            for kind in MediaTransfer.Kind.allCases {
                names[kind] = EditorModel.freeName("\(verb.namePrefix) \(kind.title)", used: used)
            }
            let chosen = names
            let file: MediaTransfer.File
            do {
                file = try await MediaTransfer.load(provider, pngFallback: pngFallback,
                                                    name: { chosen[$0] ?? verb.namePrefix }) { part in
                    Task { @MainActor in progress.within(index, part, generation: generation) }
                }
            } catch {
                let types = provider.registeredTypeIdentifiers.joined(separator: ", ")
                importLog.error("\(verb.namePrefix, privacy: .public) item failed (\(types, privacy: .public)): \(String(describing: error), privacy: .private)")
                failures.append(error)
                continue
            }
            used.insert(file.name)
            defer { file.remove() }
            do {
                try await batch.add(file.url, index: index, name: file.name, moving: true)
            } catch {
                failures.append(error)
            }
        }
        let staged = await prepareImports(batch, progress: progress) { _, error in failures.append(error) }
        if !failures.isEmpty { message = EditorModel.transferMessage(failures, of: providers.count, verb: verb) }
        return await commitImports(staged, at: destination, track: track, path: path)
    }

    /// "Pasted GIF 1", or the next number not taken.
    static func freeName(_ base: String, used: Set<String>) -> String {
        var n = 1
        while used.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    private static func transferMessage(_ failures: [Error], of count: Int, verb: TransferVerb) -> String {
        let all = failures.count == count
        let unsupported = failures.allSatisfy {
            guard let failure = $0 as? MediaTransfer.Failure, case .unsupported = failure else { return false }
            return true
        }
        if all, unsupported {
            return verb == .paste ? "Nothing to paste: what is copied isn't a picture, video or sound."
                : "Nothing to add: what was dropped isn't a picture, video or sound."
        }
        let reason = failures.first.map { error -> String in
            if EditorModel.isOutOfSpace(error) { return "the storage is full" }
            return error.localizedDescription
        } ?? ""
        if !all { return "Added \(count - failures.count) of \(count) items. \(reason)" }
        let what = count == 1 ? "it" : "them"
        return "Couldn't \(verb.word) \(what): \(reason)."
    }
}
