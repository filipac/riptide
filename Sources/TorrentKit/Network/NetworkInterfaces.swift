import CRiptideBridge
import Foundation
import SystemConfiguration

public enum IPFamily: String, Codable, Sendable, Hashable {
    case v4 = "IPv4", v6 = "IPv6"
}

public struct InterfaceAddress: Codable, Hashable, Sendable {
    public struct Flags: OptionSet, Codable, Hashable, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        public static let temporary = Flags(rawValue: UInt32(RT_ADDR_TEMPORARY))
        public static let deprecated = Flags(rawValue: UInt32(RT_ADDR_DEPRECATED))
        public static let secured = Flags(rawValue: UInt32(RT_ADDR_SECURED))
        public static let autoconf = Flags(rawValue: UInt32(RT_ADDR_AUTOCONF))
        public static let dynamic = Flags(rawValue: UInt32(RT_ADDR_DYNAMIC))
        public static let tentative = Flags(rawValue: UInt32(RT_ADDR_TENTATIVE))
        public static let duplicated = Flags(rawValue: UInt32(RT_ADDR_DUPLICATED))
        public static let detached = Flags(rawValue: UInt32(RT_ADDR_DETACHED))
        public static let optimistic = Flags(rawValue: UInt32(RT_ADDR_OPTIMISTIC))
    }

    public let interface: String
    public let family: IPFamily
    public let address: String
    public let prefixLength: Int
    public let flags: Flags
    public let isUp: Bool
    public let isRunning: Bool
    public let isLoopback: Bool
    public let isPointToPoint: Bool

    public init(interface: String, family: IPFamily, address: String, prefixLength: Int, flags: Flags = [],
                isUp: Bool = true, isRunning: Bool = true, isLoopback: Bool = false, isPointToPoint: Bool = false) {
        self.interface = interface
        self.family = family
        self.address = address
        self.prefixLength = prefixLength
        self.flags = flags
        self.isUp = isUp
        self.isRunning = isRunning
        self.isLoopback = isLoopback
        self.isPointToPoint = isPointToPoint
    }

    private var firstHextet: UInt16? {
        guard family == .v6 else { return nil }
        return UInt16(address.split(separator: ":", omittingEmptySubsequences: false).first ?? "", radix: 16)
    }

    /// 2000::/3 global unicast.
    public var isGlobalIPv6: Bool { (firstHextet ?? 0) & 0xE000 == 0x2000 }
    public var isUsable: Bool { isUp && isRunning && flags.isDisjoint(with: [.tentative, .duplicated, .detached]) }
    /// The address a firewall rule should target: global, not a privacy address, not deprecated.
    public var isStableIPv6: Bool { isGlobalIPv6 && isUsable && flags.isDisjoint(with: [.temporary, .deprecated]) }
    public var isTemporaryIPv6: Bool { isGlobalIPv6 && isUsable && flags.contains(.temporary) && !flags.contains(.deprecated) }
    public var isUsableIPv4: Bool { family == .v4 && isUsable && !isLoopback && !address.hasPrefix("169.254.") }

    public var kindLabel: String {
        if family == .v4 { return "IPv4" }
        if flags.contains(.temporary) { return flags.contains(.deprecated) ? "temporary (deprecated)" : "temporary" }
        if flags.contains(.secured) { return "stable (secured)" }
        if flags.contains(.dynamic) { return "stable (DHCPv6)" }
        if flags.contains(.autoconf) { return "stable (SLAAC)" }
        return "static"
    }
}

/// Everything the diagnostics need to know about the Mac's interfaces at one moment.
public struct NetworkSnapshot: Sendable, Equatable {
    public var addresses: [InterfaceAddress]
    public var primaryInterface: String?
    public var displayNames: [String: String]

    public init(addresses: [InterfaceAddress], primaryInterface: String?, displayNames: [String: String] = [:]) {
        self.addresses = addresses
        self.primaryInterface = primaryInterface
        self.displayNames = displayNames
    }

    public func displayName(_ iface: String) -> String {
        displayNames[iface].map { "\($0) (\(iface))" } ?? iface
    }

    /// Interfaces worth offering for diagnostics: up, not loopback/tunnels, with a routable address.
    public var candidateInterfaces: [String] {
        let names = addresses.filter { !$0.isLoopback && !$0.isPointToPoint && ($0.isUsableIPv4 || $0.isStableIPv6) }
            .map(\.interface)
        var seen = Set<String>()
        let unique = names.filter { seen.insert($0).inserted }
        return unique.sorted { a, b in
            if a == primaryInterface { return true }
            if b == primaryInterface { return false }
            return a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    public func ipv4(on iface: String) -> InterfaceAddress? {
        addresses.first { $0.interface == iface && $0.isUsableIPv4 }
    }

    /// Preference: secured (RFC 7217) > SLAAC > DHCPv6 > static.
    public func stableIPv6(on iface: String) -> InterfaceAddress? {
        let list = addresses.filter { $0.interface == iface && $0.family == .v6 && $0.isStableIPv6 }
        func rank(_ a: InterfaceAddress) -> Int {
            if a.flags.contains(.secured) { return 0 }
            if a.flags.contains(.autoconf) { return 1 }
            if a.flags.contains(.dynamic) { return 2 }
            return 3
        }
        return list.min { rank($0) < rank($1) }
    }

    public func temporaryIPv6(on iface: String) -> [InterfaceAddress] {
        addresses.filter { $0.interface == iface && $0.family == .v6 && $0.isTemporaryIPv6 }
    }

    /// Stable global IPv6 addresses on every non-tunnel interface (what Riptide listens on in stable-only mode).
    public var allStableIPv6: [String] {
        addresses.filter { $0.family == .v6 && $0.isStableIPv6 && !$0.isPointToPoint && !$0.isLoopback }
            .map(\.address).sorted()
    }

    public func interface(of address: String) -> String? {
        addresses.first { $0.address == address }?.interface
    }
}

public enum NetworkInspector {
    public static func addresses() -> [InterfaceAddress] {
        let box = Box<[InterfaceAddress]>([])
        withExtendedLifetime(box) {
            rt_enumerate_addresses(Unmanaged.passUnretained(box).toOpaque()) { ctx, a in
                guard let ctx, let a else { return }
                let e = a.pointee
                Unmanaged<Box<[InterfaceAddress]>>.fromOpaque(ctx).takeUnretainedValue().value.append(
                    InterfaceAddress(interface: cstr(e.interface), family: e.family == 4 ? .v4 : .v6,
                                     address: cstr(e.address), prefixLength: Int(e.prefix_length),
                                     flags: .init(rawValue: e.flags), isUp: e.interface_up,
                                     isRunning: e.interface_running, isLoopback: e.loopback,
                                     isPointToPoint: e.point_to_point))
            }
        }
        return box.value
    }

    /// The interface carrying the default route (IPv4 first, then IPv6).
    public static func primaryInterface() -> String? {
        #if os(macOS)
        guard let store = SCDynamicStoreCreate(nil, "Riptide" as CFString, nil, nil) else { return nil }
        for key in ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] {
            if let dict = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
               let iface = dict["PrimaryInterface"] as? String { return iface }
        }
        return nil
        #else
        // iPadOS has no configd access: Wi-Fi (en0) when it has an address, else another Ethernet-style link.
        // Cellular (pdp_ip*) is never chosen.
        let usable = Set(addresses().filter { $0.isUsableIPv4 || $0.isGlobalIPv6 }.map(\.interface))
        return ["en0", "en1", "en2", "en3"].first { usable.contains($0) }
        #endif
    }

    /// The IPv4 default gateway (the router), from configd.
    public static func defaultGateway() -> String? {
        #if !os(macOS)
        return nil  // only used for the Mac's router integration
        #else
        guard let store = SCDynamicStoreCreate(nil, "Riptide" as CFString, nil, nil),
              let dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        else { return nil }
        return dict["Router"] as? String
        #endif
    }

    /// "en8" -> "USB 10/100/1G/2.5G LAN", "en0" -> "Wi-Fi".
    public static func displayNames() -> [String: String] {
        #if !os(macOS)
        return ["en0": "Wi-Fi"]
        #else
        guard let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [:] }
        var out: [String: String] = [:]
        for i in all {
            guard let bsd = SCNetworkInterfaceGetBSDName(i) as String?,
                  let name = SCNetworkInterfaceGetLocalizedDisplayName(i) as String? else { continue }
            out[bsd] = name
        }
        return out
        #endif
    }

    public static func snapshot() -> NetworkSnapshot {
        NetworkSnapshot(addresses: addresses(), primaryInterface: primaryInterface(), displayNames: displayNames())
    }
}
