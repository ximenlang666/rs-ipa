import Foundation

/// 代理认证：住宅网关基本都要求 Basic/Digest，系统会在 407 后回调这里
final class ProxyAuthDelegate: NSObject, URLSessionTaskDelegate {
    private let user: String
    private let pass: String

    init(user: String, pass: String) {
        self.user = user
        self.pass = pass
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.isProxy || challenge.previousFailureCount < 3 {
            completionHandler(.useCredential,
                              URLCredential(user: user, password: pass, persistence: .forSession))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

/// 通过住宅网关发请求。iOS 侧第一跳（出境）由 FlClash 的系统 VPN 完成，
/// 这里只负责"单跳住宅 + 每次新会话换 IP"。
final class ResidentialClient {
    static let shared = ResidentialClient()

    private var sessions: [UUID: String] = [:]
    private let lock = NSLock()

    // MARK: 会话号

    private func randomToken(_ n: Int = 10) -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<n).map { _ in chars[Int.random(in: 0..<chars.count)] })
    }

    func sessionToken(for p: ResidentialProxy, sticky: Bool) -> String {
        if !sticky { return randomToken() }
        lock.lock()
        defer { lock.unlock() }
        if let s = sessions[p.id] { return s }
        let s = randomToken()
        sessions[p.id] = s
        return s
    }

    func resetSessions() {
        lock.lock()
        sessions.removeAll()
        lock.unlock()
    }

    func effectiveUsername(_ p: ResidentialProxy, sticky: Bool) -> String {
        guard !p.sessionTemplate.isEmpty else { return p.username }
        let token = sessionToken(for: p, sticky: sticky)
        return p.sessionTemplate
            .replacingOccurrences(of: "{user}", with: p.username)
            .replacingOccurrences(of: "{session}", with: token)
    }

    // MARK: 代理字典

    private func proxyDictionary(_ p: ResidentialProxy) -> [AnyHashable: Any] {
        switch p.scheme {
        case .http:
            return [
                "HTTPEnable": 1,
                "HTTPProxy": p.host,
                "HTTPPort": p.port,
                "HTTPSEnable": 1,
                "HTTPSProxy": p.host,
                "HTTPSPort": p.port
            ]
        case .socks5:
            return [
                "SOCKSEnable": 1,
                "SOCKSProxy": p.host,
                "SOCKSPort": p.port
            ]
        }
    }

    // MARK: 请求

    @discardableResult
    func fetch(_ url: URL,
               via p: ResidentialProxy,
               sticky: Bool,
               timeout: TimeInterval = 30) async throws -> (data: Data, code: Int, text: String) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout * 2
        cfg.connectionProxyDictionary = proxyDictionary(p)
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.waitsForConnectivity = false

        let delegate = ProxyAuthDelegate(user: effectiveUsername(p, sticky: sticky), pass: p.password)
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")

        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return (data, code, String(decoding: data, as: UTF8.self))
    }

    /// 出口 IP
    func exitIP(_ p: ResidentialProxy, sticky: Bool) async -> String {
        do {
            let url = URL(string: "https://api.ipify.org")!
            let r = try await fetch(url, via: p, sticky: sticky, timeout: 25)
            let ip = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if r.code == 200, !ip.isEmpty, ip.count <= 45 { return ip }
            return "(HTTP \(r.code))"
        } catch {
            return "(失败: \(shortError(error)))"
        }
    }

    /// 归属地，看 ASN 判断是不是真住宅
    func geo(_ p: ResidentialProxy, sticky: Bool) async -> String {
        do {
            let url = URL(string: "http://ip-api.com/json/?fields=query,country,city,isp,org,as")!
            let r = try await fetch(url, via: p, sticky: sticky, timeout: 25)
            return r.text
        } catch {
            return "(失败: \(shortError(error)))"
        }
    }

    private func shortError(_ e: Error) -> String {
        let n = (e as NSError)
        return "\(n.domain)#\(n.code) \(n.localizedDescription)"
    }
}
