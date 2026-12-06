import Foundation
import zlib

/// gzip and zip payloads: blocklist and GeoIP downloads usually come compressed.
public enum Archive {
    public enum Failure: Error, LocalizedError, Equatable {
        case corrupt(String)
        case unsupported(String)
        case tooLarge

        public var errorDescription: String? {
            switch self {
            case .corrupt(let what): "The compressed file is damaged (\(what))."
            case .unsupported(let what): "Unsupported archive: \(what)."
            case .tooLarge: "The file unpacks to more than 1 GB."
            }
        }
    }

    /// Guards against decompression bombs; the largest real lists unpack to a few dozen MB.
    static let maxUnpackedSize = 1 << 30

    public static func isGzip(_ data: Data) -> Bool { data.starts(with: [0x1F, 0x8B]) }
    public static func isZip(_ data: Data) -> Bool {
        data.starts(with: [0x50, 0x4B, 0x03, 0x04]) || data.starts(with: [0x50, 0x4B, 0x05, 0x06])
    }

    /// `data` unpacked when it is gzip or zip (the files of a zip joined by newlines); otherwise unchanged.
    public static func unpack(_ data: Data) throws -> Data {
        if isGzip(data) { return try gunzip(data) }
        if isZip(data) {
            var out = Data()
            for file in try unzip(data) {
                out.append(file)
                out.append(0x0A)
            }
            return out
        }
        return data
    }

    /// Every member of a gzip stream (concatenated .gz files are valid gzip).
    public static func gunzip(_ data: Data) throws -> Data {
        try data.withUnsafeBytes { raw in
            var out = Data()
            var offset = 0
            while offset + 2 <= raw.count, raw[offset] == 0x1F, raw[offset + 1] == 0x8B {
                // windowBits 15 + 16: expect a gzip header and check its CRC.
                let member = try inflate(UnsafeRawBufferPointer(rebasing: raw[offset...]), windowBits: 31, into: &out)
                offset += member
            }
            if offset == 0 { throw Failure.corrupt("no gzip header") }
            return out
        }
    }

    /// The (non-directory) files of a zip archive, in directory order.
    public static func unzip(_ data: Data) throws -> [Data] {
        try data.withUnsafeBytes { raw -> [Data] in
            func u16(_ o: Int) throws -> Int {
                guard o >= 0, o + 2 <= raw.count else { throw Failure.corrupt("truncated zip") }
                return Int(raw[o]) | Int(raw[o + 1]) << 8
            }
            func u32(_ o: Int) throws -> Int { try u16(o) | u16(o + 2) << 16 }

            // The end-of-central-directory record sits in the last 22 bytes plus an optional comment.
            var eocd = -1
            var i = raw.count - 22
            while i >= max(0, raw.count - 22 - 65_535) {
                if try u32(i) == 0x0605_4B50 { eocd = i; break }
                i -= 1
            }
            guard eocd >= 0 else { throw Failure.corrupt("no zip directory") }
            let entries = try u16(eocd + 10)
            var p = try u32(eocd + 16)
            var files: [Data] = []
            for _ in 0..<entries {
                guard try u32(p) == 0x0201_4B50 else { throw Failure.corrupt("bad zip directory entry") }
                let flags = try u16(p + 8), method = try u16(p + 10), size = try u32(p + 20)
                let nameLength = try u16(p + 28), extra = try u16(p + 30), comment = try u16(p + 32)
                let local = try u32(p + 42)
                guard p + 46 + nameLength <= raw.count else { throw Failure.corrupt("truncated zip") }
                let name = String(decoding: UnsafeRawBufferPointer(rebasing: raw[(p + 46)..<(p + 46 + nameLength)]), as: UTF8.self)
                p += 46 + nameLength + extra + comment
                if name.hasSuffix("/") || name.hasPrefix("__MACOSX/") { continue }
                if flags & 1 != 0 { throw Failure.unsupported("encrypted zip") }
                guard try u32(local) == 0x0403_4B50 else { throw Failure.corrupt("bad zip file header") }
                // Sizes come from the central directory: local headers may defer them to a data descriptor.
                let start = local + 30 + (try u16(local + 26)) + (try u16(local + 28))
                guard start + size <= raw.count else { throw Failure.corrupt("truncated zip") }
                let body = UnsafeRawBufferPointer(rebasing: raw[start..<(start + size)])
                switch method {
                case 0: files.append(Data(body))
                case 8:
                    var out = Data()
                    _ = try inflate(body, windowBits: -15, into: &out)  // raw deflate
                    files.append(out)
                default: throw Failure.unsupported("zip compression method \(method)")
                }
            }
            return files
        }
    }

    /// Inflates one stream from the start of `input`, appending to `out`; returns the bytes consumed.
    private static func inflate(_ input: UnsafeRawBufferPointer, windowBits: Int32, into out: inout Data) throws -> Int {
        var stream = z_stream()
        guard inflateInit2_(&stream, windowBits, zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw Failure.corrupt("zlib init failed")
        }
        defer { inflateEnd(&stream) }
        stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress?.assumingMemoryBound(to: Bytef.self))
        stream.avail_in = uInt(input.count)
        let chunk = 1 << 16
        var buffer = [UInt8](repeating: 0, count: chunk)
        var status = Z_OK
        while status == Z_OK {
            status = buffer.withUnsafeMutableBufferPointer { buf in
                stream.next_out = buf.baseAddress
                stream.avail_out = uInt(chunk)
                let r = zlib.inflate(&stream, Z_NO_FLUSH)
                out.append(buf.baseAddress!, count: chunk - Int(stream.avail_out))
                return r
            }
            if out.count > maxUnpackedSize { throw Failure.tooLarge }
        }
        switch status {
        case Z_STREAM_END: return input.count - Int(stream.avail_in)
        case Z_BUF_ERROR: throw Failure.corrupt("truncated")
        default: throw Failure.corrupt(stream.msg.map { String(cString: $0) } ?? "zlib error \(status)")
        }
    }
}
