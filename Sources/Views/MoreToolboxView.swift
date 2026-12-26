import SwiftUI

/// Surge 6-inspired "More" Toolbox hub organizing Profiles, Surge Modules, MitM & CA,
/// Tailscale Mesh, HTTP API / MCP Server, and Userspace Stack utilities.
struct MoreToolboxView: View {
    @EnvironmentObject private var store: ConcordStore

    var body: some View {
        NavigationStack(path: $store.moreNavigationPath) {
            List {
                Section("配置与流量覆写") {
                    NavigationLink(value: MoreRoute.profiles) {
                        moreRow(
                            title: "配置与订阅管理",
                            subtitle: store.activeProfile.name,
                            icon: "doc.text.fill",
                            tint: .blue
                        )
                    }

                    NavigationLink(value: MoreRoute.modules) {
                        let enabled = store.modules.filter(\.enabled).count
                        moreRow(
                            title: "模块 (Surge / Loon / Stash)",
                            subtitle: store.modules.isEmpty ? "未安装模块" : "已启用 \(enabled) / 共 \(store.modules.count) 个",
                            icon: "puzzlepiece.extension.fill",
                            tint: .indigo
                        )
                    }

                    NavigationLink(value: MoreRoute.mitm) {
                        moreRow(
                            title: "MitM 解密与 CA 根证书",
                            subtitle: store.mitmSettings.enableMitm ? "已启用 HTTPS 解密" : "已关闭",
                            icon: "lock.open.rotation",
                            tint: .orange
                        )
                    }
                }

                Section("组网与远程自动化") {
                    NavigationLink(value: MoreRoute.tailscale) {
                        let ip = store.runtimeSnapshot?.tailscaleBrief?.ipv4
                        moreRow(
                            title: "Tailscale 虚拟组网",
                            subtitle: store.tailscaleSettings.enabled
                                ? (ip ?? "已开启 (\(store.runtimeSnapshot?.tailscaleBrief?.state ?? "待连接"))")
                                : "未开启",
                            icon: "point.3.filled.connected.trianglepath.dotted",
                            tint: .teal
                        )
                    }

                    NavigationLink(value: MoreRoute.mcp) {
                        let peerNote = store.mcpSettings.allowPeerAccess ? "允许外部与 Tailnet" : "仅本机 127.0.0.1"
                        moreRow(
                            title: "HTTP API & MCP 服务",
                            subtitle: store.mcpSettings.enabled
                                ? ":\(store.mcpSettings.port)/v1/mcp · \(peerNote)"
                                : "已关闭",
                            icon: "terminal.fill",
                            tint: .purple
                        )
                    }
                }

                Section("协议栈与诊断工具") {
                    NavigationLink(value: MoreRoute.networkStack) {
                        moreRow(
                            title: "TUN 协议栈与 DNS 工具",
                            subtitle: "\(store.networkOptions.congestionController.uppercased()) · MTU \(store.networkOptions.mtu) · \(store.networkOptions.enableIPv6 ? "IPv4/v6" : "仅 IPv4")",
                            icon: "cpu.fill",
                            tint: .cyan
                        )
                    }
                }

                if store.isConnected {
                    Section("快捷维护动作") {
                        Button {
                            Task { await store.flushDNSCache() }
                        } label: {
                            Label("清空 DNS 缓存与 Fake-IP 表", systemImage: "trash.slash")
                        }

                        Button {
                            Task { await store.releaseEngineMemory() }
                        } label: {
                            Label("主动释放扩展空闲缓冲内存", systemImage: "memorychip")
                        }
                    }
                }
            }
            .navigationTitle("更多")
            .navigationDestination(for: MoreRoute.self) { route in
                switch route {
                case .profiles:
                    ProfilesView()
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
                }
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

                Toggle("启用隧道 IPv6 协议栈", isOn: Binding(
                    get: { store.networkOptions.enableIPv6 },
                    set: { val in
                        store.networkOptions.enableIPv6 = val
                        Task { await store.hotReloadTunnelIfConnected() }
                    }
                ))

                VStack(alignment: .leading, spacing: 4) {
                    Text("延迟测速 URL")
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
                Text("纯 Rust 用户态 TUN 栈")
            } footer: {
                Text("MTU 与拥塞控制算法在下次重新启动 VPN 隧道时注入；其余规则和配置支持热重载。")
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
                            Label("探测当前代理公网出口 IP", systemImage: "globe.asia.australia.fill")
                            Spacer()
                            if isProbing {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isProbing)

                    if let ip = store.outboundIpProbe {
                        if let v4 = ip.ipv4, !v4.isEmpty {
                            LabeledContent("出口 IPv4", value: v4)
                                .font(.footnote.monospaced())
                        }
                        if let v6 = ip.ipv6, !v6.isEmpty {
                            LabeledContent("出口 IPv6", value: v6)
                                .font(.footnote.monospaced())
                        }
                        if let org = ip.org ?? ip.country {
                            LabeledContent("归属组织", value: org)
                                .font(.footnote)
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
        .navigationTitle("TUN 协议栈与 DNS")
        .navigationBarTitleDisplayMode(.inline)
    }
}
