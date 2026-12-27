import SwiftUI

/// Surge 6.11 `SGUMoreViewController` ("更多" Tab):
/// Clean, structured settings hub covering Profiles, Warning Messages, AI Integration (MCP),
/// Tailscale Mesh, Modules, MitM CA, Home & Dark Appearance preferences, and Userspace Stack settings.
struct MoreToolboxView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var showCustomizeHome = false

    private var warningCount: Int {
        store.runtimeSnapshot?.warnings.count ?? 0
    }

    var body: some View {
        NavigationStack(path: $store.moreNavigationPath) {
            List {
                Section("配置") {
                    NavigationLink(value: MoreRoute.profiles) {
                        moreRow(
                            title: "配置列表",
                            subtitle: store.activeProfile.name,
                            icon: "doc.text.fill",
                            tint: .blue
                        )
                    }

                    NavigationLink(value: MoreRoute.warnings) {
                        HStack {
                            moreRow(
                                title: "配置告警消息",
                                subtitle: warningCount == 0 ? "当前无配置或兼容告警" : "共 \(warningCount) 条内核提示",
                                icon: "exclamationmark.triangle.fill",
                                tint: warningCount == 0 ? .secondary : .orange
                            )
                            if warningCount > 0 {
                                Spacer()
                                Text("\(warningCount)")
                                    .font(.caption2.monospacedDigit().weight(.bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.orange, in: Capsule())
                            }
                        }
                    }
                }

                Section("AI 集成与远程组网") {
                    NavigationLink(value: MoreRoute.mcp) {
                        let peerNote = store.mcpSettings.allowPeerAccess ? "允许外部与 Tailnet" : "仅本机 127.0.0.1"
                        moreRow(
                            title: "AI 集成 (MCP 服务器 & HTTP API)",
                            subtitle: store.mcpSettings.enabled
                                ? ":\(store.mcpSettings.port)/v1/mcp · \(peerNote)"
                                : "MCP 服务器未开启",
                            icon: "sparkles.rectangle.stack.fill",
                            tint: .purple
                        )
                    }

                    NavigationLink(value: MoreRoute.tailscale) {
                        let ip = store.runtimeSnapshot?.tailscaleBrief?.ipv4
                        moreRow(
                            title: "Tailscale 私有组网",
                            subtitle: store.tailscaleSettings.enabled
                                ? (ip ?? "已开启 (\(store.runtimeSnapshot?.tailscaleBrief?.state ?? "待连接"))")
                                : "未开启 (按需加载 0 内存占用)",
                            icon: "point.3.filled.connected.trianglepath.dotted",
                            tint: .teal
                        )
                    }
                }

                Section("流量修改与扩展") {
                    NavigationLink(value: MoreRoute.modules) {
                        let enabled = store.modules.filter(\.enabled).count
                        moreRow(
                            title: "模块",
                            subtitle: store.modules.isEmpty ? "未安装模块" : "已启用 \(enabled) / 共 \(store.modules.count) 个",
                            icon: "puzzlepiece.extension.fill",
                            tint: .indigo
                        )
                    }

                    NavigationLink(value: MoreRoute.mitm) {
                        moreRow(
                            title: "MitM 与 CA 根证书",
                            subtitle: store.mitmSettings.enableMitm ? "HTTPS 解密已开启" : (store.caCertificate != nil ? "CA 已生成" : "未生成 CA"),
                            icon: "lock.open.rotation",
                            tint: .orange
                        )
                    }

                    NavigationLink(value: MoreRoute.networkStack) {
                        moreRow(
                            title: "用户态 TUN 协议栈与测速设置",
                            subtitle: "\(store.networkOptions.congestionController.uppercased()) · MTU \(store.networkOptions.mtu) · \(store.networkOptions.enableIPv6 ? "IPv6 开启" : "仅 IPv4")",
                            icon: "cpu.fill",
                            tint: .cyan
                        )
                    }
                }

                Section("外观与首页") {
                    Picker(selection: Binding(
                        get: { store.homeSettings.appearanceMode },
                        set: { mode in
                            store.homeSettings.appearanceMode = mode
                            store.saveState()
                        }
                    )) {
                        ForEach(AppAppearanceMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    } label: {
                        moreRow(
                            title: "深色外观",
                            subtitle: store.homeSettings.appearanceMode.title,
                            icon: "circle.lefthalf.filled",
                            tint: .gray
                        )
                    }

                    Button {
                        showCustomizeHome = true
                    } label: {
                        moreRow(
                            title: "Surge 6 首页样式与卡片定制",
                            subtitle: store.homeSettings.switchStyle.title,
                            icon: "house.fill",
                            tint: .blue
                        )
                    }
                    .foregroundStyle(.primary)
                }

                Section("关于") {
                    LabeledContent("客户端版本", value: "v1.2.1")
                    LabeledContent("内核与组网引擎", value: "Concord Rust + Tsnet (arm64)")
                    if store.isConnected, let snap = store.runtimeSnapshot {
                        LabeledContent("扩展 PID 与内存", value: String(format: "PID %d · %.2f MB", snap.pid, snap.memoryFootprintMB))
                            .monospacedDigit()
                    }
                }
            }
            .navigationTitle("更多")
            .navigationDestination(for: MoreRoute.self) { route in
                switch route {
                case .profiles:
                    ProfilesView()
                case .warnings:
                    WarningsMessagesView()
                case .modules:
                    ModulesManagerView()
                case .mitm:
                    MitmConfigView()
                case .tailscale:
                    TailscaleConfigView()
                case .mcp:
                    McpServerConfigView()
                case .networkStack:
                    NetworkStackDiagView()
                case .customizeHome:
                    CustomizeHomeSheet()
                }
            }
            .sheet(isPresented: $showCustomizeHome) {
                CustomizeHomeSheet()
            }
        }
    }

    private func moreRow(title: String, subtitle: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(tint, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

struct WarningsMessagesView: View {
    @EnvironmentObject private var store: ConcordStore

    var body: some View {
        let warnings = store.runtimeSnapshot?.warnings ?? []
        List {
            if warnings.isEmpty {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(store.isConnected ? "当前生效的配置与模块无任何告警消息。" : "启动隧道后将在此展示内核解析出的结构化配置告警。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Section("内核配置告警 (\(warnings.count))") {
                    ForEach(warnings) { warn in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(warn.level.uppercased())
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.orange)
                                if !warn.path.isEmpty {
                                    Text(warn.path)
                                        .font(.caption2.monospaced().weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(warn.message)
                                .font(.footnote)
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("告警消息")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct NetworkStackDiagView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var isProbing = false

    var body: some View {
        Form {
            Section {
                Picker("TCP 拥塞控制算法", selection: Binding(
                    get: { store.networkOptions.congestionController },
                    set: { val in
                        store.networkOptions.congestionController = val
                        store.saveState()
                    }
                )) {
                    Text("BBR").tag("bbr")
                    Text("CUBIC").tag("cubic")
                    Text("Reno").tag("reno")
                }

                Picker("虚拟网卡 MTU", selection: Binding(
                    get: { store.networkOptions.mtu },
                    set: { val in
                        store.networkOptions.mtu = val
                        store.saveState()
                    }
                )) {
                    Text("1360 (兼容 WireGuard/Tailscale 嵌套)").tag(1360)
                    Text("1400 (推荐默认)").tag(1400)
                    Text("1500 (标准以太网)").tag(1500)
                    Text("4064 (高吞吐)").tag(4064)
                }

                Toggle("启用完整 IPv6 支持 (查询 AAAA)", isOn: Binding(
                    get: { store.networkOptions.enableIPv6 },
                    set: { val in
                        store.networkOptions.enableIPv6 = val
                        Task { await store.hotReloadTunnelIfConnected() }
                    }
                ))

                VStack(alignment: .leading, spacing: 4) {
                    Text("策略延迟基准测试 URL")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("https://www.gstatic.com/generate_204", text: Binding(
                        get: { store.networkOptions.delayTestURL },
                        set: { val in
                            store.networkOptions.delayTestURL = val
                            store.saveState()
                        }
                    ))
                    .font(.footnote.monospaced())
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                }
            } header: {
                Text("纯 Rust 用户态网络协议栈")
            } footer: {
                Text("开启 IPv6 后会同时查询域名的 AAAA 记录；若上游 DNS 处理 AAAA 较慢可能略微增加延迟，请按需开启。MTU 与拥塞控制算法在下次重启隧道时注入。")
            }

            if store.isConnected {
                Section("出口 IP 探测与缓存维护") {
                    Button {
                        Task {
                            isProbing = true
                            defer { isProbing = false }
                            await store.probeOutboundIP()
                        }
                    } label: {
                        HStack {
                            Label("探测当前策略公网出口 IP", systemImage: "globe.asia.australia.fill")
                            Spacer()
                            if isProbing {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isProbing)

                    if let ip = store.outboundIpProbe {
                        LabeledContent("出口地址", value: ip.ip)
                            .font(.footnote.monospaced())
                        if let country = ip.country, !country.isEmpty {
                            LabeledContent("地区", value: country)
                        }
                        if let org = ip.org, !org.isEmpty {
                            LabeledContent("ASN / 组织", value: org)
                                .font(.footnote)
                        }
                        LabeledContent("探测耗时", value: "\(ip.delayMs) ms")
                            .monospacedDigit()
                    }

                    Button {
                        Task { await store.flushDNSCache() }
                    } label: {
                        Label("清空 DNS 缓存与 Fake-IP 池", systemImage: "arrow.clockwise.icloud")
                    }
                }
            }
        }
        .navigationTitle("协议栈与测速设置")
        .navigationBarTitleDisplayMode(.inline)
    }
}
