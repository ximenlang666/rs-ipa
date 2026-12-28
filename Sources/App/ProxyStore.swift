import Foundation
import Combine

@MainActor
final class ProxyStore: ObservableObject {
    @Published var state: PoolState {
        didSet { save() }
    }
    @Published var logs: [String] = []
    @Published var busy = false
    @Published var lastExit = "-"
    @Published var lastProxy = "-"
    @Published var lastGeo = "-"

    private let key = "rs.pool.v1"
    private let seedKey = "rs.seed.ipdeep.v1"
    private let seedKey2 = "rs.seed.ipreed.v2"

    /// 内置默认线路：ipdeep 美国住宅（照你给的链接原样保存）
    static let ipdeepDefault = ResidentialProxy(
        name: "ipdeep-US",
        host: "gate.ipdeep.com",
        port: 8082,
        username: "d3612738000-res-country-us-session-21697330-sessiontime-5",
        password: "ddd123123",
        scheme: .http,
        sessionTemplate: "{user}-session-{session}-sessiontime-5",
        enabled: true
    )

    /// 第二条内置线路：ipreed 美国住宅（实测可用、真轮换）
    static let ipreedDefault = ResidentialProxy(
        name: "ipreed-US",
        host: "us.ipreed.com",
        port: 1111,
        username: "1p7m3rydkalfnipreed_g-US_f-1001",
        password: "157632896",
        scheme: .http,
        sessionTemplate: "{user}_sid-{session}_l-5",
        enabled: true
    )

    init() {
        var loaded: PoolState
        if let d = UserDefaults.standard.data(forKey: key),
           let s = try? JSONDecoder().decode(PoolState.self, from: d) {
            loaded = s
        } else {
            loaded = PoolState()
        }

        // 首次启动：把两条默认线路都塞进去
        if !UserDefaults.standard.bool(forKey: seedKey) {
            let def = Self.ipdeepDefault
            let exists = loaded.proxies.contains {
                $0.host.lowercased() == def.host.lowercased() && $0.port == def.port
            }
            if !exists {
                loaded.proxies.insert(def, at: 0)
            }
            loaded.proxies.removeAll { $0.host.isEmpty && $0.username.isEmpty }
            if loaded.proxies.isEmpty { loaded.proxies = [def] }
            UserDefaults.standard.set(true, forKey: seedKey)
        }

        // 升级：补一条 ipreed 并修正 ipdeep 会话模板（让「连打5次」能真换 IP）
        if !UserDefaults.standard.bool(forKey: seedKey2) {
            let r = Self.ipreedDefault
            if !loaded.proxies.contains(where: { $0.host.lowercased() == r.host.lowercased() && $0.port == r.port }) {
                loaded.proxies.append(r)
            }
            for i in loaded.proxies.indices {
                if loaded.proxies[i].host.lowercased() == Self.ipdeepDefault.host.lowercased() {
                    loaded.proxies[i].sessionTemplate = "{user}-session-{session}-sessiontime-5"
                    if loaded.proxies[i].username.hasPrefix("d3612738000-res-country-us") {
                        loaded.proxies[i].username = "d3612738000-res-country-us"
                    }
                }
            }
            UserDefaults.standard.set(true, forKey: seedKey2)
        }

        if loaded.proxies.isEmpty { loaded.proxies = [Self.ipreedDefault] }
        state = loaded
        log("就绪。前提：FlClash 已开启 VPN 并已出海")
    }

    // MARK: 持久化

    private func save() {
        if let d = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(d, forKey: key)
        }
    }

    func log(_ s: String) {
        logs.append(RSLog.line(s))
        if logs.count > 300 { logs.removeFirst(logs.count - 300) }
    }

    // MARK: 轮换

    var activeProxies: [ResidentialProxy] {
        state.proxies.filter { $0.enabled && !$0.host.isEmpty }
    }

    func next() -> ResidentialProxy? {
        let pool = activeProxies
        guard !pool.isEmpty else { return nil }
        let i = state.cursor % pool.count
        state.cursor = (i + 1) % pool.count
        return pool[i]
    }

    func rotateNow() {
        ResidentialClient.shared.resetSessions()
        log("手动切换：会话池已清空，后续连接全部换新 IP")
    }

    // MARK: 动作

    func checkExit() {
        guard !busy else { return }
        guard let p = next() else {
            log("线路池为空，先在下面填网关域名和账号")
            return
        }
        busy = true
        Task {
            let ip = await ResidentialClient.shared.exitIP(p, sticky: state.sticky)
            let geo = await ResidentialClient.shared.geo(p, sticky: state.sticky)
            self.lastExit = ip
            self.lastProxy = "\(p.name)  \(p.display)"
            self.lastGeo = geo
            self.log("出口 \(ip) via \(p.name)")
            self.log("归属 \(geo)")
            self.busy = false
        }
    }

    func burst(_ n: Int = 5) {
        guard !busy else { return }
        guard !activeProxies.isEmpty else {
            log("线路池为空")
            return
        }
        busy = true
        Task {
            for i in 1...n {
                guard let p = next() else { break }
                let ip = await ResidentialClient.shared.exitIP(p, sticky: state.sticky)
                self.log("第\(i)次：\(ip)  via \(p.name)")
            }
            self.busy = false
        }
    }

    func grab(_ urlString: String) {
        guard !busy else { return }
        guard let url = URL(string: urlString), url.scheme != nil else {
            log("URL 写法有误：\(urlString)")
            return
        }
        guard let p = next() else {
            log("线路池为空")
            return
        }
        busy = true
        Task {
            do {
                let r = try await ResidentialClient.shared.fetch(url, via: p, sticky: state.sticky)
                let preview = r.text
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                self.log("GET \(url.absoluteString) → HTTP \(r.code)，\(r.data.count) 字节")
                self.log("预览：" + String(preview.prefix(220)))
            } catch {
                let n = error as NSError
                self.log("请求失败：\(n.domain)#\(n.code) \(n.localizedDescription)")
            }
            self.busy = false
        }
    }

    // MARK: 导出 Clash 配置（给了 FlClash 原生串联用）

    func clashConfig() -> String {
        var s = "# 由 ResidentialSwitcher 生成\n"
        s += "# 用法：把 proxies / proxy-groups 两段并进 FlClash 的 config.yaml\n"
        s += "# 机场-落地 换成你实际在用的节点名\n\n"
        s += "proxies:\n"

        var names: [String] = []
        for (i, p) in activeProxies.enumerated() {
            let name = "住宅-\(i + 1)"
            names.append("\"\(name)\"")
            let type = p.scheme == .socks5 ? "socks5" : "http"
            let sampleUser = p.sessionTemplate
                .replacingOccurrences(of: "{user}", with: p.username)
                .replacingOccurrences(of: "{session}", with: "r10a2f7c91")
            s += "  - name: \"\(name)\"\n"
            s += "    type: \(type)\n"
            s += "    server: \(p.host)\n"
            s += "    port: \(p.port)\n"
            s += "    username: \"\(sampleUser)\"\n"
            s += "    password: \"\(p.password)\"\n"
            s += "    dialer-proxy: \"机场-落地\"\n"
            s += "    udp: false\n\n"
        }

        s += "proxy-groups:\n"
        s += "  - name: \"住宅轮换\"\n"
        s += "    type: url-test\n"
        s += "    url: \"http://api.ipify.org\"\n"
        s += "    interval: 60\n"
        s += "    tolerance: 30\n"
        s += "    proxies: [\(names.joined(separator: ", "))]\n\n"
        s += "rules:\n  - MATCH,住宅轮换\n"
        return s
    }
}
