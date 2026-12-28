import Foundation
import Network

// MARK: - App Group 共享配置（App 与扩展都能读）

struct SharedConfig: Codable {
    var residentialHost: String = ""
    var residentialPort: UInt16 = 8000
    var residentialUser: String = ""
    var residentialPass: String = ""
    var sessionTemplate: String = "{user}-session-{session}"
    var scheme: String = "http"            // http / socks5
    /// 第一跳：境外 relay（http/socks5），留空则直连住宅
    var relayHost: String = ""
    var relayPort: UInt16 = 0
    var relayUser: String = ""
    var relayPass: String = ""
    var relayScheme: String = "socks5"
    var sticky: Bool = false
}

enum SharedStore {
    static let suite = "group.local.residential.switcher"
    static let key = "shared.config"

    static func load() -> SharedConfig {
        guard let d = UserDefaults(suiteName: suite)?.data(forKey: key),
              let c = try? JSONDecoder().decode(SharedConfig.self, from: d) else {
            return SharedConfig()
        }
        return c
    }

    static func save(_ c: SharedConfig) {
        guard let d = try? JSONEncoder().encode(c) else { return }
        UserDefaults(suiteName: suite)?.set(d, forKey: key)
    }
}

// MARK: - 结果盒（供同步等待使用）

private final class DialResultBox: @unchecked Sendable {
    var value: Result<NWConnection, Error> = .failure(ChainError.handshake("init"))
}

// MARK: - 每流 dial

final class ChainDial {
    private let queue = DispatchQueue(label: "chaindial", attributes: .concurrent)
    private let lock = NSLock()
    private var stickyToken: String?

    private func random(_ n: Int) -> String {
        let c = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<n).map { _ in c[Int.random(in: 0..<c.count)] })
    }

    private func token(_ cfg: SharedConfig) -> String {
        if !cfg.sticky { return random(10) }
        lock.lock()
        defer { lock.unlock() }
        if let t = stickyToken { return t }
        let t = random(10)
        stickyToken = t
        return t
    }

    /// 建到 host:port 的隧道（含 relay + 住宅两跳），同步返回
    func dial(host: String, port: UInt16, timeout: TimeInterval = 12) throws -> NWConnection {
        let cfg = SharedStore.load()

        guard !cfg.residentialHost.isEmpty else {
            throw ChainError.handshake("住宅网关未配置")
        }

        var hops: [Hop] = []

        if !cfg.relayHost.isEmpty, cfg.relayPort > 0 {
            hops.append(Hop(host: cfg.relayHost,
                            port: cfg.relayPort,
                            username: cfg.relayUser.isEmpty ? nil : cfg.relayUser,
                            password: cfg.relayPass,
                            scheme: cfg.relayScheme == "http" ? .http : .socks5))
        }

        let user = cfg.sessionTemplate
            .replacingOccurrences(of: "{user}", with: cfg.residentialUser)
            .replacingOccurrences(of: "{session}", with: token(cfg))

        hops.append(Hop(host: cfg.residentialHost,
                        port: cfg.residentialPort,
                        username: cfg.residentialUser.isEmpty ? nil : user,
                        password: cfg.residentialPass,
                        scheme: cfg.scheme == "http" ? .http : .socks5))

        let box = DialResultBox()
        let sem = DispatchSemaphore(value: 0)
        let q = queue
        let hopsCopy = hops

        Task.detached {
            do {
                let t = try await ChainTunnel.open(hops: hopsCopy,
                                                   finalTarget: "\(host):\(port)",
                                                   timeout: timeout,
                                                   queue: q)
                box.value = .success(t.connection)
            } catch {
                box.value = .failure(error)
            }
            sem.signal()
        }

        sem.wait()
        return try box.value.get()
    }
}
