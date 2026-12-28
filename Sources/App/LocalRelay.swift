import Foundation
import Network

/// 本地中继：URLSession → 127.0.0.1:随机端口 → 自己发 CONNECT（Host: 网关域名）→ ipdeep → 目标站
///
/// 为什么要它：ipdeep 网关只认 `Host: gate.ipdeep.com` 的 CONNECT。
/// CFNetwork 发出的 CONNECT 里 Host 永远是目标站（api.ipify.org:443），
/// 网关收到后直接不回包，CFNetwork 就抛 kCFErrorHTTPSProxyConnectionFailure(310)。
/// 本地中继把 Host 改对，再把隧道字节原样透传。
final class LocalRelay {
    static let shared = LocalRelay()

    private let queue = DispatchQueue(label: "rs.relay", attributes: .concurrent)
    private var listener: NWListener?
    private var gate: ResidentialProxy?
    private var gateUser: String = ""
    private(set) var port: UInt16 = 0

    func configure(proxy: ResidentialProxy, username: String) {
        gate = proxy
        gateUser = username
    }

    func ensureStarted() throws -> UInt16 {
        if port != 0 { return port }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.acceptLocalOnly = true

        let l = try NWListener(using: params, on: .any)
        l.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        l.start(queue: queue)

        let deadline = Date().addingTimeInterval(3)
        while l.port == nil && Date() < deadline {
            usleep(20_000)
        }
        guard let p = l.port?.rawValue else {
            throw ChainError.handshake("本地中继起不来")
        }
        listener = l
        port = p
        return p
    }

    // MARK: - 每条本地连接

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        guard let gate = gate else {
            conn.cancel()
            return
        }
        let user = gateUser

        Task { [weak self] in
            guard let self else { conn.cancel(); return }
            do {
                let (head, rest) = try await ChainTunnel.readHeader(conn)
                let text = String(decoding: head, as: UTF8.self)
                let lines = text.components(separatedBy: "\r\n")
                guard let first = lines.first else { throw ChainError.invalidResponse }
                let parts = first.split(separator: " ")
                guard parts.count >= 2 else { throw ChainError.invalidResponse }

                let method = String(parts[0]).uppercased()
                let urlPart = String(parts[1])
                let isConnect = (method == "CONNECT")

                var target = ""
                var outHead = Data()

                if isConnect {
                    target = urlPart
                } else {
                    guard let url = URL(string: urlPart), let h = url.host else {
                        throw ChainError.invalidResponse
                    }
                    let p = url.port ?? 80
                    target = "\(h):\(p)"
                    var path = url.path.isEmpty ? "/" : url.path
                    if let q = url.query { path += "?" + q }
                    var kept = ["\(method) \(path) HTTP/1.1"]
                    for line in lines.dropFirst() where !line.isEmpty {
                        let low = line.lowercased()
                        if low.hasPrefix("host:") { continue }
                        if low.hasPrefix("proxy-connection:") { continue }
                        if low.hasPrefix("proxy-authorization:") { continue }
                        kept.append(line)
                    }
                    kept.append("Host: \(gate.host)")
                    outHead = Data((kept.joined(separator: "\r\n") + "\r\n\r\n").utf8)
                }

                let hop = Hop(host: gate.host,
                              port: UInt16(gate.port),
                              username: user,
                              password: gate.password,
                              scheme: .http)

                let tunnel = try await ChainTunnel.open(hops: [hop],
                                                        finalTarget: target,
                                                        timeout: 20,
                                                        queue: self.queue)

                if isConnect {
                    try await tunnel.send(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
                    if !rest.isEmpty { try await tunnel.send(rest) }
                } else {
                    var payload = outHead
                    payload.append(rest)
                    try await tunnel.send(payload)
                }

                Pipe.bidirectional(client: conn, tunnel: tunnel)
            } catch {
                conn.cancel()
            }
        }
    }
}
