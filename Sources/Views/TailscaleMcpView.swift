import SwiftUI
import UIKit

// MARK: - Tailscale Mesh Configuration & Live Peer View

struct TailscaleConfigView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var newInboundPort: String = ""
    @State private var isPingingPeer: String?

    private var candidateDialerGroups: [String] {
        var names: [String] = []
        if let pg = store.proxyGroups {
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

    private var resolvedLoginURL: URL? {
        if let raw = store.tailscaleStatus?.login.url ?? store.runtimeSnapshot?.tailscaleBrief?.loginURL,
           !raw.isEmpty {
            return URL(string: raw)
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
                        Task { await store.hotReloadTunnelIfConnected() }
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
                    TextField("Peer 名称或 IP", text: $store.tailscaleSettings.exitNode)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                LabeledContent("前置拨号代理（可选）") {
                    HStack(spacing: 8) {
                        TextField("如 Proxy（直连留空）", text: $store.tailscaleSettings.dialerProxy)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        Menu {
                            Button {
                                Task { await store.applyTailscaleDialerProxy("") }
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
                                    Task { await store.applyTailscaleDialerProxy(groupName) }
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
                        }
                        .accessibilityLabel("快速选择前置拨号代理")
                    }
                }

                Button("保存并应用 Tailscale 配置") {
                    Task {
                        await store.hotReloadTunnelIfConnected()
                        await store.refreshTailscaleStatus()
                        store.showBanner("Tailscale 配置已更新")
                    }
                }
                .fontWeight(.semibold)
            } header: {
                Text("Mesh 节点设置")
            } footer: {
                Text("Concord 按需动态加载签名后的 ConcordTsnet 框架（未开启时 0 内存占用，开启后自动限制 Go 堆上限并直接路由 100.64.0.0/10 与 MagicDNS）。")
            }

            if store.isConnected && store.tailscaleSettings.enabled {
                Section("实时节点状态") {
                    if let st = store.tailscaleStatus {
                        LabeledContent("运行状态", value: st.state.uppercased())
                        if !st.name.isEmpty {
                            LabeledContent("Tailnet", value: st.name)
                        }
                        if let own = st.own, !own.addrs.isEmpty {
                            ForEach(own.addrs, id: \.self) { ip in
                                Button {
                                    UIPasteboard.general.string = ip
                                    store.showBanner("已复制本机 Tailnet IP: \(ip)")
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

                        if st.state == "needsLogin" || st.own == nil {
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
                                    Task { await store.startTailscaleInteractiveLogin(forceNewLink: true) }
                                } label: {
                                    Label("链接已过期？重新生成授权链接", systemImage: "arrow.clockwise")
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
                                    Task { await store.startTailscaleInteractiveLogin(forceNewLink: false) }
                                } label: {
                                    Label("申请并打开 Tailscale 网页授权登录", systemImage: "safari.fill")
                                        .fontWeight(.semibold)
                                }

                                if store.tailscaleSettings.dialerProxy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    let defaultProxy = store.primaryVisibleGroup?.name ?? candidateDialerGroups.first ?? "Proxy"
                                    Button {
                                        Task {
                                            await store.applyTailscaleDialerProxy(defaultProxy)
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
                                Task { await store.logoutTailscale() }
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

                if let peers = store.tailscaleStatus?.peers, !peers.isEmpty {
                    Section("Tailnet 设备 (\(peers.filter(\.online).count) 在线 / 共 \(peers.count))") {
                        ForEach(peers) { peer in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Circle()
                                        .fill(peer.online ? Color.green : Color.secondary.opacity(0.4))
                                        .frame(width: 8, height: 8)
                                    Text(peer.name.isEmpty ? peer.dnsName : peer.name)
                                        .font(.subheadline.weight(.semibold))
                                    if !peer.os.isEmpty {
                                        Text(peer.os)
                                            .font(.caption2)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Color(.tertiarySystemFill), in: Capsule())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if let ip = peer.primaryIPv4 {
                                        Button {
                                            Task {
                                                isPingingPeer = ip
                                                defer { isPingingPeer = nil }
                                                await store.pingTailscalePeer(address: ip)
                                            }
                                        } label: {
                                            if isPingingPeer == ip {
                                                ProgressView().controlSize(.mini)
                                            } else {
                                                Text("Ping")
                                                    .font(.caption.weight(.semibold))
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                    }
                                }

                                if let ip = peer.primaryIPv4 {
                                    HStack {
                                        Text(ip)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                        Spacer()
                                        if let ping = store.peerPingResults[ip] {
                                            Text("\(ping.latencyMsString) · \(ping.path.uppercased()) (\(ping.via))")
                                                .font(.caption2.monospacedDigit().weight(.medium))
                                                .foregroundStyle(ping.path == "direct" ? .green : .orange)
                                        }
                                    }
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
            }

            Section {
                HStack {
                    TextField("新增允许 Tailnet 访问的本机 TCP 端口", text: $newInboundPort)
                        .keyboardType(.numberPad)
                    Button("添加") {
                        if let port = Int(newInboundPort.trimmingCharacters(in: .whitespaces)),
                           (2...65535).contains(port),
                           !store.tailscaleSettings.extraInboundTCPPorts.contains(port) {
                            store.tailscaleSettings.extraInboundTCPPorts.append(port)
                            newInboundPort = ""
                            Task { await store.hotReloadTunnelIfConnected() }
                        }
                    }
                    .disabled(Int(newInboundPort.trimmingCharacters(in: .whitespaces)) == nil)
                }

                if store.mcpSettings.enabled && store.mcpSettings.allowPeerAccess && store.mcpSettings.exposeToTailnet {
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
                    Task { await store.hotReloadTunnelIfConnected() }
                }
            } header: {
                Text("Tailnet 入站端口映射 (tailscaleInbound)")
            } footer: {
                Text("放行后，同一 Tailnet 下的远端网关或桌面设备可直接通过这台 iPhone 的 100.x.y.z 地址访问对应端口。")
            }

            Section {
                Button {
                    store.navigateToMore(.mcp)
                } label: {
                    Label("前往 AI 集成配置 MCP 服务器 (:\(store.mcpSettings.port)/v1/mcp)", systemImage: "sparkles.rectangle.stack.fill")
                }
            }
        }
        .navigationTitle("Tailscale 组网")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if store.isConnected && store.tailscaleSettings.enabled {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await store.refreshTailscaleStatus() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新 Tailscale 状态")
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
}

// MARK: - Surge 6.11 "AI 集成" (HTTP API & MCP Server Configuration View)

struct McpServerConfigView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var portText: String = ""
    @State private var showToolsSheet = false

    private var candidateDialerGroups: [String] {
        var names: [String] = []
        if let pg = store.proxyGroups {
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

    private var resolvedLoginURL: URL? {
        if let raw = store.tailscaleStatus?.login.url ?? store.runtimeSnapshot?.tailscaleBrief?.loginURL,
           !raw.isEmpty {
            return URL(string: raw)
        }
        return nil
    }

    var body: some View {
        Form {
            Section {
                Toggle("MCP 服务器", isOn: Binding(
                    get: { store.mcpSettings.enabled },
                    set: { val in
                        store.mcpSettings.enabled = val
                        Task { await store.hotReloadTunnelIfConnected() }
                    }
                ))

                LabeledContent("访问端口") {
                    TextField("6171", text: $portText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .font(.subheadline.monospacedDigit())
                        .onSubmit { commitPort() }
                }

                Toggle("允许 Wi-Fi 与外部网络访问 (allow-peer-access)", isOn: Binding(
                    get: { store.mcpSettings.allowPeerAccess },
                    set: { val in
                        store.mcpSettings.allowPeerAccess = val
                        commitPort()
                    }
                ))

                if store.mcpSettings.allowPeerAccess {
                    Toggle("自动通过 Tailscale 暴露此端口", isOn: Binding(
                        get: { store.mcpSettings.exposeToTailnet },
                        set: { val in
                            store.mcpSettings.exposeToTailnet = val
                            Task { await store.hotReloadTunnelIfConnected() }
                        }
                    ))
                }
            } header: {
                Text("HTTP API & MCP 服务器")
            } footer: {
                Text("允许 Claude Code、Codex 等 AI 智能体通过 Model Context Protocol 查看和控制 Concord。端点为端口上的 /v1/mcp（默认 6171），兼容 2025-11-25 / 2025-06-18 / 2025-03-26 Streamable HTTP 协议，常驻于后台 PacketTunnel 扩展。")
            }

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("访问密码 / X-Key（放在 X-Key 请求头或 Authorization: Bearer <密钥> 发送，留空免密）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("可选访问密钥", text: $store.mcpSettings.apiKey)
                        .font(.footnote.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Button {
                    commitPort()
                    store.showBanner("MCP 服务器设置已生效")
                } label: {
                    Label("保存并应用", systemImage: "checkmark.circle.fill")
                        .fontWeight(.semibold)
                }

                Button {
                    store.generateRandomMcpApiKey()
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
                    UIPasteboard.general.string = store.buildClaudeCodeMcpCommand()
                    store.showBanner("已复制 Claude Code 命令")
                } label: {
                    Label("复制 Claude Code 命令", systemImage: "terminal.fill")
                        .fontWeight(.medium)
                }

                Button {
                    UIPasteboard.general.string = store.buildCodexMcpToml()
                    store.showBanner("已复制 Codex 配置")
                } label: {
                    Label("复制 Codex 配置 (TOML)", systemImage: "curlybraces")
                        .fontWeight(.medium)
                }

                Button {
                    UIPasteboard.general.string = store.buildMcpClientConfigJSON()
                    store.showBanner("已复制通用 MCP JSON 配置")
                } label: {
                    Label("复制通用客户端 JSON 配置 (Hermes / Cursor)", systemImage: "doc.on.doc.fill")
                }

                Button {
                    showToolsSheet = true
                } label: {
                    Label("查看内置的 28 个 Concord MCP 工具清单", systemImage: "wrench.and.screwdriver")
                }
            } header: {
                Text("AI 客户端一键接入")
            } footer: {
                Text("复制可直接用于 Claude Code、Codex 或其他 MCP 客户端的配置。配置中包含访问密钥，拥有控制 Concord 的完整权限。")
            }
        }
        .navigationTitle("AI 集成")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            portText = String(store.mcpSettings.port)
        }
        .sheet(isPresented: $showToolsSheet) {
            mcpToolsListSheet
        }
    }

    private func commitPort() {
        if let parsed = UInt16(portText.trimmingCharacters(in: .whitespaces)), parsed > 1024 {
            store.mcpSettings.port = parsed
        } else {
            portText = String(store.mcpSettings.port)
        }
        Task { await store.hotReloadTunnelIfConnected() }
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
            ("concord_test_group_delays", "并发测试指定策略组（或全部可见策略组）下所有节点的延迟"),
            ("concord_list_providers", "列出外部 Proxy Providers"),
            ("concord_update_provider", "远程拉取并热更新指定 Proxy Provider"),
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
            ("concord_mitm_fetch_modules", "重新拉取模块引用的远程 JS 脚本资源"),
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
