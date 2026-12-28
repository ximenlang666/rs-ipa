import Foundation
import Network
import NetworkExtension
import os.log

/// Swift 侧入口：C（lwIP 胶水）拿到新连接的目标地址后回调这里
@_cdecl("rsw_on_flow")
public func rsw_on_flow(_ handle: UInt32, _ host: UnsafePointer<CChar>?, _ port: UInt32) {
    let hostStr = host.map { String(cString: $0) } ?? ""
    FlowBridge.shared.handle(handle: handle, host: hostStr, port: UInt16(truncatingIfNeeded: port))
}

@_cdecl("rsw_on_log")
public func rsw_on_log(_ msg: UnsafePointer<CChar>?) {
    guard let msg else { return }
    os_log("[stack] %{public}@", String(cString: msg))
}

// MARK: - 核内连接 ↔ 隧道 字节桥

final class FlowBridge {
    static let shared = FlowBridge()

    private let queue = DispatchQueue(label: "flowbridge", attributes: .concurrent)
    private let lock = NSLock()
    private var flows: [UInt32: NWConnection] = [:]

    func handle(handle: UInt32, host: String, port: UInt16) {
        do {
            let conn = try ChainDial().dial(host: host, port: port)
            lock.lock()
            flows[handle] = conn
            lock.unlock()

            conn.stateUpdateHandler = { [weak self] st in
                switch st {
                case .failed, .cancelled:
                    rsw_stack_close(handle)
                    self?.drop(handle)
                default:
                    break
                }
            }
            conn.start(queue: queue)
            pumpToStack(conn, handle: handle)
        } catch {
            os_log("dial %{public}@:%d failed: %{public}@", host, Int(port), "\(error)")
            rsw_stack_close(handle)
        }
    }

    /// 隧道 → 核内
    private func pumpToStack(_ conn: NWConnection, handle: UInt32) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, done, err in
            if let data, !data.isEmpty {
                data.withUnsafeBytes { raw in
                    if let base = raw.bindMemory(to: UInt8.self).baseAddress {
                        _ = rsw_stack_write(handle, base, Int32(data.count))
                    }
                }
            }
            if done || err != nil {
                conn.cancel()
                self?.drop(handle)
                return
            }
            self?.pumpToStack(conn, handle: handle)
        }
    }

    /// 核内 → 隧道（由 C 侧调用 rsw_stack_write 的兄弟函数转发进来）
    func writeToTunnel(handle: UInt32, data: Data) {
        lock.lock()
        let conn = flows[handle]
        lock.unlock()
        guard let conn else { return }
        conn.send(content: data, completion: .contentProcessed { _ in })
    }

    func close(handle: UInt32) {
        lock.lock()
        let conn = flows.removeValue(forKey: handle)
        lock.unlock()
        conn?.cancel()
    }

    private func drop(_ handle: UInt32) {
        lock.lock()
        flows.removeValue(forKey: handle)
        lock.unlock()
    }
}

// MARK: - 隧道提供者

final class PacketTunnelProvider: NEPacketTunnelProvider {

    override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping (Error?) -> Void) {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "10.7.0.1")

        let v4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.0.0"])
        v4.includedRoutes = [NEIPv4Route.default()]
        v4.excludedRoutes = []
        settings.ipv4Settings = v4

        settings.mtu = 1500

        let dns = NEDNSSettings(servers: ["198.18.0.2"])
        dns.matchDomains = [""]
        settings.dnsSettings = dns

        setTunnelNetworkSettings(settings) { error in
            if let error {
                os_log("setTunnelNetworkSettings failed: %{public}@", "\(error)")
                completionHandler(error)
                return
            }
            rsw_stack_start()
            completionHandler(nil)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        rsw_stack_stop()
        completionHandler()
    }
}
