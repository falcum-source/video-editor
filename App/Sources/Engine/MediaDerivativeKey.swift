import EditorCore
import Foundation

/// Filename, duration, stream IDs and even file size can all survive a
/// replacement in Files. Keep the loaded source revision in both disk keys.
/// Old files without evidence of the original revision are never promoted.
enum MediaDerivativeKey {
    static func proxy(_ item: MediaItem, revision: MediaFileIdentity, hdr: Bool = false) -> String {
        ProxyCacheKey.fileName(mediaID: item.id, fileName: item.fileName + "\0proxy-v2:" + revision.renderToken,
                               byteCount: revision.byteCount, hdr: hdr)
    }

    static func reversed(_ item: MediaItem, revision: MediaFileIdentity, mediaFolder: URL) -> (video: URL, audio: URL) {
        let folder = mediaFolder.deletingLastPathComponent()
            .appendingPathComponent("Cache", isDirectory: true).appendingPathComponent("Reversed", isDirectory: true)
        // Time zero in this file represents item.duration, not the asset's
        // encoded duration. Keep differing imported end frames separate too.
        let key = item.fileName + "\0reverse-v2:" + revision.renderToken + ":" + String(item.duration.flicks)
        let base = item.id.uuidString + "-" + ProxyCacheKey.fingerprint(key)
        // The old 8-bit picture is unsafe even when the project was saved
        // before HDR metadata was recorded. Verified PCM remains reusable.
        return (folder.appendingPathComponent(base + "-reversed-v3.mov"), folder.appendingPathComponent(base + "-reversed.caf"))
    }
}
