import SwiftUI
import UIKit

/// Configure Tab (`配置`):
/// Vertical stack of feature cards combining a subtle top-trailing semantic color wash,
/// clear purpose copy, instant master switch, and bottom capsule sub-action pills.
struct ConfigureView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var editingActiveProfile = false

    var body: some View {
        NavigationStack(path: $store.configureNavigationPath) {
            ScrollView {
                VStack(spacing: 14) {
                    activeProfileBannerCard
                    outboundModeCard
                    tailscaleMeshCard
                    httpCaptureCard
                    mitmDecryptionCard
                    modulesFeatureCard
                    mcpAiIntegrationCard
                    dnsAndStackCard
                    moreSettingsFooterButton
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        editingActiveProfile = true
                    } label: {
                        Label("编辑 YAML", systemImage: "doc.badge.gearshape")
                    }
                }
            }
            .navigationDestination(for: ConfigureRoute.self) { route in
                switch route {
                case .profiles:
                    ProfilesView()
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
                case .dnsLookup:
                    DnsLookupToolView()
                case .rules:
                    RulesBrowserView()
                }
            }
            .sheet(isPresented: $editingActiveProfile) {
                ProfileYAMLEditorSheet(existing: store.activeProfile)
            }
        }
    }

    // MARK: - 1. Active Profile Header Card

    private var activeProfileBannerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "doc.text.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(Color.blue, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(store.activeProfile.name)
                            .font(.headline)
                            .lineLimit(1)
                        Text(store.activeProfile.subscriptionURL != nil ? "订阅" : "本地")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.blue.opacity(0.14), in: Capsule())
                            .foregroundStyle(.blue)
                    }
                    Text("更新于 \(store.activeProfile.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    Task { await store.toggleTunnel() }
                } label: {
                    HStack(spacing: 5) {
                        if store.isBusy || store.isTransitioning {
                            ProgressView().controlSize(.mini)
                            Text(store.statusTitle)
                        } else {
                            Text(store.isConnected ? "停止" : "启动")
                        }
                    }
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .background(
                        (store.isBusy || store.isTransitioning)
                            ? Color.orange.opacity(0.15)
                            : (store.isConnected ? Color.red.opacity(0.14) : Color.green.opacity(0.16)),
                        in: Capsule()
                    )
                    .foregroundStyle(
                        (store.isBusy || store.isTransitioning)
                            ? .orange
                            : (store.isConnected ? .red : .green)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.isBusy)
            }

            HStack(spacing: 10) {
                NavigationLink(value: ConfigureRoute.profiles) {
                    cardActionPill(title: "配置与订阅 (\(store.profiles.count))", icon: "folder")
                }
                .buttonStyle(.plain)

                Button {
                    editingActiveProfile = true
                } label: {
                    cardActionPill(title: "文本编辑", icon: "chevron.left.forwardslash.chevron.right")
                }
                .buttonStyle(.plain)

                if store.activeProfile.subscriptionURL != nil {
                    Button {
                        Task { await store.updateSubscriptionProfile(store.activeProfile.id) }
                    } label: {
                        cardActionPill(title: "更新订阅", icon: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isBusy)
                }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // MARK: - 2. Outbound Mode Card

    private var outboundModeCard: some View {
        SurgeFeatureCardContainer(tint: .blue) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    cardIconBadge("arrow.up.right.circle.fill", tint: .blue)
                    Text("出站模式")
                        .font(.headline)
                    Spacer()
                }

                VStack(spacing: 8) {
                    outboundRadioRow(
                        mode: "direct",
                        title: "直接连接",
                        desc: "所有请求直接发往目标服务器。"
                    )
                    outboundRadioRow(
                        mode: "rule",
                        title: "规则模式",
                        desc: "由规则决定每个请求如何处理。"
                    )
                    outboundRadioRow(
                        mode: "global",
                        title: "全局代理",
                        desc: "所有请求经由选定的代理转发。"
                    )
                }

                HStack(spacing: 10) {
                    Button {
                        store.selectedTab = .policy
                    } label: {
                        cardActionPill(title: "策略组", icon: "point.3.filled.connected.trianglepath.dotted")
                    }
                    .buttonStyle(.plain)

                    NavigationLink(value: ConfigureRoute.rules) {
                        cardActionPill(title: "生效规则表", icon: "list.bullet.indent")
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func outboundRadioRow(mode: String, title: String, desc: String) -> some View {
        let isSelected = (store.networkOptions.routingMode == mode)
        return Button {
            Task { await store.setRoutingMode(mode) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.blue : Color.secondary.opacity(0.45))

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(desc)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                isSelected ? Color.blue.opacity(0.10) : Color(.tertiarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 3. Tailscale Mesh Card

    private var tailscaleMeshCard: some View {
        let brief = store.runtimeSnapshot?.tailscaleBrief
        return SurgeFeatureCardContainer(tint: .teal) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    cardIconBadge("point.3.filled.connected.trianglepath.dotted", tint: .teal)
                    Text("Tailscale 组网")
                        .font(.headline)
                    Spacer()
                    Toggle(
                        "Tailscale 开关",
                        isOn: Binding(
                            get: { store.tailscaleSettings.enabled },
                            set: { val in
                                store.tailscaleSettings.enabled = val
                                Task { await store.hotReloadTunnelIfConnected() }
                            }
                        )
                    )
                    .labelsHidden()
                    .tint(.teal)
                }

                Text("按需动态加载 ConcordTsnet 组件（关闭时 0 内存开销），无需公网端口即可与你的服务器和其他设备组建私有 Mesh 网络。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if store.isConnected && store.tailscaleSettings.enabled, let ip = brief?.ipv4 {
                    HStack(spacing: 6) {
                        Circle().fill(Color.green).frame(width: 6, height: 6)
                        Text("本机 \(ip) · 在线设备 \(brief?.onlinePeers ?? 0) 台")
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(.teal)
                    }
                }

                HStack(spacing: 10) {
                    NavigationLink(value: ConfigureRoute.tailscale) {
                        cardActionPill(title: "设备与设置", icon: "laptopcomputer.and.iphone")
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - 4. HTTP Capture Card

    private var httpCaptureCard: some View {
        let heldCount = store.mitmCaptureAnswer?.held ?? 0
        return SurgeFeatureCardContainer(tint: .purple) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    cardIconBadge("record.circle.fill", tint: .purple)
                    Text("捕获流量")
                        .font(.headline)
                    Spacer()
                    Toggle(
                        "HTTP 捕获开关",
                        isOn: Binding(
                            get: { store.mitmSettings.enableCapture },
                            set: { val in
                                store.mitmSettings.enableCapture = val
                                if val { store.mitmSettings.enableMitm = true }
                                Task { await store.hotReloadTunnelIfConnected() }
                            }
                        )
                    )
                    .labelsHidden()
                    .tint(.purple)
                }

                Text("记录请求并捕获 HTTP Header 与解码后的 Body 内容以供查看、复制 cURL 或导出标准 HAR 1.2 文件。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    Button {
                        store.navigateToUtilities(.requests)
                    } label: {
                        cardActionPill(
                            title: heldCount > 0 ? "最近的请求 (\(heldCount))" : "最近的请求",
                            icon: "magnifyingglass"
                        )
                    }
                    .buttonStyle(.plain)

                    Button {
                        store.navigateToUtilities(.connections)
                    } label: {
                        cardActionPill(title: "活动连接", icon: "arrow.left.arrow.right")
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - 5. MitM Card

    private var mitmDecryptionCard: some View {
        SurgeFeatureCardContainer(tint: .orange) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    cardIconBadge("lock.open.rotation", tint: .orange)
                    Text("MitM")
                        .font(.headline)
                    Spacer()
                    Toggle(
                        "MitM 开关",
                        isOn: Binding(
                            get: { store.mitmSettings.enableMitm },
                            set: { val in
                                store.mitmSettings.enableMitm = val
                                Task { await store.hotReloadTunnelIfConnected() }
                            }
                        )
                    )
                    .labelsHidden()
                    .tint(.orange)
                }

                Text("解密 HTTPS 流量，以查看和重写其中的请求（启用带 [MITM] 的模块时会自动协同生效）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if store.caCertificate == nil {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("尚未生成 CA 根证书，请先生成并安装信任。")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                } else if !store.isCaTrustedBySystem {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .foregroundStyle(.orange)
                        Text("CA 根证书尚未在系统「证书信任设置」中开启完全信任。")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                        Text("Concord CA 根证书已获系统完全信任")
                            .font(.caption2)
                            .foregroundStyle(.green)
                    }
                }

                HStack(spacing: 10) {
                    NavigationLink(value: ConfigureRoute.mitm) {
                        cardActionPill(title: "设置与主机名 (\(store.mitmSettings.hostnames.count))", icon: "gearshape")
                    }
                    .buttonStyle(.plain)

                    Button {
                        Task { await store.installMitmProfileViaSafari() }
                    } label: {
                        cardActionPill(title: "安装 CA 证书", icon: "checkmark.seal")
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - 6. Modules Card

    private var modulesFeatureCard: some View {
        let enabledCount = store.modules.filter(\.enabled).count
        let totalRules = store.modules.filter(\.enabled).reduce(0) { $0 + $1.ruleCount }
        let totalRewrites = store.modules.filter(\.enabled).reduce(0) { $0 + $1.rewriteCount }
        let totalScripts = store.modules.filter(\.enabled).reduce(0) { $0 + $1.scriptCount }

        return SurgeFeatureCardContainer(tint: .indigo) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    cardIconBadge("puzzlepiece.extension.fill", tint: .indigo)
                    Text("模块 · 重写与脚本")
                        .font(.headline)
                    Spacer()
                    Text(store.modules.isEmpty ? "未安装" : "\(enabledCount) / \(store.modules.count) 启用")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.indigo.opacity(0.14), in: Capsule())
                        .foregroundStyle(.indigo)
                }

                Text("用可复用的 Surge .sgmodule、Loon .plugin 与 Stash 设置集合覆盖当前配置的规则、URL/Header/Body 重写与 QuickJS 脚本。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if !store.mitmSettings.overrideProfileMitm && enabledCount > 0 {
                    Text("注意：当前已关闭客户端 MitM/模块接管，客户端模块暂未注入。")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else if enabledCount > 0 {
                    Text("当前注入：\(totalRules) 条规则 · \(totalRewrites) 条重写 · \(totalScripts) 个脚本")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.indigo)
                }

                HStack(spacing: 10) {
                    NavigationLink(value: ConfigureRoute.modules) {
                        cardActionPill(title: "模块", icon: "puzzlepiece.extension")
                    }
                    .buttonStyle(.plain)

                    if enabledCount > 0 {
                        Button {
                            Task { await store.refetchModuleScripts(engineKey: nil) }
                        } label: {
                            cardActionPill(title: "同步远程脚本", icon: "arrow.down.doc")
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - 7. AI Integration (MCP Server & HTTP API) Card

    private var mcpAiIntegrationCard: some View {
        SurgeFeatureCardContainer(tint: .pink) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    cardIconBadge("terminal.fill", tint: .pink)
                    Text("AI 集成")
                        .font(.headline)
                    Spacer()
                    Toggle(
                        "MCP 服务开关",
                        isOn: Binding(
                            get: { store.mcpSettings.enabled },
                            set: { val in
                                store.mcpSettings.enabled = val
                                Task { await store.hotReloadTunnelIfConnected() }
                            }
                        )
                    )
                    .labelsHidden()
                    .tint(.pink)
                }

                Text("允许 Claude Code、Codex、Hermes 等 AI 智能体通过后台端点 \(store.mcpEndpointURLString)（内置 29 个工具）查看和控制 Concord。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    NavigationLink(value: ConfigureRoute.mcp) {
                        cardActionPill(title: "AI 集成", icon: "key.fill")
                    }
                    .buttonStyle(.plain)

                    Button {
                        UIPasteboard.general.string = store.buildClaudeCodeMcpCommand()
                        store.showBanner("已复制 Claude Code 添加命令")
                    } label: {
                        cardActionPill(title: "Claude 命令", icon: "doc.on.doc")
                    }
                    .buttonStyle(.plain)

                    Button {
                        UIPasteboard.general.string = store.buildCodexMcpToml()
                        store.showBanner("已复制 Codex TOML 配置")
                    } label: {
                        cardActionPill(title: "Codex 配置", icon: "curlybraces")
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - 8. DNS & Userspace TUN Stack Card

    private var dnsAndStackCard: some View {
        SurgeFeatureCardContainer(tint: .cyan) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    cardIconBadge("cpu.fill", tint: .cyan)
                    Text("DNS 与用户态协议栈")
                        .font(.headline)
                    Spacer()
                    Text("\(store.effectiveCongestionController.uppercased()) · MTU \(store.effectiveMTU)")
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                Text("加密 DoH/DoT 并发查询、Fake-IP 瞬时映射与纯 Rust 用户态 TCP/UDP 协议栈。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    NavigationLink(value: ConfigureRoute.networkStack) {
                        cardActionPill(title: "协议栈与测速设置", icon: "slider.horizontal.3")
                    }
                    .buttonStyle(.plain)

                    NavigationLink(value: ConfigureRoute.dnsLookup) {
                        cardActionPill(title: "DNS 查询", icon: "magnifyingglass.circle")
                    }
                    .buttonStyle(.plain)

                    if store.isConnected {
                        Button {
                            Task { await store.flushDNSCache() }
                        } label: {
                            cardActionPill(title: "清空缓存", icon: "trash.slash")
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var moreSettingsFooterButton: some View {
        Button {
            store.selectedTab = .more
        } label: {
            Text("更多设置 ›")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .padding(.vertical, 10)
                .padding(.horizontal, 16)
                .contentShape(Rectangle())
        }
    }

    private func cardIconBadge(_ symbol: String, tint: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(tint, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func cardActionPill(title: String, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
            Text(title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: 36)
        .background(Color(.tertiarySystemFill), in: Capsule())
        .foregroundStyle(.primary)
        .contentShape(Rectangle())
    }
}

/// Subtle card surface with an understated top-trailing ambient wash.
struct SurgeFeatureCardContainer<Content: View>: View {
    let tint: Color
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                ZStack(alignment: .topTrailing) {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color(.secondarySystemGroupedBackground))

                    RadialGradient(
                        colors: [tint.opacity(0.13), Color.clear],
                        center: .topTrailing,
                        startRadius: 4,
                        endRadius: 150
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
            }
    }
}
