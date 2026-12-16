import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// In-memory only. Track numbers and URLs can both survive a replacement in Files.
struct MediaFileIdentity: Hashable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    private let size: off_t
    private let modifiedSeconds, modifiedNanos, changedSeconds, changedNanos: Int64

    private init?(_ info: stat) {
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_ino != 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        #if canImport(Darwin)
        let modified = info.st_mtimespec, changed = info.st_ctimespec
        #else
        let modified = info.st_mtim, changed = info.st_ctim
        #endif
        modifiedSeconds = Int64(modified.tv_sec)
        modifiedNanos = Int64(modified.tv_nsec)
        changedSeconds = Int64(changed.tv_sec)
        changedNanos = Int64(changed.tv_nsec)
    }

    /// A same-volume rename can update ctime. Only use this across the
    /// publication of a private file, never to approve a changed recording.
    func matchesAfterRename(_ published: Self) -> Bool {
        device == published.device && inode == published.inode && size == published.size
            && modifiedSeconds == published.modifiedSeconds && modifiedNanos == published.modifiedNanos
    }

    /// The descriptor follows the inode. A writer in Files can edit that
    /// same inode immediately after the move, before we read its new ctime.
    func publishedIdentity(handle: FileHandle, at destination: URL) -> MediaFileIdentity? {
        guard let after = Self.readOnWorker(handle), matchesAfterRename(after),
              Self.readOnWorker(destination) == after else { return nil }
        return after
    }

    var byteCount: Int64 { Int64(size) }

    /// Deterministic across launches. Only the render plan's SHA-256 digest reaches disk.
    var renderToken: String {
        "\(device):\(inode):\(size):\(modifiedSeconds):\(modifiedNanos):\(changedSeconds):\(changedNanos)"
    }

    static func read(_ url: URL) async -> Self? {
        await Task.detached(priority: Task.currentPriority) { readOnWorker(url) }.value
    }

    /// For non-main decoding queues. Never called on a warm frame.
    static func readOnWorker(_ url: URL) -> Self? {
        guard url.isFileURL else { return nil }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return Self(info)
    }

    /// Verify the open file itself, even if the pathname is changed mid-read.
    static func readOnWorker(_ handle: FileHandle) -> Self? {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return nil }
        return Self(info)
    }

    #if canImport(Darwin)
    final class Watch: @unchecked Sendable {
        private let source: DispatchSourceFileSystemObject
        fileprivate init(_ source: DispatchSourceFileSystemObject) { self.source = source }
        deinit { source.cancel() }
    }

    /// Observe the verified file itself, without polling. Releasing the last
    /// reference cancels the watch, even if preparation was interrupted.
    func watch(_ url: URL, changed: @escaping @MainActor @Sendable () -> Void) async -> Watch? {
        guard url.isFileURL else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> Watch? in
            let fd = open(url.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { return nil }
            var info = stat()
            guard fstat(fd, &info) == 0, Self(info) == self else {
                close(fd)
                return nil
            }
            let watcher = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .revoke], queue: .global())
            watcher.setCancelHandler { close(fd) }
            watcher.setEventHandler { Task { @MainActor in changed() } }
            watcher.resume()
            return Watch(watcher)
        }.value
    }
    #endif
}
