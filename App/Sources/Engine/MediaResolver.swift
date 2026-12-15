import EditorCore
import Foundation

/// Which opened file the timeline builder reads for each media item. The preview can read another file than export
/// for the same item (a proxy, or another prepared copy) while the item, its timing and its placement stay the same:
/// the copy must have the original's length and timing, and placement maths keeps using the item's own size.
struct MediaResolver {
    /// The opened file to read for a media item; nil: the item can't be played.
    let entry: (UUID) -> MediaLibrary.Loaded?

    /// The project's own files, as imported. What export always reads.
    static func originals(_ library: MediaLibrary) -> MediaResolver {
        MediaResolver { library.entry($0) }
    }

    /// `first` where it has a file for the item, else this one.
    func preferring(_ first: @escaping (UUID) -> MediaLibrary.Loaded?) -> MediaResolver {
        let rest = entry
        return MediaResolver { first($0) ?? rest($0) }
    }
}
