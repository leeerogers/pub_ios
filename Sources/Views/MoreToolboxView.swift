import SwiftUI
import UIKit

/// More Tab (`更多`):
/// Structured settings hub covering Profiles, Warning Messages, AI Integration (MCP),
/// Tailscale Mesh, Modules, MitM CA, Home & Appearance preferences, and Userspace Stack settings.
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
                            title: "配置与订阅",
                            subtitle: store.activeProfile.name,
                            icon: "doc.text.fill",
                            tint: .blue
                        )
                    }

                    NavigationLink(value: MoreRoute.warnings) {
                        HStack {
                            moreRow(
                                title: "告警消息",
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
                                    .background(Color.red, in: Capsule())
                            }
                        }
                    }
                }

                Section("AI 集成与远程组网") {
                    NavigationLink(value: MoreRoute.mcp) {
                        let peerNote = store.mcpSettings.allowPeerAccess ? "允许外部与 Tailnet" : "仅本机 127.0.0.1"
                        moreRow(
                            title: "AI 集成",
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
                            title: "Tailscale 组网",
                            subtitle: store.tailscaleSettings.enabled
                                ? (store.isConnected ? (ip ?? "已开启 (\(store.runtimeSnapshot?.tailscaleBrief?.state ?? "待连接"))") : "已配置（连接 VPN 后启动）")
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
                        let caNote = store.caCertificate != nil
                            ? (store.isCaTrustedBySystem ? "CA 已受信任" : "CA 待开启信任")
                            : "未生成 CA"
                        moreRow(
                            title: "MitM",
                            subtitle: store.mitmSettings.enableMitm ? "HTTPS 解密已开启 · \(caNote)" : caNote,
                            icon: "lock.open.rotation",
                            tint: .orange
                        )
                    }

                    NavigationLink(value: MoreRoute.networkStack) {
                        moreRow(
                            title: "协议栈与测速设置",
                            subtitle: "\(store.effectiveCongestionController.uppercased()) · MTU \(store.effectiveMTU) · \(store.networkOptions.enableIPv6 ? "IPv6 开启" : "仅 IPv4")",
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
                            title: "外观模式",
                            subtitle: store.homeSettings.appearanceMode.title,
                            icon: "circle.lefthalf.filled",
                            tint: .gray
                        )
                    }

                    Button {
                        showCustomizeHome = true
                    } label: {
                        HStack {
                            moreRow(
                                title: "首页样式与卡片定制",
                                subtitle: store.homeSettings.switchStyle.title,
                                icon: "house.fill",
                                tint: .blue
                            )
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                Section("关于") {
                    LabeledContent("客户端版本", value: "v\(ConcordAppInfo.version)")
                    LabeledContent("内核与组网引擎", value: "Concord Rust + Tsnet (arm64)")
                    if store.isConnected, let snap = store.runtimeSnapshot {
                        LabeledContent("隧道扩展 PID 与内存", value: String(format: "PID %d · %.2f MB", snap.pid, snap.memoryFootprintMB))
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
                case .moduleDetail(let id):
                    ModuleDetailView(moduleId: id)
                case .mitm:
                    MitmConfigView()
                case .tailscale:
                    TailscaleConfigView()
                case .mcp:
                    McpServerConfigView()
                case .networkStack:
                    NetworkStackDiagView()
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
                        Text(store.isConnected ? "当前生效的配置与模块无任何告警消息。" : "启动 VPN 后将在此展示内核解析出的结构化配置告警。")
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
                                    .font(.caption2.monospaced().weight(.bold))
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
    @State private var customMTUText: String = ""

    private let presetMTUs = [1280, 1360, 1400, 1500, 4064]

    var body: some View {
        Form {
            Section {
                Picker("TCP 拥塞控制算法", selection: Binding(
                    get: { store.networkOptions.congestionController },
                    set: { val in
                        store.networkOptions.congestionController = val
                        Task { await store.hotReloadTunnelIfConnected() }
                    }
                )) {
                    Text("BBR").tag("bbr")
                    Text("CUBIC").tag("cubic")
                    Text("Reno").tag("reno")
                }

                Picker("虚拟网卡 MTU 预设", selection: Binding(
                    get: { presetMTUs.contains(store.networkOptions.mtu) ? store.networkOptions.mtu : 1400 },
                    set: { val in
                        store.networkOptions.mtu = val
                        customMTUText = String(val)
                        Task { await store.hotReloadTunnelIfConnected() }
                    }
                )) {
                    Text("1280 (保守双栈/IPv6 最低值)").tag(1280)
                    Text("1360 (兼容 WireGuard/Tailscale 嵌套)").tag(1360)
                    Text("1400 (推荐默认)").tag(1400)
                    Text("1500 (标准以太网)").tag(1500)
                    Text("4064 (高吞吐)").tag(4064)
                }

                LabeledContent("自定义 MTU (1280-9000)") {
                    TextField("1400", text: $customMTUText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .font(.subheadline.monospacedDigit())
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
                            store.scheduleSaveState()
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
                Text("修改拥塞算法、MTU 或 IPv6 开关后，若 VPN 正在运行将自动热重建虚拟网卡协议栈并立即生效。")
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
                            .foregroundStyle(ip.error == nil ? Color.primary : Color.red)
                        if let err = ip.error {
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                        if let country = ip.country, !country.isEmpty {
                            LabeledContent("地区", value: country)
                        }
                        if let org = ip.org, !org.isEmpty {
                            LabeledContent("ASN / 组织", value: org)
                                .font(.footnote)
                        }
                        if ip.error == nil {
                            LabeledContent("探测耗时", value: "\(ip.delayMs) ms")
                                .monospacedDigit()
                        }
                    }

                    Button {
                        Task { await store.flushDNSCache() }
                    } label: {
                        Label("清空 DNS 缓存与 Fake-IP 池", systemImage: "arrow.clockwise.icloud")
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("协议栈与测速设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    commitCustomMTUIfNeeded()
                }
            }
        }
        .onAppear {
            customMTUText = String(store.networkOptions.mtu)
        }
        .onDisappear {
            commitCustomMTUIfNeeded()
            store.saveState()
        }
    }

    private func commitCustomMTUIfNeeded() {
        let trimmed = customMTUText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let val = Int(trimmed), (1280...9000).contains(val), val != store.networkOptions.mtu {
            store.networkOptions.mtu = val
            Task { await store.hotReloadTunnelIfConnected() }
        } else {
            customMTUText = String(store.networkOptions.mtu)
        }
    }
}
