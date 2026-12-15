import Foundation

enum GalleryTransfer {
    static let type = "com.destinovacall.editor.gallery-selection"

    // Local Photos identifiers must not be offered to other apps as strings.
    static func provider(for ids: [String]) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: type, visibility: .ownProcess) { complete in
            do { complete(try JSONEncoder().encode(ids), nil) }
            catch { complete(nil, error) }
            return nil
        }
        return provider
    }
}
