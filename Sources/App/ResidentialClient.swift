import Foundation

/// 代理认证回调。
/// 关键点：URLSession 的「代理认证」（407）走的是 **session 级** 委托
/// `urlSession(_:didReceive challenge:)`，不是 task 级。
/// 只实现 task 级时，407 之后没人接招，CFNetwork 直接抛
/// kCFErrorHTTPSProxyConnectionFailure（310）。
final class ProxyAuthDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    private let user: String
    private let pass: String

    init(user: String, pass: String) {
        self.user = user
        self.pass = pass
    }

    // session 级：代理认证走这里
    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        answer(challenge, completionHandler)
    }

    // task 级：服务器认证走这里（一并接住）
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        answer(challenge, completionHandler)
    }

    private func answer(_ challenge: URLAuthenticationChallenge,
                        _ completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        let supported: Set<String> = [
            NSURLAuthenticationMethodHTTPBasic,
            NSURLAuthenticationMethodHTTPDigest,
            NSURLAuthenticationMethodNTLM,
            NSURLAuthenticationMethodNegotiate
        ]
        guard supported.contains(method), challenge.previousFailureCount < 3 else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential,
                          URLCredential(user: user, password: pass, persistence: .forSession))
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
                "HTTPSPort": p.port,
                "ExcludeSimpleHostnames": 0
            ]
        case .socks5:
            return [
                "SOCKSEnable": 1,
                "SOCKSProxy": p.host,
                "SOCKSPort": p.port
            ]
        }
    }

    // MARK: 凭据预置

    /// 把凭据塞进共享的 URLCredentialStorage，让 CFNetwork 在 407 之前就能预发
    /// Proxy-Authorization，减少一轮往返，也避开部分 iOS 版本对代理 407 的处理差异。
    private func preloadCredential(_ p: ResidentialProxy, user: String) {
        let cred = URLCredential(user: user, password: p.password, persistence: .forSession)
        for proto in ["http", "https"] {
            let space = URLProtectionSpace(host: p.host,
                                           port: p.port,
                                           protocol: proto,
                                           realm: nil,
                                           authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
            URLCredentialStorage.shared.setDefaultCredential(cred, for: space)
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
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.waitsForConnectivity = false

        let user = effectiveUsername(p, sticky: sticky)

        // 关键：不把 URLSession 的代理直接指向 ipdeep。
        // ipdeep 网关只认 `Host: gate.ipdeep.com` 的 CONNECT，而 CFNetwork 的 CONNECT
        // 里 Host 永远是目标站，会被网关无视 → kCFErrorHTTPSProxyConnectionFailure(310)。
        // 所以先指向本机中继，由中继自己发 CONNECT（Host 正确），再把字节原样透传。
        let relay = LocalRelay.shared
        relay.configure(proxy: p, username: user)
        let relayPort = try relay.ensureStarted()

        cfg.connectionProxyDictionary = [
            "HTTPEnable": 1,
            "HTTPProxy": "127.0.0.1",
            "HTTPPort": Int(relayPort),
            "HTTPSEnable": 1,
            "HTTPSProxy": "127.0.0.1",
            "HTTPSPort": Int(relayPort),
            "ExcludeSimpleHostnames": 0
        ]

        let delegate = ProxyAuthDelegate(user: user, pass: p.password)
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
        let n = e as NSError
        var s = "\(n.domain)#\(n.code)"
        if let u = n.userInfo[NSUnderlyingErrorKey] as? NSError {
            s += " <- \(u.domain)#\(u.code)"
            if let u2 = u.userInfo[NSUnderlyingErrorKey] as? NSError {
                s += " <- \(u2.domain)#\(u2.code)"
            }
        }
        return s
    }
}
