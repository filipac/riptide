import Foundation

/// A JSON value with a small deterministic serializer (keys sorted like qBittorrent's QJsonObject).
/// Built by hand so integers stay integers and booleans stay booleans, which typed clients
/// (Sonarr's Newtonsoft models, Swift Codable apps) depend on.
public indirect enum WebAPIJSON: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([WebAPIJSON])
    case object([String: WebAPIJSON])

    public static func int64(_ v: Int64) -> WebAPIJSON { .int(Int(v)) }

    public var data: Data { Data(serialized.utf8) }

    public var serialized: String {
        var out = ""
        write(into: &out)
        return out
    }

    public func write(into out: inout String) {
        switch self {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .int(let i): out += String(i)
        case .double(let d):
            if d.isFinite { out += d == d.rounded() && abs(d) < 1e15 ? String(format: "%.1f", d) : "\(d)" } else { out += "null" }
        case .string(let s): Self.writeString(s, into: &out)
        case .array(let items):
            out += "["
            for (i, item) in items.enumerated() {
                if i > 0 { out += "," }
                item.write(into: &out)
            }
            out += "]"
        case .object(let dict):
            out += "{"
            for (i, key) in dict.keys.sorted().enumerated() {
                if i > 0 { out += "," }
                Self.writeString(key, into: &out)
                out += ":"
                dict[key]!.write(into: &out)
            }
            out += "}"
        }
    }

    static func writeString(_ s: String, into out: inout String) {
        out += "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case let c where c.value < 0x20 || c.value == 0x2028 || c.value == 0x2029:
                out += String(format: "\\u%04x", c.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
    }

    public subscript(_ key: String) -> WebAPIJSON? {
        if case .object(let d) = self { return d[key] }
        return nil
    }

    /// Ordering for `torrents/info?sort=`: numbers numerically, strings naturally, false < true.
    static func ascending(_ a: WebAPIJSON?, _ b: WebAPIJSON?) -> Bool {
        switch (a, b) {
        case (.int(let x)?, .int(let y)?): return x < y
        case (.int(let x)?, .double(let y)?): return Double(x) < y
        case (.double(let x)?, .int(let y)?): return x < Double(y)
        case (.double(let x)?, .double(let y)?): return x < y
        case (.string(let x)?, .string(let y)?): return x.localizedStandardCompare(y) == .orderedAscending
        case (.bool(let x)?, .bool(let y)?): return !x && y
        default: return false
        }
    }
}

extension WebAPIJSON: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByFloatLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(arrayLiteral elements: WebAPIJSON...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, WebAPIJSON)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { $1 }))
    }
}
