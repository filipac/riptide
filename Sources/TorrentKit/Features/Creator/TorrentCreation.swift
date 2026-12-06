import Foundation

/// What a torrent made from `url` will contain, read the way libtorrent's `list_files` reads it:
/// every regular file below the folder; hidden ones are left out unless `includingHidden`
/// (matching `CreateOptions.skipHiddenFiles`).
public struct SourceSummary: Sendable, Equatable {
    public let url: URL
    public let isDirectory: Bool
    public let fileSizes: [Int64]
    /// Paths (relative to the folder) of files whose name or folder starts with "." — .DS_Store and the like.
    /// Many private trackers reject torrents that contain them, so creation skips them by default.
    public let hiddenFiles: [String]

    public var name: String { url.lastPathComponent }
    public var totalSize: Int64 { fileSizes.reduce(0, +) }
    public var fileCount: Int { fileSizes.count }

    public static func scan(_ url: URL, includingHidden: Bool = false, fileManager: FileManager = .default) throws -> SourceSummary {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        let root = try url.resourceValues(forKeys: Set(keys))
        guard root.isDirectory == true else {
            let resolved = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey])
            return SourceSummary(url: url, isDirectory: false, fileSizes: [Int64(resolved.fileSize ?? 0)],
                                 hiddenFiles: url.lastPathComponent.hasPrefix(".") ? [url.lastPathComponent] : [])
        }
        guard let walker = fileManager.enumerator(at: url, includingPropertiesForKeys: keys) else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        let prefix = url.standardizedFileURL.path.count + 1
        var sizes: [Int64] = []
        var hidden: [String] = []
        for case let item as URL in walker {
            // Symlinks are followed, as libtorrent does without its `symlinks` flag.
            guard let v = try? item.resolvingSymlinksInPath().resourceValues(forKeys: Set(keys)), v.isRegularFile == true
            else { continue }
            let relative = String(item.standardizedFileURL.path.dropFirst(prefix))
            let isHidden = relative.split(separator: "/").contains(where: { $0.hasPrefix(".") })
            if isHidden { hidden.append(relative) }
            if !isHidden || includingHidden { sizes.append(Int64(v.fileSize ?? 0)) }
        }
        return SourceSummary(url: url, isDirectory: true, fileSizes: sizes, hiddenFiles: hidden.sorted())
    }
}

/// One run of `TorrentSession.createTorrent` on a background thread, with cancel.
///
/// libtorrent can't stop hashing midway, so cancelling stops waiting: `run` throws `CancellationError` at
/// once, the hashing thread finishes in the background and its result is thrown away. The torrent is built
/// in a private temporary folder and only copied to `options.output` on success, so a cancelled or failed
/// run never leaves a partial file there (nor replaces an existing one).
public final class TorrentCreation: @unchecked Sendable {
    public let options: TorrentSession.CreateOptions
    private let lock = NSLock()
    private var cancelled = false
    private var continuation: CheckedContinuation<String, Error>?
    private let worker = DispatchGroup()

    public init(_ options: TorrentSession.CreateOptions) { self.options = options }

    public var isCancelled: Bool { lock.withLock { cancelled } }

    /// Returns the new torrent's id. `progress(done, total)` is called on the hashing thread, at most
    /// once per 0.1 % of pieces. Cancelling the calling task cancels the run.
    public func run(progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                // Entered before the continuation is visible to cancel(), so waitUntilFinished() can't miss it.
                worker.enter()
                let alreadyCancelled: Bool = lock.withLock {
                    if !cancelled { continuation = cont }
                    return cancelled
                }
                if alreadyCancelled {
                    worker.leave()
                    return cont.resume(throwing: CancellationError())
                }
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    defer { worker.leave() }
                    work(progress)
                }
            }
        } onCancel: {
            cancel()
        }
    }

    public func cancel() {
        let cont: CheckedContinuation<String, Error>? = lock.withLock {
            cancelled = true
            defer { continuation = nil }
            return continuation
        }
        cont?.resume(throwing: CancellationError())
    }

    /// Blocks until the hashing thread has finished and cleaned up (tests; the app doesn't need to wait).
    public func waitUntilFinished() { worker.wait() }

    private func work(_ progress: @escaping @Sendable (Int, Int) -> Void) {
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("riptide-create-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        var result: Result<String, Error>
        var torrent = Data()
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            var o = options
            o.output = staging.appendingPathComponent(options.output.lastPathComponent)
            var reported = -1
            let id = try TorrentSession.createTorrent(o) { [self] done, total in
                let step = total > 0 ? done * 1000 / total : 0
                guard step != reported, !isCancelled else { return }
                reported = step
                progress(done, total)
            }
            torrent = try Data(contentsOf: o.output)
            result = .success(id)
        } catch {
            result = .failure(error)
        }
        // Install under the lock: a cancel either came first (continuation gone, nothing written)
        // or waits until the file is in place and the caller gets the id.
        lock.lock()
        let cont = continuation
        continuation = nil
        if cont != nil, case .success = result {
            do { try torrent.write(to: options.output, options: .atomic) } catch { result = .failure(error) }
        }
        lock.unlock()
        cont?.resume(with: result)
    }
}
