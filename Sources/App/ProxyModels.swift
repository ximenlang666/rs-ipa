import Foundation

// MARK: - 住宅线路

struct ResidentialProxy: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var host: String
    var port: Int
    var username: String
    var password: String
    var scheme: Scheme = .http
    /// {user} 原用户名，{session} 随机会话号
    var sessionTemplate: String = "{user}-session-{session}"
    var enabled: Bool = true

    enum Scheme: String, Codable, CaseIterable, Identifiable {
        case http
        case socks5

        var id: String { rawValue }
        var label: String { self == .http ? "HTTP(S)" : "SOCKS5" }
    }

    var display: String { "\(scheme.label) \(host):\(port)" }
}

// MARK: - 线路池

struct PoolState: Codable {
    var proxies: [ResidentialProxy] = []
    var sticky: Bool = false
    var rotateSeconds: Double = 300
    var cursor: Int = 0
}

// MARK: - 日志时间戳

enum RSLog {
    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static func line(_ s: String) -> String {
        "[\(fmt.string(from: Date()))] \(s)"
    }
}
