# 住宅 IP 切换器（iOS / 可直接出 IPA）

iOS 端动态住宅 IP 管理 + 轮换工具。**前提：FlClash 已以 VPN 方式跑起来并已出海**——iOS 上 FlClash 的 TUN 已经把设备全部 TCP 送出国，所以 App 这边只做"单跳住宅 + 换会话"，串联那一层由 FlClash 系统级完成。

## 为什么 iOS 这样做

| iOS 事实 | 影响 |
|---|---|
| 同一时刻只允许一个 `NEPacketTunnelProvider` 生效 | FlClash 开着时，自己写的隧道扩展会被顶掉 |
| `packet-tunnel-provide` 要付费账号 + App ID 开 Network Extensions 能力 | 免费证书签的隧道扩展启动即报 `NEConfigurationErrorDomain 1` |
| 本仓库默认 Target 不带任何 entitiement | 全能签 / Sideloadly 的任何证书都能签，装得上 |

所以默认出包 = 方案 A（零权限，全能签直接签），方案 B（接管全机）放在 `project-full.yml` 里按需启用。

## 目录

```
ResidentialSwitcher/
├── project.yml                    # 方案A：普通 App（默认，用于出 IPA）
├── project-full.yml               # 方案B：App + NEPacketTunnelProvider 扩展
├── Sources/App/                   # 界面 + 请求 + 轮换 + 持久化
│   ├── AppMain.swift
│   ├── ContentView.swift
│   ├── ProxyModels.swift
│   ├── ProxyStore.swift
│   ├── ResidentialClient.swift
│   ├── Info.plist
│   └── App.entitlements           # 仅方案B使用
├── Sources/Shared/Chain.swift      # CONNECT 嵌套隧道（方案B复用）
├── Sources/Tunnel/                 # 方案B扩展骨架
│   ├── PacketTunnelProvider.swift
│   ├── ChainDial.swift
│   ├── Bridge.h / lwip_stub.c
│   ├── Info.plist
│   └── Tunnel.entitlements
├── scripts/build_ipa.sh            # macOS 上一键出无签名 IPA
├── build/ExportOptions.plist       # 有证书时导出用
└── .github/workflows/build-ipa.yml # 手机/Windows 上借 GitHub 的 Mac 出包
```

## 出 IPA（手上只有 Windows，没有 Mac）

1. 建一个 GitHub 仓库（私有即可），把本目录**整个**内容推上去。
2. 仓库 → `Actions` → 左侧 `build-ipa` → `Run workflow`。
3. 等 3–6 分钟，跑完在运行详情页最下方 `Artifacts` 下载 `ResidentialSwitcher-ipa`。
4. 解压得到 `ResidentialSwitcher-unsigned.ipa`。

本地有 Mac 的话，一条命令等价：

```bash
brew install xcodegen
chmod +x scripts/build_ipa.sh
./scripts/build_ipa.sh
# 产物: build/ResidentialSwitcher-unsigned.ipa
```

## 用全能签装

1. 把 `.ipa` 传到手机（微信文件传输助手 / iCloud 云盘 / AirDrop 都行）。
2. 全能签 → `导入` → 选这个 ipa。
3. 签名配置：
   - 证书：你自己的（企业签或自签）
   - **App Groups：不开**
   - **推送 / 应用扩展 / 后台模式：都不用勾**
   - 如果提示 `UISupportedDevices` 或机型限制，勾上"移除机型限制"再签
4. 点安装，回桌面信任描述文件。

ipa 是无签名的，全能签会整包重签，`Info.plist` 里的 `CFBundleIdentifier` 会被改成签名通道分配的，属于正常现象。

## 首次使用

1. 手机先开 FlClash，节点选**美国/目标国**，确认 Safari 打开 `https://api.ipify.org` 显示的是机场 IP。
2. 打开「住宅IP」App → 添加线路：
   - 网关域名：服务商给的，例如 `gate.pr.oxylabs.io`
   - 端口：`8000`（HTTP）或 `7777`（SOCKS5）
   - 用户名 / 密码：服务商账号
   - 会话模板：按服务商选
  
   | 服务商 | 会话模板 |
   |---|---|
   | Bright Data | `{user}-session-{session}` |
   | Oxylabs | `{user}-sessid-{session}` |
   | IPRoyal | `{user}_session-{session}` |
   | 711proxy / 大多数国产 | `{user}-session-{session}` |
   | Smartproxy / Decodo | `{user}-session-{session}` |

3. 点「检测出口」→ 应显示住宅 IP，`归属` 里 `as` 字段应是 Comcast / Verizon / AT&T 之类住宅 ASN。
4. 点「连打5次」→ 出现 3~5 个不同 IP = 轮换正常；5 次全同 = 会话模板没生效，回第 2 步核对占位符。
5. 做登录/下单这类多步流程时打开「粘性会话」；纯抓取关掉它。

## 导出给 FlClash 用（零代码串联）

App 里点「导出 FlClash 链式配置」，复制出来的 `proxies` / `proxy-groups` 直接并进 FlClash 的 `config.yaml`。mihomo 的 `dialer-proxy` 就是原生串联：

```yaml
proxies:
  - name: "住宅-1"
    type: http
    server: gate.pr.oxylabs.io
    port: 8000
    username: "USER-sessid-r10a2f7c91"
    password: "PASS"
    dialer-proxy: "机场-落地"      # ← 第一跳：你正在用的境外节点
    udp: false
```

把 `机场-落地` 换成你配置里实际的节点名即可。

## 方案 B：接管全机（付费账号才走）

```bash
xcodegen generate --spec project-full.yml
# 编辑 project-full.yml 填 DEVELOPMENT_TEAM
open ResidentialSwitcher.xcodeproj    # 真机 Run
```

- 扩展里已经写好 `startTunnel` 的 `NEPacketTunnelNetworkSettings`（198.18.0.1/15、MTU 1500、DNS 198.18.0.2）和每流 dial 的桥接（`rsw_on_flow` / `rsw_stack_write`）。
- `Sources/Tunnel/lwip_stub.c` 是占位实现，编译能过但隧道空转。真正接管流量要把 lwIP 源码加进 `TunnelExt` Target，按文件头注释把 `tcp_*` 回调和 `NEPacketTunnelFlow.readPackets/writePackets` 接上。
- 需要 App Group `group.local.residential.switcher` 在开发者后台登记，并给两个 Target 都勾上。

## 已知边界

- 明文 HTTP 走 `NSAllowsArbitraryLoads`，仅为探测 `ip-api.com`；生产环境把那条 Section 里的 geo 检测换成 HTTPS 源即可。
- 每请求一个 `URLSession`（`ephemeral`），连接不复用，这是"每个请求一个新 IP"的实现方式，代价是握手开销。要吞吐就把 `sticky` 打开，让连接在会话内复用。
- 并发上限跟你的住宅套餐端口数绑定，`burst(5)` 是串行发的，不会打满。
