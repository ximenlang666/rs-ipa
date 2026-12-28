import Foundation
import Network

// 供隧道扩展复用：两跳 CONNECT 嵌套 + 双向字节泵
// 与桌面版 Chain.swift 同一套逻辑，iOS 上 NWConnection 完全一致

enum ChainError: Error, CustomStringConvertible {
    case connectTimeout(String)
    case handshake(String)
    case proxyStatus(String)
    case invalidResponse
    case closed

    var description: String {
        switch self {
        case .connectTimeout(let s): return "连接超时 \(s)"
        case .handshake(let s):      return "握手失败 \(s)"
        case .proxyStatus(let s):    return "代理拒绝 \(s)"
        case .invalidResponse:       return "响应非法"
        case .closed:                return "连接已关闭"
        }
    }
}

struct Hop {
    var host: String
    var port: UInt16
    var username: String?
    var password: String?
    var scheme: ResidentialProxyScheme = .http
}

enum ResidentialProxyScheme {
    case http
    case socks5
}

final class OnceBox {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Void, Error>?

    init(_ c: CheckedContinuation<Void, Error>) { cont = c }

    func succeed() {
        lock.lock()
        let c = cont
        cont = nil
        lock.unlock()
        c?.resume()
    }

    func fail(_ e: Error) {
        lock.lock()
        let c = cont
        cont = nil
        lock.unlock()
        c?.resume(throwing: e)
    }
}

final class ChainTunnel {
    let connection: NWConnection
    private let queue: DispatchQueue

    init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    func send(_ data: Data) async throws {
        try await ChainTunnel.sendAll(connection, data)
    }

    func receive(max: Int = 65536) async throws -> Data {
        try await ChainTunnel.receiveSome(connection, max: max)
    }

    func close() { connection.cancel() }

    // MARK: 建链

    static func open(hops: [Hop],
                     finalTarget: String,
                     timeout: TimeInterval,
                     queue: DispatchQueue) async throws -> ChainTunnel {
        guard let first = hops.first,
              let port = NWEndpoint.Port(rawValue: first.port) else {
            throw ChainError.handshake("hops 为空")
        }

        let conn = NWConnection(host: NWEndpoint.Host(first.host), port: port, using: .tcp)
        let tunnel = ChainTunnel(connection: conn, queue: queue)

        queue.asyncAfter(deadline: .now() + timeout) { conn.cancel() }

        do {
            try await waitReady(conn, timeout: timeout, queue: queue)

            for (i, hop) in hops.enumerated() {
                let target = (i + 1 < hops.count)
                    ? "\(hops[i + 1].host):\(hops[i + 1].port)"
                    : finalTarget
                switch hop.scheme {
                case .http:
                    try await httpConnect(conn, hop: hop, target: target)
                case .socks5:
                    try await socks5Connect(conn, hop: hop, target: target)
                }
            }
            return tunnel
        } catch {
            conn.cancel()
            throw error
        }
    }

    // MARK: 底层

    /// 直接开一条到 host:port 的裸 TCP（不走 CONNECT），用于明文 HTTP 代理请求
    static func openTCP(host: String, port: UInt16, timeout: TimeInterval, queue: DispatchQueue) async throws -> NWConnection {
        guard let p = NWEndpoint.Port(rawValue: port) else {
            throw ChainError.handshake("端口非法 \(port)")
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: p, using: .tcp)
        do {
            try await waitReady(conn, timeout: timeout, queue: queue)
            return conn
        } catch {
            conn.cancel()
            throw error
        }
    }

    private static func waitReady(_ conn: NWConnection,
                                  timeout: TimeInterval,
                                  queue: DispatchQueue) async throws {
        try await withCheckedThrowingContinuation { cont in
            let box = OnceBox(cont)
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    box.succeed()
                case .failed(let e):
                    box.fail(e)
                case .waiting(let e):
                    box.fail(e)
                case .cancelled:
                    box.fail(ChainError.closed)
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                box.fail(ChainError.connectTimeout("\(conn.endpoint)"))
                conn.cancel()
            }
        }
    }

    static func sendAll(_ conn: NWConnection, _ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
    }

    static func receiveSome(_ conn: NWConnection, max: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, isComplete, err in
                if let err { cont.resume(throwing: err); return }
                if let data, !data.isEmpty { cont.resume(returning: data); return }
                if isComplete { cont.resume(throwing: ChainError.closed); return }
                cont.resume(throwing: ChainError.closed)
            }
        }
    }

    static func receiveExactly(_ conn: NWConnection, _ n: Int) async throws -> Data {
        var out = Data()
        while out.count < n {
            let chunk = try await receiveSome(conn, max: max(1, n - out.count))
            out.append(chunk)
        }
        return out
    }

    static func readHeader(_ conn: NWConnection, limit: Int = 32768) async throws -> (Data, Data) {
        var buf = Data()
        while true {
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = buf.subdata(in: buf.startIndex..<r.lowerBound)
                let rest = buf.subdata(in: r.upperBound..<buf.endIndex)
                return (head, rest)
            }
            if buf.count > limit { throw ChainError.invalidResponse }
            buf.append(try await receiveSome(conn, max: 4096))
        }
    }

    // MARK: HTTP CONNECT

    private static func httpConnect(_ conn: NWConnection, hop: Hop, target: String) async throws {
        var req = "CONNECT \(target) HTTP/1.1\r\n"
        req += "Host: \(hop.host)\r\n"
        req += "Proxy-Connection: keep-alive\r\n"
        req += "User-Agent: ResidentialSwitcher/1.0 (iOS)\r\n"
        if let u = hop.username, let p = hop.password, !u.isEmpty {
            let token = Data("\(u):\(p)".utf8).base64EncodedString()
            req += "Proxy-Authorization: Basic \(token)\r\n"
        }
        req += "\r\n"
        try await sendAll(conn, Data(req.utf8))

        let (head, _) = try await readHeader(conn)
        let text = String(decoding: head, as: UTF8.self)
        let status = text.components(separatedBy: "\r\n").first ?? ""
        let parts = status.split(separator: " ")
        guard parts.count >= 2, let code = Int(parts[1]) else {
            throw ChainError.invalidResponse
        }
        guard (200..<300).contains(code) else {
            throw ChainError.proxyStatus("\(hop.host):\(hop.port) => \(status)")
        }
    }

    // MARK: SOCKS5

    private static func socks5Connect(_ conn: NWConnection, hop: Hop, target: String) async throws {
        let needAuth = (hop.username ?? "").isEmpty == false
        var greet = Data([0x05])
        greet.append(contentsOf: needAuth ? [0x02, 0x00, 0x02] : [0x01, 0x00])
        try await sendAll(conn, greet)

        let sel = try await receiveExactly(conn, 2)
        guard sel[0] == 0x05 else { throw ChainError.handshake("socks5 版本错") }

        if sel[1] == 0x02 {
            let u = Data((hop.username ?? "").utf8)
            let p = Data((hop.password ?? "").utf8)
            var auth = Data([0x01, UInt8(u.count)])
            auth.append(u)
            auth.append(UInt8(p.count))
            auth.append(p)
            try await sendAll(conn, auth)
            let r = try await receiveExactly(conn, 2)
            guard r[1] == 0x00 else { throw ChainError.handshake("socks5 认证失败") }
        } else if sel[1] != 0x00 {
            throw ChainError.handshake("socks5 方式被拒 \(sel[1])")
        }

        let hp = target.split(separator: ":")
        let host = String(hp[0])
        let port = UInt16(hp.count > 1 ? String(hp[1]) : "443") ?? 443

        var req = Data([0x05, 0x01, 0x00])
        if let v4 = IPv4Address(host) {
            req.append(0x01)
            withUnsafeBytes(of: v4.rawValue) { req.append(contentsOf: $0) }
        } else {
            let h = Data(host.utf8)
            req.append(0x03)
            req.append(UInt8(h.count))
            req.append(h)
        }
        req.append(UInt8(port >> 8))
        req.append(UInt8(port & 0xFF))
        try await sendAll(conn, req)

        let head = try await receiveExactly(conn, 4)
        guard head[1] == 0x00 else { throw ChainError.proxyStatus("socks5 CONNECT \(head[1])") }
        switch head[3] {
        case 0x01:
            _ = try await receiveExactly(conn, 6)
        case 0x04:
            _ = try await receiveExactly(conn, 18)
        case 0x03:
            let len = try await receiveExactly(conn, 1)[0]
            _ = try await receiveExactly(conn, Int(len) + 2)
        default:
            throw ChainError.invalidResponse
        }
    }
}

enum Pipe {
    static func bidirectional(client: NWConnection, tunnel: ChainTunnel) {
        a2b(client, tunnel.connection)
        a2b(tunnel.connection, client)
    }

    private static func a2b(_ from: NWConnection, _ to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, err in
            if let data, !data.isEmpty {
                to.send(content: data, completion: .contentProcessed { sendErr in
                    if sendErr != nil || isComplete {
                        from.cancel()
                        to.cancel()
                    } else {
                        a2b(from, to)
                    }
                })
            } else if isComplete || err != nil {
                from.cancel()
                to.cancel()
            } else {
                a2b(from, to)
            }
        }
    }
}
