import Foundation

/// Minimal bencode reader/writer (used for Transmission .resume files).
public indirect enum BValue: Equatable, Sendable {
    case int(Int64)
    case bytes(Data)
    case list([BValue])
    case dict([String: BValue])

    public var int: Int64? { if case .int(let v) = self { v } else { nil } }
    public var data: Data? { if case .bytes(let v) = self { v } else { nil } }
    public var string: String? { data.flatMap { String(data: $0, encoding: .utf8) } }
    public var list: [BValue]? { if case .list(let v) = self { v } else { nil } }
    public var dict: [String: BValue]? { if case .dict(let v) = self { v } else { nil } }
    public subscript(key: String) -> BValue? { dict?[key] }
}

public enum Bencode {
    public struct DecodeError: Error, CustomStringConvertible {
        public let description: String
    }

    public static func decode(_ data: Data) throws -> BValue {
        let bytes = [UInt8](data)
        var i = 0
        let value = try parse(bytes, &i, depth: 0)
        return value
    }

    public static func encode(_ value: BValue) -> Data {
        var out = Data()
        write(value, into: &out)
        return out
    }

    private static func parse(_ b: [UInt8], _ i: inout Int, depth: Int) throws -> BValue {
        guard depth < 64 else { throw DecodeError(description: "nesting too deep") }
        guard i < b.count else { throw DecodeError(description: "unexpected end") }
        switch b[i] {
        case UInt8(ascii: "i"):
            i += 1
            let start = i
            while i < b.count, b[i] != UInt8(ascii: "e") { i += 1 }
            guard i < b.count, let v = Int64(String(decoding: b[start..<i], as: UTF8.self)) else {
                throw DecodeError(description: "bad integer")
            }
            i += 1
            return .int(v)
        case UInt8(ascii: "l"):
            i += 1
            var items: [BValue] = []
            while i < b.count, b[i] != UInt8(ascii: "e") { items.append(try parse(b, &i, depth: depth + 1)) }
            guard i < b.count else { throw DecodeError(description: "unterminated list") }
            i += 1
            return .list(items)
        case UInt8(ascii: "d"):
            i += 1
            var dict: [String: BValue] = [:]
            while i < b.count, b[i] != UInt8(ascii: "e") {
                guard case .bytes(let k) = try parse(b, &i, depth: depth + 1) else {
                    throw DecodeError(description: "dictionary key is not a string")
                }
                dict[String(decoding: k, as: UTF8.self)] = try parse(b, &i, depth: depth + 1)
            }
            guard i < b.count else { throw DecodeError(description: "unterminated dictionary") }
            i += 1
            return .dict(dict)
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            let start = i
            while i < b.count, b[i] != UInt8(ascii: ":") { i += 1 }
            guard i < b.count, let len = Int(String(decoding: b[start..<i], as: UTF8.self)), len >= 0,
                  len <= b.count - i - 1 else { throw DecodeError(description: "bad string length") }
            let s = Data(b[(i + 1)..<(i + 1 + len)])
            i += 1 + len
            return .bytes(s)
        default:
            throw DecodeError(description: "unexpected byte \(b[i]) at \(i)")
        }
    }

    private static func write(_ v: BValue, into out: inout Data) {
        switch v {
        case .int(let n): out.append(contentsOf: Array("i\(n)e".utf8))
        case .bytes(let d):
            out.append(contentsOf: Array("\(d.count):".utf8))
            out.append(d)
        case .list(let items):
            out.append(UInt8(ascii: "l"))
            items.forEach { write($0, into: &out) }
            out.append(UInt8(ascii: "e"))
        case .dict(let dict):
            out.append(UInt8(ascii: "d"))
            for key in dict.keys.sorted() {
                write(.bytes(Data(key.utf8)), into: &out)
                write(dict[key]!, into: &out)
            }
            out.append(UInt8(ascii: "e"))
        }
    }
}

extension BValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral {
    public init(stringLiteral value: String) { self = .bytes(Data(value.utf8)) }
    public init(integerLiteral value: Int64) { self = .int(value) }
}
