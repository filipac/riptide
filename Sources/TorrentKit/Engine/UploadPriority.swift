import Foundation

/// "Priority upload": while a torrent marked priority is uploading, every other torrent shares a small upload
/// budget, so the priority torrent gets the bandwidth (and the disk), e.g. for copying a torrent to another
/// computer on the LAN. libtorrent has no per-torrent peer classes, so the shared budget becomes per-torrent limits.
public enum UploadPriority {
    /// Each other torrent's share: the budget split across the others that are transferring (at least one share),
    /// never below 1 KB/s so they keep their peers.
    public static func perTorrentCap(budgetBps: Int, activeOthers: Int) -> Int {
        max(1024, budgetBps / max(1, activeOthers))
    }

    /// A torrent's upload limit from its own limit (0 = unlimited) and a priority cap (nil = none).
    public static func combined(own: Int, cap: Int?) -> Int {
        guard let cap else { return own }
        return own > 0 ? min(own, cap) : cap
    }
}
