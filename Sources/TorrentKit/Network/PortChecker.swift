import Foundation
import Network

public struct PortCheckResult: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        case reachable, unreachable, couldNotVerify
    }
    public var outcome: Outcome
    /// For couldNotVerify: why. Otherwise a short description of what was probed.
    public var detail: String
    public var date: Date

    public init(outcome: Outcome, detail: String, date: Date = Date()) {
        self.outcome = outcome
        self.detail = detail
        self.date = date
    }
}

public protocol PortChecking: Sendable {
    var serviceName: String { get }
    /// Probes TCP reachability of `port` on the public address the request comes from.
    /// The request is bound to `sourceAddress` (and `interface`) so the probed address is
    /// exactly the one being tested.
    func checkTCP(port: Int, sourceAddress: String, family: IPFamily, interface: String?) async -> PortCheckResult
}

/// Transmission's public port checker: GET https://portcheck.transmissionbt.com/<port>
/// connects back to the request's source address and answers "1" or "0".
public struct TransmissionPortChecker: PortChecking {
    public let host: String
    public let timeout: TimeInterval
    public var serviceName: String { host }

    /// RIPTIDE_PORTCHECK_HOST overrides the service (used to test the "checker unavailable" path).
    public init(host: String? = nil, timeout: TimeInterval = 20) {
        self.host = host ?? ProcessInfo.processInfo.environment["RIPTIDE_PORTCHECK_HOST"] ?? "portcheck.transmissionbt.com"
        self.timeout = timeout
    }

    public func checkTCP(port: Int, sourceAddress: String, family: IPFamily, interface: String?) async -> PortCheckResult {
        let request = "GET /\(port) HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: Riptide-portcheck/1\r\nAccept: */*\r\nConnection: close\r\n\r\n"
        let response: Result<Data, Error> = await HTTPOverBoundSocket.fetch(
            host: host, port: 443, tls: true, request: Data(request.utf8), sourceAddress: sourceAddress,
            family: family, interfaceName: interface, timeout: timeout)
        switch response {
        case .failure(let error):
            return PortCheckResult(outcome: .couldNotVerify,
                                   detail: "\(host) unreachable from \(sourceAddress): \(Self.describe(error))")
        case .success(let data):
            return Self.interpret(data, host: host)
        }
    }

    static func describe(_ error: Error) -> String {
        guard let nw = error as? NWError else { return error.localizedDescription }
        switch nw {
        case .dns(let code): return "DNS lookup failed (\(code == -65554 ? "no such host" : "error \(code)"))"
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: return "connection refused"
            case .ETIMEDOUT: return "timed out"
            case .ENETUNREACH, .EHOSTUNREACH: return "no route to the service from this address"
            case .EADDRNOTAVAIL: return "this address is no longer assigned to the Mac"
            default: return "network error \(code.rawValue) (\(code))"
            }
        case .tls(let status): return "TLS error \(status)"
        default: return nw.debugDescription
        }
    }

    static func interpret(_ raw: Data, host: String) -> PortCheckResult {
        guard let parsed = HTTPResponse(raw) else {
            return PortCheckResult(outcome: .couldNotVerify, detail: "\(host) sent an unreadable response")
        }
        guard parsed.status == 200 else {
            return PortCheckResult(outcome: .couldNotVerify, detail: "\(host) answered HTTP \(parsed.status)")
        }
        switch String(decoding: parsed.body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) {
        case "1": return PortCheckResult(outcome: .reachable, detail: "TCP connection from \(host) succeeded")
        case "0": return PortCheckResult(outcome: .unreachable, detail: "\(host) could not open a TCP connection")
        case let other:
            return PortCheckResult(outcome: .couldNotVerify, detail: "\(host) gave an unexpected answer: \(other.prefix(40))")
        }
    }
}

struct HTTPResponse {
    let status: Int
    let headers: [String: String]
    let body: Data

    init?(_ data: Data) {
        guard let sep = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<sep.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let statusLine = lines.removeFirst().split(separator: " ")
        guard statusLine.count >= 2, let code = Int(statusLine[1]) else { return nil }
        status = code
        var h: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            h[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        headers = h
        let rawBody = Data(data[sep.upperBound...])
        if h["transfer-encoding"]?.lowercased().contains("chunked") == true {
            body = Self.dechunk(rawBody)
        } else {
            body = rawBody
        }
    }

    static func dechunk(_ data: Data) -> Data {
        var out = Data()
        var rest = data[...]
        while let lineEnd = rest.range(of: Data("\r\n".utf8)) {
            let sizeLine = String(decoding: rest[..<lineEnd.lowerBound], as: UTF8.self)
            guard let size = Int(sizeLine.split(separator: ";").first ?? "", radix: 16), size > 0 else { break }
            let start = lineEnd.upperBound
            guard let end = rest.index(start, offsetBy: size, limitedBy: rest.endIndex) else { break }
            out.append(contentsOf: rest[start..<end])
            rest = rest[end...].dropFirst(2)
        }
        return out
    }
}

/// One-shot HTTP(S) request over an NWConnection bound to a specific local address.
enum HTTPOverBoundSocket {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func fetch(host: String, port: UInt16, tls: Bool, request: Data, sourceAddress: String?,
                      family: IPFamily, interfaceName: String?, timeout: TimeInterval) async -> Result<Data, Error> {
        let iface = await interfaceName.asyncFlatMap(findInterface)
        return await withCheckedContinuation { (cont: CheckedContinuation<Result<Data, Error>, Never>) in
            let tcp = NWProtocolTCP.Options()
            tcp.connectionTimeout = Int(timeout)
            let params = NWParameters(tls: tls ? NWProtocolTLS.Options() : nil, tcp: tcp)
            if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
                ip.version = family == .v6 ? .v6 : .v4
            }
            if let sourceAddress {
                params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(sourceAddress), port: 0)
            }
            if let iface { params.requiredInterface = iface }
            params.preferNoProxies = true

            let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params)
            let queue = DispatchQueue(label: "riptide.portcheck")
            let state = FetchState(cont: cont, conn: conn)

            queue.asyncAfter(deadline: .now() + timeout) {
                state.finish(.failure(Failure(message: "timed out after \(Int(timeout))s")))
            }
            conn.stateUpdateHandler = { s in
                switch s {
                case .ready:
                    conn.send(content: request, completion: .contentProcessed { error in
                        if let error { state.finish(.failure(error)); return }
                        state.receive()
                    })
                case .failed(let error): state.finish(.failure(error))
                case .waiting(let error): state.finish(.failure(error))
                default: break
                }
            }
            conn.start(queue: queue)
        }
    }

    private final class FetchState: @unchecked Sendable {
        private var cont: CheckedContinuation<Result<Data, Error>, Never>?
        private let conn: NWConnection
        private var buffer = Data()
        private let lock = NSLock()

        init(cont: CheckedContinuation<Result<Data, Error>, Never>, conn: NWConnection) {
            self.cont = cont
            self.conn = conn
        }

        func receive() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, isComplete, error in
                if let data { lock.withLock { buffer.append(data) } }
                if let error, lock.withLock({ buffer.isEmpty }) { finish(.failure(error)); return }
                if isComplete || error != nil { finish(.success(lock.withLock { buffer })); return }
                receive()
            }
        }

        func finish(_ result: Result<Data, Error>) {
            let c: CheckedContinuation<Result<Data, Error>, Never>? = lock.withLock {
                defer { cont = nil }
                return cont
            }
            guard let c else { return }
            conn.cancel()
            c.resume(returning: result)
        }
    }

    /// NWInterface objects can only be obtained from a path; take one snapshot.
    static func findInterface(named name: String) async -> NWInterface? {
        await withCheckedContinuation { (cont: CheckedContinuation<NWInterface?, Never>) in
            let monitor = NWPathMonitor()
            let once = OnceFlag()
            monitor.pathUpdateHandler = { path in
                guard once.claim() else { return }
                monitor.cancel()
                cont.resume(returning: path.availableInterfaces.first { $0.name == name })
            }
            monitor.start(queue: DispatchQueue(label: "riptide.iface"))
        }
    }
}

final class OnceFlag: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()
    func claim() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
}

extension Optional {
    func asyncFlatMap<U>(_ transform: (Wrapped) async -> U?) async -> U? {
        guard let self else { return nil }
        return await transform(self)
    }
}
