import EditorCore
import Foundation

/// The cache is shared across iPad windows. Give each writer a private
/// partial, still identifiable by the normal media prefix and partial suffix.
struct ProxyPublication {
    private static let process = UUID().uuidString
    let final: URL
    let partial: URL

    init(_ final: URL) {
        self.final = final
        let stem = final.deletingPathExtension().lastPathComponent
        let name = ProxyCacheKey.partialName("\(stem)-\(Self.process)-\(UUID().uuidString).mov")
        partial = final.deletingLastPathComponent().appendingPathComponent(name)
    }

    /// The writer cleans its own file on every return. Only restart cleanup
    /// may remove another writer's abandoned partial.
    static func belongsToCurrentProcess(_ name: String) -> Bool {
        ProxyCacheKey.isPartial(name) && name.contains("-\(process)-")
    }

    func discard() { try? FileManager.default.removeItem(at: partial) }

    /// Both writers target the same source revision and format. Keep the
    /// first complete file, including any reader already using it.
    func publish() -> Bool {
        do {
            try FileManager.default.moveItem(at: partial, to: final)
            return true
        } catch {
            return MediaFileIdentity.readOnWorker(final) != nil
        }
    }
}
