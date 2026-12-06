#if canImport(AppKit)
import AppKit
#endif
import Foundation

/// A socket bound to the peer port, as reported by lsof.
public struct SocketListener: Codable, Hashable, Sendable {
    public enum Proto: String, Codable, Sendable { case tcp = "TCP", udp = "UDP" }
    public let pid: Int32
    public let command: String
    public let proto: Proto
    public let family: IPFamily
    /// "*" for a wildcard bind, otherwise the literal address (no brackets, no scope).
    public let address: String
    public let port: Int

    public init(pid: Int32, command: String, proto: Proto, family: IPFamily, address: String, port: Int) {
        self.pid = pid
        self.command = command
        self.proto = proto
        self.family = family
        self.address = address
        self.port = port
    }

    public var isWildcard: Bool { address == "*" || address == "0.0.0.0" || address == "::" }
}

public struct PortHolder: Codable, Hashable, Sendable {
    public let pid: Int32
    public let name: String
}

public enum PortOwnership {
    /// Every TCP listener and UDP socket bound to `port`, across processes this user can see.
    public static func listeners(port: Int) -> [SocketListener] {
        #if os(macOS)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        // +c0: full command names; -F: machine-readable fields.
        p.arguments = ["+c", "0", "-nP", "-i", "TCP:\(port)", "-i", "UDP:\(port)", "-F", "pcPnTt"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return parse(lsof: String(decoding: data, as: UTF8.self), port: port)
        #else
        return []  // iPadOS: no lsof, and apps can't see each other's sockets
        #endif
    }

    /// Parses `lsof -F pcPnTt` output. TCP sockets count only while LISTENing; connected
    /// sockets (names containing "->") are ignored.
    public static func parse(lsof output: String, port: Int) -> [SocketListener] {
        var result: [SocketListener] = []
        var pid: Int32 = 0
        var command = ""
        var family: IPFamily = .v4
        var proto: SocketListener.Proto?
        var name: String?
        var listening = false

        func flush() {
            defer { proto = nil; name = nil; listening = false }
            guard let proto, let name, !name.contains("->") else { return }
            if proto == .tcp && !listening { return }
            guard let colon = name.lastIndex(of: ":"), Int(name[name.index(after: colon)...]) == port else { return }
            var host = String(name[..<colon])
            if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
            if let pct = host.firstIndex(of: "%") { host = String(host[..<pct]) }
            result.append(SocketListener(pid: pid, command: command, proto: proto, family: family,
                                         address: host, port: port))
        }

        for line in output.split(separator: "\n") {
            guard let tag = line.first else { continue }
            let value = String(line.dropFirst())
            switch tag {
            case "p": flush(); pid = Int32(value) ?? 0
            case "c": command = value
            case "f": flush()
            case "t": family = value == "IPv6" ? .v6 : .v4
            case "P": proto = value == "TCP" ? .tcp : (value == "UDP" ? .udp : nil)
            case "n": name = value
            case "T": if value == "ST=LISTEN" { listening = true }
            default: break
            }
        }
        flush()
        return result
    }

    /// Which processes would receive traffic for `address:port`: an exact bind beats a wildcard bind.
    public static func receivers(of address: String, family: IPFamily, proto: SocketListener.Proto,
                                 in listeners: [SocketListener]) -> [SocketListener] {
        let candidates = listeners.filter { $0.proto == proto }
        let exact = candidates.filter { $0.address == address }
        if !exact.isEmpty { return exact }
        // An IPv6 wildcard also accepts IPv4 unless the socket is v6-only; treat it as a fallback.
        let sameFamilyWildcard = candidates.filter { $0.isWildcard && $0.family == family }
        if !sameFamilyWildcard.isEmpty { return sameFamilyWildcard }
        return family == .v4 ? candidates.filter { $0.isWildcard && $0.family == .v6 } : []
    }

    /// A friendly app name for a pid ("qBittorrent" rather than "qbittorrent").
    public static func appName(pid: Int32, fallback: String) -> String {
        #if os(macOS)
        if let app = NSRunningApplication(processIdentifier: pid_t(pid)), let name = app.localizedName { return name }
        #endif
        return fallback
    }

    /// Other processes holding the port, de-duplicated by pid.
    public static func otherHolders(_ listeners: [SocketListener], excluding pid: Int32) -> [PortHolder] {
        var seen = Set<Int32>()
        return listeners.filter { $0.pid != pid && seen.insert($0.pid).inserted }
            .map { PortHolder(pid: $0.pid, name: appName(pid: $0.pid, fallback: $0.command)) }
    }
}
