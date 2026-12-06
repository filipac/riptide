import Foundation

/// Which file Play opens, and when a still-downloading one is ready.
public enum MediaFiles {
    public enum Kind: Sendable { case video, audio }

    static let video: Set<String> = ["mkv", "mp4", "m4v", "avi", "mov", "wmv", "mpg", "mpeg", "m2ts", "mts", "ts",
                                     "webm", "flv", "ogv", "3gp", "vob", "divx", "rmvb", "asf", "hevc"]
    static let audio: Set<String> = ["mp3", "flac", "m4a", "m4b", "aac", "ogg", "oga", "opus", "wav", "aif", "aiff",
                                     "alac", "wma", "ape", "wv", "dsf", "dff", "mka", "ac3", "dts"]

    public static func kind(of path: String) -> Kind? {
        let ext = (path as NSString).pathExtension.lowercased()
        if video.contains(ext) { return .video }
        if audio.contains(ext) { return .audio }
        return nil
    }

    /// The torrent's main media file: the largest video, else the largest audio file. Files the user skipped
    /// (priority 0) only count when no wanted file is media.
    public static func mainFile(_ files: [TorrentFile]) -> TorrentFile? {
        let media = files.filter { kind(of: $0.path) != nil }
        let wanted = media.filter { $0.priority > 0 }
        let pool = wanted.isEmpty ? media : wanted
        func largest(_ k: Kind) -> TorrentFile? {
            pool.filter { kind(of: $0.path) == k }.max { ($0.size, $1.index) < ($1.size, $0.index) }
        }
        return largest(.video) ?? largest(.audio)
    }

    /// Bytes to have before a still-downloading file is opened: 5 % of it, at least 50 MB, at most the whole file.
    public static func playThreshold(fileSize: Int64) -> Int64 {
        min(fileSize, max(50 * 1_048_576, fileSize / 20))
    }
}

/// The app Play opens media files with.
public enum MediaPlayer: String, Codable, CaseIterable, Sendable {
    /// IINA when installed, else VLC, else the default app for the file type.
    case automatic
    case iina
    case vlc
    case systemDefault

    public var bundleID: String? {
        switch self {
        case .iina: "com.colliderli.iina"
        case .vlc: "org.videolan.vlc"
        case .automatic, .systemDefault: nil
        }
    }

    /// The player to use given the installed ones: a chosen player that isn't installed (any more)
    /// falls back like `automatic`.
    public func resolved(installed: Set<MediaPlayer>) -> MediaPlayer {
        if self == .systemDefault { return .systemDefault }
        if self != .automatic, installed.contains(self) { return self }
        if installed.contains(.iina) { return .iina }
        if installed.contains(.vlc) { return .vlc }
        return .systemDefault
    }
}

/// media.json: the Play preference.
public struct MediaSettings: Codable, Equatable, Sendable {
    public var player: MediaPlayer = .automatic
    /// The user picked a player (Play asks once when IINA or VLC is installed).
    public var playerChosen = false

    public init() {}

    private enum CodingKeys: String, CodingKey { case player, playerChosen }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        player = (try? c.decodeIfPresent(MediaPlayer.self, forKey: .player)) ?? .automatic
        playerChosen = (try? c.decodeIfPresent(Bool.self, forKey: .playerChosen)) ?? false
    }
}
