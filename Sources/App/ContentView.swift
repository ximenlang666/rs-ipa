import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var store = ProxyStore()
    @State private var editing: ResidentialProxy?
    @State private var urlText = "https://api.ipify.org"
    @State private var showConfig = false

    var body: some View {
        NavigationView {
            Form {
                Section {
                    HStack(spacing: 10) {
                        Button {
                            store.checkExit()
                        } label: {
                            Label("检测出口", systemImage: "bolt.horizontal")
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            store.burst(5)
                        } label: {
                            Label("连打5次", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .buttonStyle(.bordered)
                    }
                    .disabled(store.busy)

                    HStack(spacing: 10) {
                        Button {
                            store.rotateNow()
                        } label: {
                            Label("换 IP", systemImage: "shuffle")
                        }
                        .buttonStyle(.bordered)

                        Toggle("粘性会话", isOn: $store.state.sticky)
                    }

                    if store.busy {
                        HStack {
                            ProgressView()
                            Text("执行中…").foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("操作")
                } footer: {
                    Text("粘性会话打开：同一会话固定 IP，适合登录/下单流程；关闭：每次请求换 IP。")
                }

                Section {
                    row("出口 IP", store.lastExit, mono: true)
                    row("归属", store.lastGeo, mono: false)
                    row("使用线路", store.lastProxy, mono: false)
                } header: {
                    Text("状态")
                }

                Section {
                    ForEach($store.state.proxies) { $p in
                        HStack(alignment: .top, spacing: 8) {
                            Toggle("", isOn: $p.enabled)
                                .labelsHidden()
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(p.name).font(.headline)
                                Text(p.host.isEmpty ? "未填网关域名" : p.display)
                                    .font(.caption)
                                    .foregroundStyle(p.host.isEmpty ? .orange : .secondary)
                                Text(p.sessionTemplate)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("编辑") { editing = p }
                                .buttonStyle(.bordered)
                        }
                    }
                    .onDelete { idx in
                        store.state.proxies.remove(atOffsets: idx)
                    }

                    Button {
                        editing = ResidentialProxy(name: "住宅\(store.state.proxies.count + 1)",
                                                   host: "", port: 8000,
                                                   username: "", password: "")
                    } label: {
                        Label("添加线路", systemImage: "plus.circle")
                    }
                } header: {
                    Text("住宅线路池")
                }

                Section {
                    TextField("目标 URL", text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button {
                        store.grab(urlText)
                    } label: {
                        Label("通过住宅取一次", systemImage: "arrow.down.circle")
                    }
                    Button {
                        showConfig = true
                    } label: {
                        Label("导出 FlClash 链式配置", systemImage: "doc.on.doc")
                    }
                } header: {
                    Text("调试")
                }

                Section {
                    if store.logs.isEmpty {
                        Text("暂无日志").foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(store.logs.enumerated()), id: \.offset) { _, l in
                            Text(l)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                } header: {
                    HStack {
                        Text("日志")
                        Spacer()
                        Button("清空") { store.logs.removeAll() }
                            .font(.caption)
                    }
                }
            }
            .navigationTitle("住宅IP切换器")
            .sheet(item: $editing) { p in
                ProxyEditor(proxy: p) { saved in
                    if let i = store.state.proxies.firstIndex(where: { $0.id == saved.id }) {
                        store.state.proxies[i] = saved
                    } else {
                        store.state.proxies.append(saved)
                    }
                    store.log("已保存线路 \(saved.name)")
                }
            }
            .sheet(isPresented: $showConfig) {
                ConfigSheet(text: store.clashConfig())
            }
        }
        .navigationViewStyle(.stack)
    }

    @ViewBuilder
    private func row(_ title: String, _ value: String, mono: Bool) -> some View {
        HStack(alignment: .top) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .font(mono ? .system(.body, design: .monospaced) : .footnote)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}

// MARK: - 编辑线路

struct ProxyEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ResidentialProxy
    private let original: ResidentialProxy
    private let onSave: (ResidentialProxy) -> Void

    init(proxy: ResidentialProxy, onSave: @escaping (ResidentialProxy) -> Void) {
        _draft = State(initialValue: proxy)
        self.original = proxy
        self.onSave = onSave
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("名称", text: $draft.name)
                    TextField("网关域名", text: $draft.host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("端口", value: $draft.port, format: .number)
                        .keyboardType(.numberPad)
                    Picker("协议", selection: $draft.scheme) {
                        ForEach(ResidentialProxy.Scheme.allCases) { s in
                            Text(s.label).tag(s)
                        }
                    }
                } header: {
                    Text("网关")
                }

                Section {
                    TextField("用户名", text: $draft.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("密码", text: $draft.password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("认证")
                }

                Section {
                    TextField("会话模板", text: $draft.sessionTemplate)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text("实际发送：" + previewUser)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("会话模板")
                } footer: {
                    Text("常见写法：{user}-session-{session}（Bright Data）｜{user}-sessid-{session}（Oxylabs）｜{user}_session-{session}（IPRoyal）｜{user}-session-{session}（711proxy）")
                }
            }
            .navigationTitle("住宅线路")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(draft)
                        dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var previewUser: String {
        guard !draft.sessionTemplate.isEmpty else { return draft.username }
        return draft.sessionTemplate
            .replacingOccurrences(of: "{user}", with: draft.username)
            .replacingOccurrences(of: "{session}", with: "r10a2f7c91")
    }
}

// MARK: - 配置预览

struct ConfigSheet: View {
    @Environment(\.dismiss) private var dismiss
    let text: String

    var body: some View {
        NavigationView {
            ScrollView {
                Text(text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("FlClash 配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("复制") {
                        UIPasteboard.general.string = text
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
