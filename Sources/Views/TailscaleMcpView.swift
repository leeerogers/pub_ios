import SwiftUI
import UIKit

// MARK: - Tailscale Mesh Configuration & Live Peer View

struct TailscaleConfigView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var newInboundPort: String = ""
    @State private var pingingPeers: Set<String> = []
    @State private var lastCommittedSettings: ManagedTailscaleSettings?
    @State private var didInitSnapshot = false

    private var hasUnsavedChanges: Bool {
        guard didInitSnapshot, let lastCommittedSettings else { return false }
        return store.tailscaleSettings != lastCommittedSettings
    }

    private var candidateDialerGroups: [String] {
        var names: [String] = []
        if let pg = store.isConnected ? store.proxyGroups : store.offlinePreviewGroups {
            for name in pg.order where !names.contains(name) && name.uppercased() != "TAILSCALE" {
                names.append(name)
            }
            for g in pg.groups where !names.contains(g.name) && g.name.uppercased() != "TAILSCALE" {
                names.append(g.name)
            }
        }
        if names.isEmpty {
            names.append("Proxy")
        }
        return names
    }

    private var exitOptionPeers: [ConcordMeshPeer] {
        (store.tailscaleStatus?.peers ?? []).filter(\.exitOption)
    }

    private var sortedPeers: [ConcordMeshPeer] {
        (store.tailscaleStatus?.peers ?? []).sorted { lhs, rhs in
            if lhs.online != rhs.online {
                return lhs.online && !rhs.online
            }
            let lName = lhs.name.isEmpty ? lhs.dnsName : lhs.name
            let rName = rhs.name.isEmpty ? rhs.dnsName : rhs.name
            return lName.localizedCaseInsensitiveCompare(rName) == .orderedAscending
        }
    }

    private var resolvedLoginURL: URL? {
        if let raw = store.tailscaleStatus?.login.url ?? store.runtimeSnapshot?.tailscaleBrief?.loginURL,
           !raw.isEmpty,
           let url = URL(string: raw),
           let scheme = url.scheme?.lowercased(),
           scheme == "https" || scheme == "http" {
            return url
        }
        return nil
    }

    var body: some View {
        Form {
            Section {
                Toggle("启用内置 Tailscale 节点", isOn: Binding(
                    get: { store.tailscaleSettings.enabled },
                    set: { val in
                        store.tailscaleSettings.enabled = val
                        Task { await commitTailscaleChanges(silent: true) }
                    }
                ))

                LabeledContent("设备主机名") {
                    TextField("concord-iphone", text: $store.tailscaleSettings.hostname)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Auth Key / Pre-Auth Key（留空可用网页交互登录）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    SecureField("tskey-auth-...", text: $store.tailscaleSettings.authKey)
                        .font(.footnote.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("控制端 URL（留空使用官方 Tailscale，自建 Headscale 请填完整 URL）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("https://controlplane.tailscale.com", text: $store.tailscaleSettings.controlURL)
                        .font(.footnote.monospaced())
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Toggle("接受子网路由 (Accept Routes)", isOn: $store.tailscaleSettings.acceptRoutes)
                Toggle("临时节点 (Ephemeral)", isOn: $store.tailscaleSettings.ephemeral)

                LabeledContent("Exit Node（可选）") {
                    HStack(spacing: 10) {
                        TextField("Peer 名称或 IP", text: $store.tailscaleSettings.exitNode)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        if !exitOptionPeers.isEmpty || !store.tailscaleSettings.exitNode.isEmpty {
                            Menu {
                                Button("不使用 Exit Node") {
                                    store.tailscaleSettings.exitNode = ""
                                    Task { await commitTailscaleChanges(silent: false) }
                                }
                                if !exitOptionPeers.isEmpty {
                                    Divider()
                                    ForEach(exitOptionPeers) { peer in
                                        let label = peer.name.isEmpty ? (peer.primaryAddress ?? peer.dnsName) : peer.name
                                        Button {
                                            store.tailscaleSettings.exitNode = peer.primaryIPv4 ?? label
                                            Task { await commitTailscaleChanges(silent: false) }
                                        } label: {
                                            Text("\(label)\(peer.online ? " (在线)" : " (离线)")")
                                        }
                                    }
                                }
                            } label: {
                                Image(systemName: "chevron.up.chevron.down.circle.fill")
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 30, height: 30)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("选择 Exit Node")
                        }
                    }
                }

                if !store.tailscaleSettings.exitNode.trimmingCharacters(in: .whitespaces).isEmpty {
                    Toggle("使用 Exit Node 时允许局域网直通", isOn: $store.tailscaleSettings.exitNodeAllowLANAccess)
                }

                LabeledContent("前置拨号代理（可选）") {
                    HStack(spacing: 10) {
                        TextField("如 Proxy（直连留空）", text: $store.tailscaleSettings.dialerProxy)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        Menu {
                            Button {
                                Task {
                                    await store.applyTailscaleDialerProxy("")
                                    lastCommittedSettings = store.tailscaleSettings
                                }
                            } label: {
                                HStack {
                                    Text("直连（不走代理）")
                                    if store.tailscaleSettings.dialerProxy.isEmpty {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }

                            Divider()

                            ForEach(candidateDialerGroups, id: \.self) { groupName in
                                Button {
                                    Task {
                                        await store.applyTailscaleDialerProxy(groupName)
                                        lastCommittedSettings = store.tailscaleSettings
                                    }
                                } label: {
                                    HStack {
                                        Text("走策略组：\(groupName)")
                                        if store.tailscaleSettings.dialerProxy == groupName {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "chevron.up.chevron.down.circle.fill")
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 30, height: 30)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("快速选择前置拨号代理")
                    }
                }

                Button {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    Task { await commitTailscaleChanges(silent: false) }
                } label: {
                    Label(
                        hasUnsavedChanges ? "保存并应用 Tailscale 配置（有未保存修改）" : "保存并应用 Tailscale 配置",
                        systemImage: "checkmark.circle.fill"
                    )
                    .fontWeight(.semibold)
                }
            } header: {
                Text("Mesh 节点设置")
            } footer: {
                Text("Concord 按需动态加载签名后的 ConcordTsnet 框架（未开启时 0 内存占用，开启后自动限制 Go 堆上限并直接路由 100.64.0.0/10 与 MagicDNS）。离开此页时未保存修改也会自动生效。")
            }

            if store.isConnected && store.tailscaleSettings.enabled {
                Section("实时节点状态") {
                    if let st = store.tailscaleStatus {
                        LabeledContent("运行状态", value: st.state.uppercased())
                        if !st.name.isEmpty {
                            LabeledContent("Tailnet", value: st.name)
                        }
                        if !st.exitNode.isEmpty {
                            LabeledContent("当前 Exit Node", value: st.exitNode)
                        }
                        if let own = st.own, !own.addrs.isEmpty {
                            ForEach(own.addrs, id: \.self) { ip in
                                Button {
                                    UIPasteboard.general.string = ip
                                    store.showBanner("已复制本机 Tailnet 地址: \(ip)")
                                } label: {
                                    HStack {
                                        Text("本机地址")
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Text(ip)
                                            .font(.subheadline.monospaced())
                                        Image(systemName: "doc.on.doc")
                                            .font(.caption)
                                    }
                                }
                            }
                        }
                        if let err = st.error, !err.isEmpty {
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                        if let loginErr = st.login.error, !loginErr.isEmpty {
                            Text("授权服务提示：\(loginErr)")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        if st.state == "needsApproval" {
                            Label("设备已完成登录，正在等待 Tailnet 管理员在控制台批准此设备。", systemImage: "hourglass.badge.plus")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        } else if st.state == "starting" && st.login.state != "ready" && st.login.url == nil {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("Tailscale 节点正在初始化并连接控制服务器…")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        } else if st.state == "needsLogin" || st.own == nil {
                            if let authURL = resolvedLoginURL {
                                Link(destination: authURL) {
                                    HStack {
                                        Label("打开 Safari 进行 Tailscale 网页授权登录", systemImage: "safari.fill")
                                            .fontWeight(.semibold)
                                        Spacer()
                                        Image(systemName: "arrow.up.right")
                                            .font(.caption.weight(.bold))
                                    }
                                }

                                Button {
                                    UIPasteboard.general.string = authURL.absoluteString
                                    store.showBanner("已复制 Tailscale 授权链接，可粘贴到任意浏览器打开")
                                } label: {
                                    HStack {
                                        Label("复制授权链接", systemImage: "doc.on.doc")
                                        Spacer()
                                        Text(authURL.host ?? "login.tailscale.com")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                }

                                Button {
                                    Task {
                                        if hasUnsavedChanges {
                                            await commitTailscaleChanges(silent: true)
                                        }
                                        await store.startTailscaleInteractiveLogin(forceNewLink: true)
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        if store.isRequestingTailscaleLogin {
                                            ProgressView().controlSize(.mini)
                                            Text("正在向控制端申请全新授权链接…")
                                        } else {
                                            Label("链接已过期？重新生成授权链接", systemImage: "arrow.clockwise")
                                        }
                                    }
                                    .font(.footnote)
                                }
                                .disabled(store.isRequestingTailscaleLogin)
                            } else if st.login.state == "fetching" || store.isRequestingTailscaleLogin {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 10) {
                                        ProgressView()
                                        Text("正在连接 Tailscale 控制服务器获取授权链接…")
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                    }

                                    if store.tailscaleSettings.dialerProxy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        let defaultProxy = store.primaryVisibleGroup?.name ?? candidateDialerGroups.first ?? "Proxy"
                                        Button {
                                            Task {
                                                await store.applyTailscaleDialerProxy(defaultProxy)
                                                lastCommittedSettings = store.tailscaleSettings
                                            }
                                        } label: {
                                            Label("直连获取较慢？一键改走「\(defaultProxy)」代理连接控制端", systemImage: "bolt.horizontal.circle.fill")
                                                .font(.footnote.weight(.medium))
                                        }
                                    }
                                }
                                .padding(.vertical, 2)
                            } else {
                                Button {
                                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                                    Task {
                                        if hasUnsavedChanges {
                                            await commitTailscaleChanges(silent: true)
                                        }
                                        await store.startTailscaleInteractiveLogin(forceNewLink: false)
                                    }
                                } label: {
                                    Label("申请并打开 Tailscale 网页授权登录", systemImage: "safari.fill")
                                        .fontWeight(.semibold)
                                }

                                if store.tailscaleSettings.dialerProxy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    let defaultProxy = store.primaryVisibleGroup?.name ?? candidateDialerGroups.first ?? "Proxy"
                                    Button {
                                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                                        Task {
                                            store.tailscaleSettings.dialerProxy = defaultProxy
                                            await commitTailscaleChanges(silent: true)
                                            await store.startTailscaleInteractiveLogin(forceNewLink: false)
                                        }
                                    } label: {
                                        Label("通过「\(defaultProxy)」代理加速申请授权链接", systemImage: "bolt.horizontal.circle.fill")
                                            .font(.footnote)
                                    }
                                }
                            }
                        } else {
                            Button(role: .destructive) {
                                Task {
                                    await store.logoutTailscale()
                                    lastCommittedSettings = store.tailscaleSettings
                                }
                            } label: {
                                Label("登出当前 Tailscale 设备", systemImage: "rectangle.portrait.and.arrow.right")
                            }
                        }
                    } else {
                        HStack {
                            ProgressView()
                            Text("正在读取 Tailscale 状态…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !sortedPeers.isEmpty {
                    Section("Tailnet 设备 (\(sortedPeers.filter(\.online).count) 在线 / 共 \(sortedPeers.count))") {
                        ForEach(sortedPeers) { peer in
                            let peerAddr = peer.primaryAddress
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(peer.online ? Color.green : Color.secondary.opacity(0.4))
                                        .frame(width: 8, height: 8)
                                    Text(peer.name.isEmpty ? peer.dnsName : peer.name)
                                        .font(.subheadline.weight(.semibold))
                                    Text(peer.online ? "在线" : "离线")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(peer.online ? .green : .secondary)
                                    if !peer.os.isEmpty {
                                        Text(peer.os)
                                            .font(.caption2)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Color(.tertiarySystemFill), in: Capsule())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if let ip = peerAddr {
                                        Button {
                                            Task {
                                                pingingPeers.insert(ip)
                                                defer { pingingPeers.remove(ip) }
                                                await store.pingTailscalePeer(address: ip)
                                            }
                                        } label: {
                                            if pingingPeers.contains(ip) {
                                                ProgressView().controlSize(.mini)
                                            } else {
                                                Text("Ping")
                                                    .font(.caption.weight(.semibold))
                                                    .padding(.horizontal, 10)
                                                    .padding(.vertical, 5)
                                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                                            }
                                        }
                                        .buttonStyle(.borderless)
                                    }
                                }

                                if let ip = peerAddr {
                                    HStack {
                                        Text(ip)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                        Spacer()
                                        if let ping = store.peerPingResults[ip] {
                                            let viaSuffix = ping.via.isEmpty ? "" : " (\(ping.via))"
                                            Text("\(ping.latencyMsString) · \(ping.path.uppercased())\(viaSuffix)")
                                                .font(.caption2.monospacedDigit().weight(.medium))
                                                .foregroundStyle(ping.path == "direct" ? .green : .orange)
                                        }
                                    }
                                }
                            }
                            .padding(.vertical, 3)
                            .accessibilityValue(peer.online ? "在线" : "离线")
                        }
                    }
                }
            }

            Section {
                HStack {
                    TextField("允许访问的本机 TCP 端口 (1024-65535)", text: $newInboundPort)
                        .keyboardType(.numberPad)
                    Button("添加") {
                        addInboundTCPPort()
                    }
                    .buttonStyle(.borderless)
                    .fontWeight(.semibold)
                    .disabled(newInboundPort.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                if store.mcpSettings.enabled && store.mcpSettings.allowPeerAccess
                    && !store.mcpSettings.apiKey.trimmingCharacters(in: .whitespaces).isEmpty
                    && store.mcpSettings.exposeToTailnet {
                    HStack {
                        Label("MCP 服务端口 \(store.mcpSettings.port)", systemImage: "checkmark.shield.fill")
                            .font(.subheadline)
                            .foregroundStyle(.teal)
                        Spacer()
                        Text("自动放行")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                ForEach(store.tailscaleSettings.extraInboundTCPPorts, id: \.self) { port in
                    Text("TCP :\(port)")
                        .font(.subheadline.monospaced())
                }
                .onDelete { offsets in
                    store.tailscaleSettings.extraInboundTCPPorts.remove(atOffsets: offsets)
                    Task { await commitTailscaleChanges(silent: true) }
                }
            } header: {
                Text("Tailnet 入站端口映射 (tailscaleInbound)")
            } footer: {
                Text("放行 1024–65535 范围内的非特权端口后，同一 Tailnet 下的远端设备可直接通过本机 100.x.y.z 地址访问。")
            }

            Section {
                Button {
                    store.navigateToMcpInCurrentContext()
                } label: {
                    Label("前往 AI 集成配置 MCP 服务器 (:\(store.mcpSettings.port)/v1/mcp)", systemImage: "sparkles.rectangle.stack.fill")
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Tailscale 组网")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 12) {
                    if hasUnsavedChanges {
                        Button("保存") {
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                            Task { await commitTailscaleChanges(silent: false) }
                        }
                        .fontWeight(.bold)
                    }
                    if store.isConnected && store.tailscaleSettings.enabled {
                        Button {
                            Task { await store.refreshTailscaleStatus() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .accessibilityLabel("刷新 Tailscale 状态")
                    }
                }
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
            }
        }
        .onAppear {
            if !didInitSnapshot {
                lastCommittedSettings = store.tailscaleSettings
                didInitSnapshot = true
            }
        }
        .onDisappear {
            if hasUnsavedChanges {
                Task {
                    await store.hotReloadTunnelIfConnected()
                }
            }
        }
        .task {
            while !Task.isCancelled {
                if store.isConnected && store.tailscaleSettings.enabled {
                    await store.refreshTailscaleStatus()
                }
                let isSettledRunning = (store.tailscaleStatus?.state == "running" && store.tailscaleStatus?.own != nil)
                let intervalNs: UInt64 = isSettledRunning ? 4_000_000_000 : 1_200_000_000
                try? await Task.sleep(nanoseconds: intervalNs)
            }
        }
    }

    private func addInboundTCPPort() {
        let raw = newInboundPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = Int(raw), (1024...65535).contains(port) else {
            store.errorMessage = "请输入 1024 ~ 65535 之间的合法非特权 TCP 端口号"
            return
        }
        if store.tailscaleSettings.extraInboundTCPPorts.contains(port) {
            newInboundPort = ""
            store.showBanner("TCP :\(port) 已在放行列表中")
            return
        }
        store.tailscaleSettings.extraInboundTCPPorts.append(port)
        store.tailscaleSettings.extraInboundTCPPorts.sort()
        newInboundPort = ""
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        Task { await commitTailscaleChanges(silent: false) }
    }

    private func commitTailscaleChanges(silent: Bool) async {
        let cleanHost = store.tailscaleSettings.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanExit = store.tailscaleSettings.exitNode.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanExit.isEmpty && cleanExit.lowercased() == cleanHost.lowercased() {
            store.tailscaleSettings.exitNode = ""
            store.errorMessage = "Exit Node 不能填写本机自身主机名"
            return
        }
        lastCommittedSettings = store.tailscaleSettings
        await store.hotReloadTunnelIfConnected()
        if store.isConnected && store.tailscaleSettings.enabled {
            await store.refreshTailscaleStatus()
        }
        if !silent {
            store.showBanner(store.isConnected ? "Tailscale 配置已保存并生效" : "Tailscale 配置已保存")
        }
    }
}

// MARK: - "AI 集成" (HTTP API & MCP Server Configuration View)

struct McpServerConfigView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var portText: String = ""
    @State private var showApiKeyPlaintext: Bool = false
    @State private var showToolsSheet = false
    @State private var lastCommittedMcp: ManagedMcpSettings?
    @State private var didInitSnapshot = false

    private var parsedValidPort: UInt16? {
        let trimmed = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let val = UInt16(trimmed), (1024...65535).contains(Int(val)) else {
            return nil
        }
        return val
    }

    private var isPortInputInvalid: Bool {
        !portText.isEmpty && parsedValidPort == nil
    }

    private var hasUnsavedChanges: Bool {
        guard didInitSnapshot, let lastCommittedMcp else { return false }
        let candidatePort = parsedValidPort ?? store.mcpSettings.port
        var current = store.mcpSettings
        current.port = candidatePort
        return current != lastCommittedMcp
    }

    var body: some View {
        Form {
            Section {
                Toggle("MCP 服务器", isOn: Binding(
                    get: { store.mcpSettings.enabled },
                    set: { val in
                        store.mcpSettings.enabled = val
                        _ = commitMcpSettings(showToast: false)
                    }
                ))

                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("访问端口 (1024-65535)") {
                        TextField("6171", text: $portText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(isPortInputInvalid ? .red : .primary)
                            .onChange(of: portText) { _, _ in
                                if let valid = parsedValidPort {
                                    store.mcpSettings.port = valid
                                }
                            }
                    }
                    if isPortInputInvalid {
                        Text("端口需在 1024 ~ 65535 之间（iOS 扩展不允许绑定 <1024 的特权端口）")
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                }

                Toggle("允许 Wi-Fi 与外部网络访问 (allow-peer-access)", isOn: Binding(
                    get: { store.mcpSettings.allowPeerAccess },
                    set: { val in
                        store.mcpSettings.allowPeerAccess = val
                        if val && store.mcpSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            _ = store.generateRandomMcpApiKey(autoReload: false)
                            showApiKeyPlaintext = true
                            _ = commitMcpSettings(showToast: false)
                            store.showBanner("已自动生成访问密钥以保护局域网/Tailnet 开放端口")
                        } else {
                            _ = commitMcpSettings(showToast: false)
                        }
                    }
                ))

                if store.mcpSettings.allowPeerAccess {
                    Toggle("自动通过 Tailscale 暴露此端口", isOn: Binding(
                        get: { store.mcpSettings.exposeToTailnet },
                        set: { val in
                            store.mcpSettings.exposeToTailnet = val
                            _ = commitMcpSettings(showToast: false)
                        }
                    ))
                }
            } header: {
                Text("HTTP API & MCP 服务器")
            } footer: {
                Text("允许 Claude Code、Codex 等 AI 智能体通过 Model Context Protocol 查看和控制 Concord。端点为 /v1/mcp（默认端口 6171），兼容 2025-11-25 / 2025-06-18 Streamable HTTP 协议，常驻于后台隧道扩展。")
            }

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("访问密钥 / X-Key（通过 Authorization: Bearer <密钥> 或 X-Key 请求头发送；开启外部访问时必填）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Group {
                            if showApiKeyPlaintext {
                                TextField("留空仅允许本机非浏览器访问", text: $store.mcpSettings.apiKey)
                            } else {
                                SecureField("留空仅允许本机非浏览器访问", text: $store.mcpSettings.apiKey)
                            }
                        }
                        .font(.footnote.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                        Button {
                            showApiKeyPlaintext.toggle()
                        } label: {
                            Image(systemName: showApiKeyPlaintext ? "eye.slash.fill" : "eye.fill")
                                .foregroundStyle(.secondary)
                                .frame(width: 30, height: 30)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(showApiKeyPlaintext ? "隐藏密钥" : "显示密钥")
                    }
                }

                Button {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    _ = commitMcpSettings(showToast: true)
                } label: {
                    Label(
                        hasUnsavedChanges ? "保存并应用（有未保存修改）" : "保存并应用",
                        systemImage: "checkmark.circle.fill"
                    )
                    .fontWeight(.semibold)
                }
                .disabled(isPortInputInvalid)

                Button {
                    _ = store.generateRandomMcpApiKey(autoReload: false)
                    showApiKeyPlaintext = true
                    _ = commitMcpSettings(showToast: false)
                    store.showBanner("已生成并应用新的访问密钥")
                } label: {
                    Label("随机生成新密钥", systemImage: "key.radiowaves.forward.fill")
                }
            } header: {
                Text("鉴权安全")
            }

            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("当前 MCP 端点")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(store.mcpEndpointURLString)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                }

                if store.isConnected {
                    LabeledContent("扩展监听状态", value: store.runtimeSnapshot?.mcpListeningEndpoint != nil ? "运行中" : "已停止")
                    LabeledContent("累计 MCP 工具调用", value: "\(store.runtimeSnapshot?.mcpCallCount ?? 0) 次")
                        .monospacedDigit()
                }

                Button {
                    guard commitMcpSettings(showToast: false) else { return }
                    UIPasteboard.general.string = store.buildClaudeCodeMcpCommand()
                    store.showBanner("已复制 Claude Code 命令")
                } label: {
                    Label("复制 Claude Code 命令", systemImage: "terminal.fill")
                        .fontWeight(.medium)
                }
                .disabled(isPortInputInvalid)

                Button {
                    guard commitMcpSettings(showToast: false) else { return }
                    UIPasteboard.general.string = store.buildCodexMcpToml()
                    store.showBanner("已复制 Codex 配置")
                } label: {
                    Label("复制 Codex 配置 (TOML)", systemImage: "curlybraces")
                        .fontWeight(.medium)
                }
                .disabled(isPortInputInvalid)

                Button {
                    guard commitMcpSettings(showToast: false) else { return }
                    UIPasteboard.general.string = store.buildMcpClientConfigJSON()
                    store.showBanner("已复制通用 MCP JSON 配置")
                } label: {
                    Label("复制通用客户端 JSON 配置 (Hermes / Cursor)", systemImage: "doc.on.doc.fill")
                }
                .disabled(isPortInputInvalid)

                Button {
                    showToolsSheet = true
                } label: {
                    Label("查看内置的 29 个 Concord MCP 工具清单", systemImage: "wrench.and.screwdriver")
                }
            } header: {
                Text("AI 客户端一键接入")
            } footer: {
                Text("复制可直接用于 Claude Code、Codex 或其他 MCP 客户端的配置。配置中包含访问密钥，拥有控制 Concord 的完整权限。")
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("AI 集成")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if hasUnsavedChanges && !isPortInputInvalid {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        _ = commitMcpSettings(showToast: true)
                    }
                    .fontWeight(.bold)
                }
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    if !isPortInputInvalid && hasUnsavedChanges {
                        _ = commitMcpSettings(showToast: true)
                    }
                }
            }
        }
        .onAppear {
            portText = String(store.mcpSettings.port)
            if !didInitSnapshot {
                lastCommittedMcp = store.mcpSettings
                didInitSnapshot = true
            }
        }
        .onDisappear {
            if !isPortInputInvalid && hasUnsavedChanges {
                _ = commitMcpSettings(showToast: false)
            }
        }
        .sheet(isPresented: $showToolsSheet) {
            mcpToolsListSheet
        }
    }

    @discardableResult
    private func commitMcpSettings(showToast: Bool) -> Bool {
        guard let validPort = parsedValidPort else {
            store.errorMessage = "访问端口无效，请填写 1024 ~ 65535 之间的数字"
            return false
        }
        store.mcpSettings.port = validPort
        if store.mcpSettings.allowPeerAccess && store.mcpSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = store.generateRandomMcpApiKey(autoReload: false)
            showApiKeyPlaintext = true
        }
        lastCommittedMcp = store.mcpSettings
        Task { await store.hotReloadTunnelIfConnected() }
        if showToast {
            store.showBanner(store.isConnected ? "MCP 服务器设置已保存并生效" : "MCP 服务器设置已保存")
        }
        return true
    }

    private var mcpToolsListSheet: some View {
        let tools: [(String, String)] = [
            ("concord_get_status", "读取隧道状态、50MB 内存水位、实时流量、Tailscale IP 与出站模式"),
            ("concord_get_core_stats", "拆解内核各组件内存占用（规则表、DNS、连接、QuickJS、Go 堆）"),
            ("concord_release_memory", "主动释放扩展空闲缓冲池与分配器内存页"),
            ("concord_get_warnings", "读取当前配置的结构化告警"),
            ("concord_get_outbound_mode", "读取当前路由模式与策略组选择映射"),
            ("concord_set_outbound_mode", "无感切换 rule / global / direct 模式"),
            ("concord_list_proxy_groups", "列出全部策略组、候选节点与延迟历史"),
            ("concord_select_proxy", "切换指定策略组的出站节点"),
            ("concord_test_proxy_delay", "对指定节点或策略组执行实时 URL 延迟测速"),
            ("concord_test_group_delays", "限流并发测试指定策略组（或全部可见策略组）下所有节点的延迟"),
            ("concord_list_providers", "列出外部 Proxy / Rule Providers"),
            ("concord_update_provider", "远程拉取并热更新指定外部资源集"),
            ("concord_get_traffic", "查询实时速率与累计流量，支持重置计数"),
            ("concord_list_connections", "查询和过滤当前活动 TCP/UDP 连接及命中规则"),
            ("concord_close_connections", "按 ID 或全量强制断开活动连接"),
            ("concord_list_rules", "检索当前生效的分流规则表（含模块注入规则）"),
            ("concord_dns_query", "通过 Concord 内置 DNS 引擎解析指定域名记录"),
            ("concord_flush_dns", "清空 DNS 缓存与 Fake-IP 池"),
            ("concord_probe_outbound_ip", "探测指定策略出站的公网 IPv4/IPv6、国家地区与 ASN"),
            ("concord_run_diagnostics", "一键执行全面网络诊断（内存、内部 DNS、策略延迟、出口 IP、Tailscale）"),
            ("concord_get_logs", "按级别与关键字过滤读取内核实时日志"),
            ("concord_mitm_status", "查看 MITM CA 根证书与 Surge 模块运行生效状态"),
            ("concord_mitm_fetch_modules", "刷新模块引用的脚本资源"),
            ("concord_mitm_run_script", "手动触发运行模块内的定时、事件或 Panel 面板脚本并返回日志结果"),
            ("concord_mitm_query_captures", "查询拦截的 HTTP/HTTPS 抓包摘要"),
            ("concord_mitm_get_exchange", "查看指定抓包 ID 的完整 Header、改写轨迹与解码 Body"),
            ("concord_export_captures_har", "将已捕获的 HTTP/HTTPS 报文导出为标准 HAR 1.2 JSON"),
            ("concord_tailscale_status", "读取本机 Tailscale 状态、IP 与全部 Tailnet Peers"),
            ("concord_tailscale_ping", "通过 Tailscale Ping 测试到任意 Peer 的直连/DERP 延迟")
        ]

        return NavigationStack {
            List(tools, id: \.0) { item in
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.0)
                        .font(.footnote.monospaced().weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(item.1)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
            .navigationTitle("MCP 工具清单 (\(tools.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { showToolsSheet = false }
                }
            }
        }
    }
}
