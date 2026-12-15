import Combine
import Foundation
import Photos
import UIKit

/// What the app may see of the photo library.
enum GalleryAccess: Equatable {
    /// Not asked yet: `requestAccess()` shows the system's question.
    case notAsked
    /// Everything.
    case full
    /// Only the items the user chose; `chooseMoreItems()` lets them change that.
    case limited
    /// Turned off in Settings: `openSettings()`.
    case denied
    /// Not allowed on this device (parental controls…); the user can't change it.
    case restricted

    var canRead: Bool { self == .full || self == .limited }

    init(_ status: PHAuthorizationStatus) {
        switch status {
        case .authorized: self = .full
        case .limited: self = .limited
        case .denied: self = .denied
        case .restricted: self = .restricted
        case .notDetermined: self = .notAsked
        @unknown default: self = .denied
        }
    }
}

/// Which items an album shows.
enum GalleryFilter: CaseIterable {
    case all, videos, photos
}

/// One album of the photo library.
struct GalleryAlbum: Identifiable, Hashable {
    enum Kind: Hashable {
        case recents, videos, favorites, slowMotion, screenRecordings, user
    }

    /// Stays the same between launches (the album's identifier; the kind's name for the built-in ones).
    let id: String
    /// As the Photos app names it, in the user's language.
    let title: String
    let kind: Kind
    /// How many items it has under the gallery's current filter.
    let count: Int
    fileprivate let collection: PHAssetCollection?

    static func == (a: GalleryAlbum, b: GalleryAlbum) -> Bool { a.id == b.id && a.count == b.count && a.title == b.title }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// One video or photo of the library.
struct GalleryItem: Identifiable, Hashable {
    /// The library's identifier for it; what `importFromGallery` takes.
    let id: String
    let isVideo: Bool
    /// Seconds, for showing only (0 for a photo).
    let duration: TimeInterval
    let creationDate: Date?
    let pixelWidth: Int
    let pixelHeight: Int
    let isFavorite: Bool
    /// A slow-motion video (it comes in at its full frame rate).
    let isSlowMotion: Bool
    /// For the engine's thumbnail requests; screens don't need it.
    let asset: PHAsset

    init(_ asset: PHAsset) {
        self.asset = asset
        id = asset.localIdentifier
        isVideo = asset.mediaType == .video
        duration = asset.duration
        creationDate = asset.creationDate
        pixelWidth = asset.pixelWidth
        pixelHeight = asset.pixelHeight
        isFavorite = asset.isFavorite
        isSlowMotion = asset.mediaSubtypes.contains(.videoHighFrameRate)
    }

    static func == (a: GalleryItem, b: GalleryItem) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// The items of an album, newest first, read only when asked for: an album of 50 000 photos costs nothing until
/// its items are shown. For a grid, `ForEach(0..<items.count, id: \.self) { items.item(at: $0) }` reads only the
/// visible ones.
struct GalleryItems: RandomAccessCollection {
    fileprivate let result: PHFetchResult<PHAsset>?

    static let empty = GalleryItems(result: nil)

    var count: Int { result?.count ?? 0 }
    var startIndex: Int { 0 }
    var endIndex: Int { count }
    subscript(position: Int) -> GalleryItem { item(at: position) }

    func item(at index: Int) -> GalleryItem { GalleryItem(result!.object(at: index)) }

    fileprivate func assets(in range: Range<Int>) -> [PHAsset] {
        guard let result else { return [] }
        let clamped = range.clamped(to: 0..<result.count)
        guard !clamped.isEmpty else { return [] }
        return result.objects(at: IndexSet(integersIn: clamped))
    }
}

/// The user's photo library inside the app: albums, their videos and photos, and thumbnails. One for the whole app
/// (`PhotoGallery.shared`). Nothing is read from the library until `requestAccess()` has been called.
@MainActor
final class PhotoGallery: NSObject, ObservableObject {
    static let shared = PhotoGallery()

    @Published private(set) var authorization = GalleryAccess(PHPhotoLibrary.authorizationStatus(for: .readWrite))
    /// Recents, Videos, Favorites, Slo-mo, Screen recordings (those that have items), then the user's albums by name.
    @Published private(set) var albums: [GalleryAlbum] = []
    /// The album being shown (`show(_:)`); Recents at first.
    @Published private(set) var album: GalleryAlbum?
    /// The items of `album` under `filter`. Replaced when the library changes.
    @Published private(set) var items = GalleryItems.empty
    /// Videos, photos or both. Setting it reloads `albums` and `items`.
    @Published var filter: GalleryFilter = .all {
        didSet { if filter != oldValue { reload() } }
    }

    private let images = PHCachingImageManager()
    private var observing = false

    override init() {
        super.init()
        images.allowsCachingHighQualityImages = false
    }

    deinit {
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
    }

    // MARK: Access

    /// Asks for access if it wasn't asked yet (the system's question), then loads the albums. Call it when the
    /// gallery is shown; asking again does nothing.
    func requestAccess() async {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        accessChanged(status)
    }

    /// Reads the access again, e.g. when the app comes back from Settings.
    func refreshAccess() {
        accessChanged(PHPhotoLibrary.authorizationStatus(for: .readWrite))
    }

    /// With limited access: the system's screen to pick which items the app may see. The gallery updates by itself
    /// afterwards. `controller`: what to show it from; the app's front screen if nil.
    func chooseMoreItems(from controller: UIViewController? = nil) {
        guard authorization == .limited, let from = controller ?? PhotoGallery.frontController() else { return }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: from)
    }

    /// The app's page in Settings, where access can be turned on.
    func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private func accessChanged(_ status: PHAuthorizationStatus) {
        let access = GalleryAccess(status)
        if authorization != access { authorization = access }
        guard access.canRead else {
            albums = []; album = nil; items = .empty
            return
        }
        // Registered only once access is given: registering earlier can bring up the system's question by itself.
        if !observing {
            PHPhotoLibrary.shared().register(self)
            observing = true
        }
        reload()
    }

    // MARK: Albums and items

    /// Shows an album's items in `items`.
    func show(_ album: GalleryAlbum) {
        self.album = album
        items = self.items(in: album)
    }

    /// An album's items under the current filter, newest first.
    func items(in album: GalleryAlbum) -> GalleryItems {
        guard authorization.canRead else { return .empty }
        return GalleryItems(result: fetch(album.kind, in: album.collection))
    }

    /// Items by their identifiers (the order of `ids`); those no longer in the library are left out.
    nonisolated static func assets(_ ids: [String]) -> [PHAsset] {
        let found = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var byID: [String: PHAsset] = [:]
        found.enumerateObjects { asset, _, _ in byID[asset.localIdentifier] = asset }
        return ids.compactMap { byID[$0] }
    }

    private func reload() {
        guard authorization.canRead else { return }
        albums = loadAlbums()
        // The album shown stays shown if it still exists; else Recents.
        let shown = album.flatMap { a in albums.first { $0.id == a.id } } ?? albums.first
        album = shown
        items = shown.map { self.items(in: $0) } ?? .empty
    }

    private func loadAlbums() -> [GalleryAlbum] {
        var list: [GalleryAlbum] = []
        let smart: [(PHAssetCollectionSubtype, GalleryAlbum.Kind)] = [
            (.smartAlbumUserLibrary, .recents), (.smartAlbumVideos, .videos), (.smartAlbumFavorites, .favorites),
            (.smartAlbumSlomoVideos, .slowMotion),
        ]
        for (subtype, kind) in smart {
            // Photos-only filter: the video albums have nothing to show.
            if filter == .photos, kind == .videos || kind == .slowMotion { continue }
            let found = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil)
            guard let collection = found.firstObject else { continue }
            let count = fetch(kind, in: collection).count
            // Recents is always there, even empty; the others only when they have something.
            guard kind == .recents || count > 0 else { continue }
            list.append(GalleryAlbum(id: "\(kind)", title: collection.localizedTitle ?? PhotoGallery.title(kind),
                                     kind: kind, count: count, collection: collection))
        }
        // Screen recordings have no smart album on every iOS version: they are found by their kind instead.
        if filter != .photos {
            let count = fetch(.screenRecordings, in: nil).count
            if count > 0 {
                list.append(GalleryAlbum(id: "screenRecordings", title: PhotoGallery.title(.screenRecordings),
                                         kind: .screenRecordings, count: count, collection: nil))
            }
        }
        var user: [GalleryAlbum] = []
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        albums.enumerateObjects { collection, _, _ in
            let count = self.fetch(.user, in: collection).count
            guard count > 0 else { return }
            user.append(GalleryAlbum(id: collection.localIdentifier, title: collection.localizedTitle ?? "Album",
                                     kind: .user, count: count, collection: collection))
        }
        user.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        return list + user
    }

    private func fetch(_ kind: GalleryAlbum.Kind, in collection: PHAssetCollection?) -> PHFetchResult<PHAsset> {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        var rules: [NSPredicate] = []
        switch filter {
        case .all:
            rules.append(NSPredicate(format: "mediaType == %d || mediaType == %d",
                                     PHAssetMediaType.video.rawValue, PHAssetMediaType.image.rawValue))
        case .videos:
            rules.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue))
        case .photos:
            rules.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue))
        }
        if kind == .screenRecordings {
            rules.append(NSPredicate(format: "(mediaSubtypes & %d) != 0",
                                     Int(PHAssetMediaSubtype.videoScreenRecording.rawValue)))
        }
        options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: rules)
        if let collection { return PHAsset.fetchAssets(in: collection, options: options) }
        return PHAsset.fetchAssets(with: options)
    }

    private static func title(_ kind: GalleryAlbum.Kind) -> String {
        switch kind {
        case .recents: return "Recents"
        case .videos: return "Videos"
        case .favorites: return "Favorites"
        case .slowMotion: return "Slo-mo"
        case .screenRecordings: return "Screen Recordings"
        case .user: return "Album"
        }
    }

    // MARK: Thumbnails

    /// A thumbnail of an item, `size` in pixels (points × the screen's scale). `done` is called on the main thread,
    /// often twice: a quick rough picture first, then the sharp one. Returns a number for `cancelThumbnail`.
    @discardableResult
    func thumbnail(for item: GalleryItem, size: CGSize, done: @escaping (UIImage?, Bool) -> Void) -> PHImageRequestID {
        images.requestImage(for: item.asset, targetSize: size, contentMode: .aspectFit,
                            options: PhotoGallery.thumbnailOptions) { image, info in
            guard info?[PHImageCancelledKey] as? Bool != true else { return }
            let inCloud = info?[PHImageResultIsInCloudKey] as? Bool == true
            if Thread.isMainThread { done(image, inCloud) } else { DispatchQueue.main.async { done(image, inCloud) } }
        }
    }

    /// For a cell that scrolled away before its thumbnail came.
    func cancelThumbnail(_ request: PHImageRequestID) {
        images.cancelImageRequest(request)
    }

    /// Prepares the thumbnails of `items` positions `range` (those about to scroll into view), at the same `size`
    /// as `thumbnail(for:size:done:)` asks for.
    func startCaching(_ items: GalleryItems, range: Range<Int>, size: CGSize) {
        let assets = items.assets(in: range)
        guard !assets.isEmpty else { return }
        images.startCachingImages(for: assets, targetSize: size, contentMode: .aspectFit,
                                  options: PhotoGallery.thumbnailOptions)
    }

    /// Those that scrolled far away.
    func stopCaching(_ items: GalleryItems, range: Range<Int>, size: CGSize) {
        let assets = items.assets(in: range)
        guard !assets.isEmpty else { return }
        images.stopCachingImages(for: assets, targetSize: size, contentMode: .aspectFit,
                                 options: PhotoGallery.thumbnailOptions)
    }

    /// When the gallery is closed.
    func stopCachingAll() {
        images.stopCachingImagesForAllAssets()
    }

    private static let thumbnailOptions: PHImageRequestOptions = {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        // Items kept only in iCloud have a small thumbnail to download.
        options.isNetworkAccessAllowed = true
        return options
    }()

    // MARK: Helpers

    private static func frontController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var front = window?.rootViewController
        while let next = front?.presentedViewController { front = next }
        return front
    }
}

extension PhotoGallery: PHPhotoLibraryChangeObserver {
    /// Comes on a background thread whenever the library changes (a new video, an album renamed, more items
    /// chosen with limited access).
    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in self.libraryChanged(changeInstance) }
    }

    private func libraryChanged(_ change: PHChange) {
        // Limited access: choosing items can also change the access itself.
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if GalleryAccess(status) != authorization {
            accessChanged(status)
            return
        }
        guard authorization.canRead else { return }
        if let result = items.result, let details = change.changeDetails(for: result) {
            items = GalleryItems(result: details.fetchResultAfterChanges)
        }
        // Counts and names may have changed too; cheap next to the items.
        let shownID = album?.id
        albums = loadAlbums()
        if let shownID {
            if let same = albums.first(where: { $0.id == shownID }) {
                album = same
            } else {
                // The album shown was deleted.
                reload()
            }
        }
    }
}
