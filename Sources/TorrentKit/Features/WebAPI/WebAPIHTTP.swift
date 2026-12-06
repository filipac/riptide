import Foundation

/// One HTTP/1.1 request as the Web API sees it.
public struct WebAPIRequest: Sendable {
    public var method: String
    /// Percent-decoded path without the query ("/api/v2/torrents/info").
    public var path: String
    public var query: [String: String]
    public var headers: [(name: String, value: String)]
    public var body: Data
    /// Peer address (for login throttling and logs).
    public var clientAddress: String
    /// The peer connected from a loopback address (127.0.0.0/8, ::1, ::ffff:127.x).
    public var clientIsLoopback: Bool
    public var version: String

    public init(method: String, target: String, headers: [(name: String, value: String)] = [], body: Data = Data(),
                clientAddress: String = "127.0.0.1", clientIsLoopback: Bool = true, version: String = "HTTP/1.1") {
        self.method = method.uppercased()
        let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let rawPath = parts.first.map(String.init) ?? "/"
        path = rawPath.removingPercentEncoding ?? rawPath
        query = parts.count > 1 ? WebAPIForm.decode(String(parts[1])) : [:]
        self.headers = headers
        self.body = body
        self.clientAddress = clientAddress
        self.clientIsLoopback = clientIsLoopback
        self.version = version
    }

    public func header(_ name: String) -> String? {
        let values = headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
        return values.isEmpty ? nil : values.joined(separator: name.lowercased() == "cookie" ? "; " : ", ")
    }

    public var cookies: [String: String] {
        var out: [String: String] = [:]
        for pair in (header("Cookie") ?? "").split(separator: ";") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            out[kv[0].trimmingCharacters(in: .whitespaces)] = kv[1].trimmingCharacters(in: .whitespaces)
        }
        return out
    }

    /// HTTP/1.1 keeps the connection open unless the client says otherwise; HTTP/1.0 only on request.
    public var keepAlive: Bool {
        let connection = header("Connection")?.lowercased() ?? ""
        if version == "HTTP/1.0" { return connection.contains("keep-alive") }
        return !connection.contains("close")
    }

    /// Query parameters merged with the form body (url-encoded or multipart); the body wins.
    public func parameters() throws -> WebAPIParameters {
        var p = WebAPIParameters(values: query)
        guard !body.isEmpty else { return p }
        let type = header("Content-Type") ?? ""
        if type.lowercased().hasPrefix("multipart/form-data") {
            guard let boundary = WebAPIMultipart.boundary(from: type) else {
                throw WebAPIHTTPError.malformed("multipart body without a boundary")
            }
            for part in try WebAPIMultipart.parse(body, boundary: boundary) {
                if part.filename != nil { p.files.append(part) } else { p.values[part.name] = String(decoding: part.data, as: UTF8.self) }
            }
        } else if type.isEmpty || type.lowercased().hasPrefix("application/x-www-form-urlencoded") {
            p.values.merge(WebAPIForm.decode(String(decoding: body, as: UTF8.self))) { $1 }
        }
        return p
    }
}

public struct WebAPIParameters: Sendable {
    public var values: [String: String]
    /// Multipart parts that carried a filename (uploaded .torrent files).
    public var files: [WebAPIMultipartPart] = []

    public init(values: [String: String] = [:], files: [WebAPIMultipartPart] = []) {
        self.values = values
        self.files = files
    }

    public subscript(_ key: String) -> String? { values[key] }

    /// qBittorrent booleans are "true"/"false"; nil when absent.
    public func bool(_ key: String) -> Bool? {
        guard let v = values[key]?.lowercased() else { return nil }
        return v == "true" || v == "1"
    }
    public func int(_ key: String) -> Int? { values[key].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } }
    public func double(_ key: String) -> Double? { values[key].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } }
}

public enum WebAPIHTTPError: Error, Equatable, Sendable {
    case malformed(String)
    case headersTooLarge
    case bodyTooLarge

    public var status: Int {
        switch self {
        case .malformed: 400
        case .headersTooLarge: 431
        case .bodyTooLarge: 413
        }
    }
}

/// Incremental HTTP/1.1 request parser: feed it whatever arrived, it takes one request off the front.
public enum WebAPIRequestParser {
    public static let maxHeaderBytes = 64 * 1024
    /// .torrent uploads are the largest bodies; 32 MB covers any real torrent file.
    public static let maxBodyBytes = 32 * 1024 * 1024

    public enum Result: Sendable {
        case request(WebAPIRequest)
        /// Not complete yet. `expectsContinue`: headers are in and the client waits for "100 Continue".
        case needMore(expectsContinue: Bool)
    }

    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let crlf = Data("\r\n".utf8)

    /// Parses one request from the front of `buffer` and removes its bytes.
    public static func parse(_ buffer: inout Data, maxBody: Int = maxBodyBytes,
                             clientAddress: String = "127.0.0.1", clientIsLoopback: Bool = true) throws -> Result {
        guard let sep = buffer.range(of: headerEnd) else {
            if buffer.count > maxHeaderBytes { throw WebAPIHTTPError.headersTooLarge }
            return .needMore(expectsContinue: false)
        }
        let headLength = sep.lowerBound - buffer.startIndex
        if headLength > maxHeaderBytes { throw WebAPIHTTPError.headersTooLarge }
        let head = String(decoding: buffer[buffer.startIndex..<sep.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        // Tolerate stray CRLFs between pipelined requests (RFC 9112 §2.2).
        while lines.first?.isEmpty == true { lines.removeFirst() }
        guard !lines.isEmpty else { throw WebAPIHTTPError.malformed("empty request") }
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else {
            throw WebAPIHTTPError.malformed("bad request line")
        }
        var headers: [(name: String, value: String)] = []
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { throw WebAPIHTTPError.malformed("bad header line") }
            headers.append((String(line[..<colon]).trimmingCharacters(in: .whitespaces),
                            String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)))
        }
        func header(_ name: String) -> String? { headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value }

        let bodyStart = sep.upperBound
        let body: Data
        let end: Data.Index
        if header("Transfer-Encoding")?.lowercased().contains("chunked") == true {
            guard let (decoded, consumedTo) = try dechunk(buffer[bodyStart...], maxBody: maxBody) else {
                return .needMore(expectsContinue: expectsContinue(header("Expect")))
            }
            body = decoded
            end = consumedTo
        } else {
            let length: Int
            if let raw = header("Content-Length") {
                guard let n = Int(raw), n >= 0 else { throw WebAPIHTTPError.malformed("bad Content-Length") }
                length = n
            } else {
                length = 0
            }
            if length > maxBody { throw WebAPIHTTPError.bodyTooLarge }
            guard buffer.endIndex - bodyStart >= length else {
                return .needMore(expectsContinue: expectsContinue(header("Expect")))
            }
            end = bodyStart + length
            body = Data(buffer[bodyStart..<end])
        }
        let request = WebAPIRequest(method: String(requestLine[0]), target: String(requestLine[1]), headers: headers,
                                    body: body, clientAddress: clientAddress, clientIsLoopback: clientIsLoopback,
                                    version: String(requestLine[2]))
        buffer = Data(buffer[end...])
        return .request(request)
    }

    private static func expectsContinue(_ value: String?) -> Bool { value?.lowercased() == "100-continue" }

    /// Decodes a chunked body. nil = the terminating chunk hasn't arrived yet.
    static func dechunk(_ data: Data, maxBody: Int) throws -> (Data, Data.Index)? {
        var out = Data()
        var i = data.startIndex
        while true {
            guard let lineEnd = data[i...].range(of: crlf) else { return nil }
            let sizeText = String(decoding: data[i..<lineEnd.lowerBound], as: UTF8.self)
            guard let size = Int(sizeText.split(separator: ";").first?.trimmingCharacters(in: .whitespaces) ?? "", radix: 16),
                  size >= 0 else { throw WebAPIHTTPError.malformed("bad chunk size") }
            if size == 0 {
                // Optional trailers, then an empty line.
                var t = lineEnd.upperBound
                while true {
                    guard let next = data[t...].range(of: crlf) else { return nil }
                    if next.lowerBound == t { return (out, next.upperBound) }
                    t = next.upperBound
                }
            }
            if out.count + size > maxBody { throw WebAPIHTTPError.bodyTooLarge }
            let start = lineEnd.upperBound
            guard data.endIndex - start >= size + 2 else { return nil }
            out.append(data[start..<(start + size)])
            i = start + size + 2
        }
    }
}

/// application/x-www-form-urlencoded (also query strings).
public enum WebAPIForm {
    public static func decode(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        for pair in s.split(separator: "&", omittingEmptySubsequences: true) {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = unescape(String(kv[0]))
            guard !key.isEmpty else { continue }
            out[key] = kv.count > 1 ? unescape(String(kv[1])) : ""
        }
        return out
    }

    static func unescape(_ s: String) -> String {
        let spaced = s.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }

    public static func encode(_ values: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return values.map { k, v in
            "\(k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v)"
        }.joined(separator: "&")
    }
}

public struct WebAPIMultipartPart: Sendable, Equatable {
    public var name: String
    public var filename: String?
    public var contentType: String?
    public var data: Data

    public init(name: String, filename: String? = nil, contentType: String? = nil, data: Data) {
        self.name = name
        self.filename = filename
        self.contentType = contentType
        self.data = data
    }
}

/// multipart/form-data, as sent by browsers, curl, .NET (unquoted parameters) and Sonarr (quoted).
public enum WebAPIMultipart {
    public static func boundary(from contentType: String) -> String? {
        headerParameters(contentType)["boundary"].flatMap { $0.isEmpty ? nil : $0 }
    }

    public static func parse(_ body: Data, boundary: String) throws -> [WebAPIMultipartPart] {
        let delimiter = Data("--\(boundary)".utf8)
        let next = Data("\r\n--\(boundary)".utf8)
        let headerEnd = Data("\r\n\r\n".utf8)
        guard var cursor = body.range(of: delimiter)?.upperBound else {
            throw WebAPIHTTPError.malformed("multipart boundary not found")
        }
        var parts: [WebAPIMultipartPart] = []
        while true {
            // After a delimiter: "--" closes the body, otherwise CRLF then the part's headers.
            if body[cursor...].starts(with: Data("--".utf8)) { break }
            guard body[cursor...].starts(with: Data("\r\n".utf8)) else { throw WebAPIHTTPError.malformed("bad multipart delimiter") }
            let headersStart = cursor + 2
            let contentStart: Data.Index
            var headerText = ""
            if body[headersStart...].starts(with: Data("\r\n".utf8)) {
                contentStart = headersStart + 2      // no headers at all
            } else {
                guard let he = body[headersStart...].range(of: headerEnd) else {
                    throw WebAPIHTTPError.malformed("unterminated multipart headers")
                }
                headerText = String(decoding: body[headersStart..<he.lowerBound], as: UTF8.self)
                contentStart = he.upperBound
            }
            guard let close = body[contentStart...].range(of: next) else {
                throw WebAPIHTTPError.malformed("unterminated multipart part")
            }
            var name = ""
            var filename: String?
            var contentType: String?
            for line in headerText.components(separatedBy: "\r\n") {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                if key == "content-disposition" {
                    let params = headerParameters(value)
                    name = params["name"] ?? ""
                    if let extended = params["filename*"], let decoded = decodeExtended(extended) {
                        filename = decoded
                    } else {
                        filename = params["filename"]
                    }
                } else if key == "content-type" {
                    contentType = value
                }
            }
            parts.append(WebAPIMultipartPart(name: name, filename: filename, contentType: contentType,
                                             data: Data(body[contentStart..<close.lowerBound])))
            cursor = close.upperBound
        }
        return parts
    }

    /// `type; a=b; c="d; e"` → ["a": "b", "c": "d; e"] (keys lowercased, quotes and escapes removed).
    static func headerParameters(_ value: String) -> [String: String] {
        var out: [String: String] = [:]
        var segments: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        for ch in value {
            if escaped { current.append(ch); escaped = false; continue }
            if ch == "\\" && inQuotes { current.append(ch); escaped = true; continue }
            if ch == "\"" { inQuotes.toggle() }
            if ch == ";" && !inQuotes { segments.append(current); current = ""; continue }
            current.append(ch)
        }
        segments.append(current)
        for seg in segments.dropFirst() {
            guard let eq = seg.firstIndex(of: "=") else { continue }
            let key = seg[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var v = seg[seg.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if v.count >= 2, v.hasPrefix("\""), v.hasSuffix("\"") {
                v = String(v.dropFirst().dropLast())
                var unescaped = ""
                var esc = false
                for ch in v {
                    if esc { unescaped.append(ch); esc = false } else if ch == "\\" { esc = true } else { unescaped.append(ch) }
                }
                v = unescaped
            }
            out[key] = v
        }
        return out
    }

    /// RFC 5987 `utf-8''na%20me`.
    static func decodeExtended(_ value: String) -> String? {
        let parts = value.components(separatedBy: "'")
        guard parts.count == 3 else { return nil }
        return parts[2].removingPercentEncoding
    }
}

/// An HTTP response; `serialized` adds framing headers.
public struct WebAPIResponse: Sendable {
    public var status: Int
    public var headers: [(name: String, value: String)]
    public var body: Data

    public init(status: Int = 200, headers: [(name: String, value: String)] = [], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public static func text(_ s: String, status: Int = 200) -> WebAPIResponse {
        WebAPIResponse(status: status, headers: [("Content-Type", "text/plain; charset=UTF-8")], body: Data(s.utf8))
    }

    public static func json(_ value: WebAPIJSON, status: Int = 200) -> WebAPIResponse {
        WebAPIResponse(status: status, headers: [("Content-Type", "application/json")], body: value.data)
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    public var text: String { String(decoding: body, as: UTF8.self) }

    public func serialized(keepAlive: Bool) -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        // Same hardening headers qBittorrent's WebUI sends.
        head += "X-Content-Type-Options: nosniff\r\nX-Frame-Options: SAMEORIGIN\r\nReferrer-Policy: same-origin\r\n"
        head += "Content-Security-Policy: default-src 'self'; frame-ancestors 'self'; form-action 'self';\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 100: "Continue"
        case 200: "OK"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 409: "Conflict"
        case 413: "Payload Too Large"
        case 415: "Unsupported Media Type"
        case 431: "Request Header Fields Too Large"
        case 500: "Internal Server Error"
        case 503: "Service Unavailable"
        default: "Status \(status)"
        }
    }
}
