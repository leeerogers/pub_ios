import NetworkExtension
import SwiftUI
import UIKit

/// Home Console (`首页` Tab):
/// - Collapsible top-bar status capsule + `自定义首页`
/// - Tactile `滑动以启动` / `滑动以停止` with VoiceOver single-tap accessibility & Reduce Motion support
/// - Live Surge `[Panel]` cards, Stopped-state quick tiles, and modular Dashboard Cards
struct DashboardView: View {
    @EnvironmentObject private var store: ConcordStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showCustomizeSheet = false
    @State private var policyCardShowFastest = true
    @State private var eventLevelFilter = "all"
    @State private var isProbingPath = false

    private var memoryMB: Double {
        store.runtimeSnapshot?.memoryFootprintMB ?? 0
    }

    private var memoryFraction: Double {
        min(1.0, max(0.0, memoryMB / 50.0))
    }

    private var memoryTint: Color {
        if memoryMB >= 38 { return .red }
        if memoryMB >= 30 { return .orange }
        return .green
    }

    private var shouldShowExpandedSlider: Bool {
        switch store.homeSettings.switchStyle {
        case .alwaysExpanded:
            return true
        case .alwaysCollapsed:
            return false
        case .collapsesWhenRunning:
            return !store.isConnected && !store.isTransitioning
        }
    }

    private var shouldShowCompactRunningCard: Bool {
        store.homeSettings.switchStyle == .collapsesWhenRunning && (store.isConnected || store.isTransitioning)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if shouldShowExpandedSlider {
                        SlideToStartSwitchCard()
                    } else if shouldShowCompactRunningCard {
                        connectedControlCard
                    }

                    if !store.activeModulePanels.isEmpty {
                        modulePanelsCard
                    }

                    if !store.isConnected {
                        stoppedIntroCards
                    }

                    ForEach(store.homeSettings.visibleCards) { card in
                        dashboardCard(for: card)
                    }

                    customizeFooterButton
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("首页")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    profileMenuButton
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        if !shouldShowExpandedSlider || store.isConnected || store.isTransitioning {
                            collapsedStatusCapsule
                        }

                        Button {
                            showCustomizeSheet = true
                        } label: {
                            Image(systemName: "slider.horizontal.2.square")
                                .frame(minWidth: 32, minHeight: 32)
                        }
                        .accessibilityLabel("自定义首页卡片")
                    }
                }
            }
            .sheet(isPresented: $showCustomizeSheet) {
                CustomizeHomeSheet()
            }
        }
    }

    // MARK: - Top Bar Profile Menu & Collapsed Status Capsule

    private var profileMenuButton: some View {
        Menu {
            Section("切换配置") {
                ForEach(store.profiles) { profile in
                    Button {
                        Task { await store.setActiveProfile(profile.id) }
                    } label: {
                        HStack {
                            Text(profile.name)
                            if profile.id == store.activeProfile.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Divider()

            if store.isConnected {
                Button {
                    Task {
                        await store.hotReloadTunnelIfConnected()
                        store.showBanner("已重载当前配置")
                    }
                } label: {
                    Label("重载配置", systemImage: "arrow.clockwise")
                }
            }

            if store.activeProfile.subscriptionURL != nil {
                Button {
                    Task { await store.updateSubscriptionProfile(store.activeProfile.id) }
                } label: {
                    Label("更新当前订阅", systemImage: "arrow.triangle.2.circlepath")
                }
            }

            Button {
                store.navigateToConfigure(.profiles)
            } label: {
                Label("配置与订阅…", systemImage: "folder.badge.gearshape")
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "doc.text.fill")
                    .font(.caption)
                Text(store.activeProfile.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(Color(.tertiarySystemFill), in: Capsule())
        }
        .accessibilityLabel("切换配置，当前为 \(store.activeProfile.name)")
    }

    private var collapsedStatusCapsule: some View {
        Button {
            let generator = UIImpactFeedbackGenerator(style: .medium)
            generator.impactOccurred()
            Task { await store.toggleTunnel() }
        } label: {
            HStack(spacing: 5) {
                if store.isBusy || store.isTransitioning {
                    ProgressView()
                        .controlSize(.mini)
                    Text(store.statusTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                } else if store.isConnected {
                    Image(systemName: "stop.fill")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.red)
                    Text("\(ByteFormatter.formatUptime(store.runtimeSnapshot?.uptimeSeconds ?? 0)) · 断开")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)
                } else {
                    Image(systemName: "power")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Color.accentColor)
                    Text("启动")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                store.isConnected ? Color.red.opacity(0.12) : Color(.tertiarySystemFill),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(store.isConnected ? Color.red.opacity(0.32) : Color.clear, lineWidth: 0.8)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(store.isBusy)
        .accessibilityLabel(store.isConnected ? "VPN 运行中，轻点断开连接" : "VPN 已停止，轻点启动")
    }

    /// Compact active status + prominent 1-tap Disconnect card shown at top of Home when running.
    private var connectedControlCard: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill((store.isConnected ? Color.green : Color.orange).opacity(0.16))
                    .frame(width: 42, height: 42)
                if store.isBusy || store.isTransitioning {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "bolt.shield.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.green)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(store.isConnected ? "VPN 已连接" : store.statusTitle)
                        .font(.subheadline.weight(.bold))
                    if store.isConnected {
                        Text(ByteFormatter.formatUptime(store.runtimeSnapshot?.uptimeSeconds ?? 0))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.green.opacity(0.15), in: Capsule())
                            .foregroundStyle(.green)
                    }
                }
                Text("\(store.activeProfile.name) · \(outboundTitle(store.networkOptions.routingMode))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button {
                let generator = UIImpactFeedbackGenerator(style: .medium)
                generator.impactOccurred()
                store.stopTunnel()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 14, weight: .bold))
                    Text(store.vpnStatus == .disconnecting ? "停止中…" : "断开连接")
                        .font(.footnote.weight(.bold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.red, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(store.vpnStatus == .disconnecting)
            .accessibilityLabel("断开 VPN 连接")
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // Surge `[Panel]` Cards declared by active modules
    private var modulePanelsCard: some View {
        let panels = store.activeModulePanels
        return VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(panels.enumerated()), id: \.element.id) { index, panel in
                if index > 0 {
                    Divider()
                }
                let state = store.panelStates[panel.id]
                let isRunning = store.runningScriptNames.contains(panel.scriptName)
                let styleTint = surgePanelTint(state?.style ?? panel.style)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "rectangle.3.group.bubble.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(styleTint)
                        Text(state?.title ?? panel.title)
                            .font(.subheadline.weight(.bold))
                            .lineLimit(1)
                        Spacer()

                        if let updated = state?.updatedAt {
                            Text(updated.formatted(date: .omitted, time: .shortened))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        Button {
                            let gen = UIImpactFeedbackGenerator(style: .light)
                            gen.impactOccurred()
                            Task {
                                _ = await store.runModuleTaskScript(
                                    scriptName: panel.scriptName,
                                    panelId: panel.id,
                                    fallbackTitle: panel.title
                                )
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if isRunning {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.caption.weight(.bold))
                                }
                                Text("刷新")
                                    .font(.caption.weight(.semibold))
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(styleTint.opacity(0.14), in: Capsule())
                            .foregroundStyle(styleTint)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!store.isConnected || isRunning)
                    }

                    Text(
                        state?.content
                        ?? (store.isConnected
                            ? (panel.defaultContent.isEmpty ? "已就绪，点击右上角「刷新」手动更新并查看状态" : panel.defaultContent)
                            : "连接 VPN 后将自动监听网络切换，并支持手动刷新面板状态")
                    )
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func surgePanelTint(_ style: String) -> Color {
        switch style.lowercased() {
        case "good": return .green
        case "alert", "warning": return .orange
        case "error": return .red
        default: return .blue
        }
    }

    // MARK: - Stopped State Intro

    private var stoppedIntroCards: some View {
        let enabledModules = store.modules.filter(\.enabled).count
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                introBadgeRow(
                    icon: "arrow.triangle.branch",
                    tint: .blue,
                    title: "规则与策略组",
                    subtitle: "当前配置「\(store.activeProfile.name)」· \(outboundTitle(store.networkOptions.routingMode))"
                ) {
                    store.selectedTab = .configure
                }
            }

            HStack(spacing: 10) {
                miniStoppedTile(
                    icon: "lock.open.rotation",
                    tint: .orange,
                    title: "MitM & 抓包",
                    value: store.caCertificate != nil
                        ? (store.isCaTrustedBySystem ? "CA 已受信任" : "CA 待信任")
                        : "待配置 CA"
                ) {
                    store.navigateToConfigure(.mitm)
                }

                miniStoppedTile(
                    icon: "puzzlepiece.extension.fill",
                    tint: .indigo,
                    title: "模块",
                    value: store.modules.isEmpty ? "点击安装" : "\(enabledModules)/\(store.modules.count) 启用"
                ) {
                    store.navigateToConfigure(.modules)
                }

                miniStoppedTile(
                    icon: "terminal.fill",
                    tint: .purple,
                    title: "AI 集成",
                    value: store.mcpSettings.enabled ? "待机 :\(store.mcpSettings.port)" : "按需开启"
                ) {
                    store.navigateToConfigure(.mcp)
                }
            }
        }
    }

    private func introBadgeRow(icon: String, tint: Color, title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(tint, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func miniStoppedTile(icon: String, tint: Color, title: String, value: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(value)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
            .padding(11)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Modular Dashboard Cards

    @ViewBuilder
    private func dashboardCard(for kind: DashboardCardKind) -> some View {
        switch kind {
        case .activity:
            activityThroughputCard
        case .outboundPath:
            outboundAndLatencyPathCard
        case .policyLatency:
            policyLatencyCard
        case .meshAndMcp:
            meshAndMcpCard
        case .trafficUsage:
            trafficSplitAndQuotaCard
        case .events:
            eventsAndWarningsCard
        }
    }

    // Card 1: Live Throughput + Peak + 50 MB Memory
    private var activityThroughputCard: some View {
        let down = store.runtimeSnapshot?.traffic.down ?? 0
        let up = store.runtimeSnapshot?.traffic.up ?? 0
        let openConns = store.runtimeSnapshot?.openConnectionCount ?? 0

        return VStack(alignment: .leading, spacing: 12) {
            cardHeader(
                icon: "bolt.fill",
                tint: .blue,
                title: "实时速率",
                trailingText: store.isConnected ? "峰值 ↓ \(ByteFormatter.formatRate(store.peakDownRate))" : "未运行"
            )

            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Circle().fill(Color.blue).frame(width: 7, height: 7)
                        Text("下载")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(ByteFormatter.formatRate(down))
                        .font(.title3.monospacedDigit().weight(.bold))
                }

                Spacer()

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Circle().fill(Color.orange).frame(width: 7, height: 7)
                        Text("上传")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(ByteFormatter.formatRate(up))
                        .font(.title3.monospacedDigit().weight(.bold))
                }

                Spacer()

                Button {
                    store.navigateToUtilities(.connections)
                } label: {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("活动连接")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 3) {
                            Text("\(openConns)")
                                .font(.title3.monospacedDigit().weight(.bold))
                                .foregroundStyle(.primary)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            TrafficSparklineView(
                downSamples: store.downRateHistory,
                upSamples: store.upRateHistory
            )
            .frame(height: 58)

            Divider()

            Button {
                store.navigateToUtilities(.memoryStats)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("隧道扩展物理内存 (50 MB 上限)", systemImage: "memorychip")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(store.isConnected ? String(format: "%.2f / 50.0 MB ›", memoryMB) : "离线")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(store.isConnected ? memoryTint : .secondary)
                    }
                    ProgressView(value: store.isConnected ? memoryFraction : 0)
                        .tint(memoryTint)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // Card 2: Outbound Mode + 4-Hop Latency Path
    private var outboundAndLatencyPathCard: some View {
        let primaryGroup = store.isConnected ? store.primaryVisibleGroup : store.offlinePreviewGroups?.groups.first
        let activeNode: String = {
            if store.networkOptions.routingMode == "direct" { return "DIRECT" }
            return primaryGroup?.now ?? "自动选择"
        }()
        let activeDelay = store.nodeDelays[activeNode]

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("网络与出站路径", systemImage: "point.3.filled.connected.trianglepath.dotted")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if store.isConnected {
                    Button {
                        Task {
                            isProbingPath = true
                            defer { isProbingPath = false }
                            if store.networkOptions.routingMode == "direct" {
                                await store.testSingleProxyDelay(proxyName: "DIRECT", testURL: nil)
                            } else if let g = primaryGroup, let now = g.now {
                                await store.testSingleProxyDelay(proxyName: now, testURL: g.testUrl)
                            }
                            await store.probeOutboundIP()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if isProbingPath {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text("刷新链路")
                        }
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .disabled(isProbingPath)
                }
            }

            Picker(
                "出站模式",
                selection: Binding(
                    get: { store.networkOptions.routingMode },
                    set: { mode in
                        Task { await store.setRoutingMode(mode) }
                    }
                )
            ) {
                Text("直接连接").tag("direct")
                Text("规则模式").tag("rule")
                Text("全局代理").tag("global")
            }
            .pickerStyle(.segmented)

            let exitTitle = store.isConnected
                ? (store.outboundIpProbe?.country ?? "出口 IP")
                : "出口 IP"
            let exitSubtitle = store.isConnected
                ? (store.outboundIpProbe?.error == nil ? (store.outboundIpProbe?.ip ?? "轻点探测") : "探测异常")
                : "未连接"

            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    accessibleHopRow(icon: "iphone", title: "本机", subtitle: ConcordStore.localWiFiIPv4Address() ?? "蜂窝/局域网", tint: .primary)
                    accessibleHopRow(icon: "shield.lefthalf.filled", title: "TUN 栈", subtitle: "\(store.effectiveCongestionController.uppercased()) · \(store.effectiveMTU)", tint: store.isConnected ? .green : .secondary)
                    Button { store.selectedTab = .policy } label: {
                        accessibleHopRow(icon: "server.rack", title: activeNode, subtitle: delayBadgeString(activeDelay), tint: delayTint(activeDelay))
                    }.buttonStyle(.plain)
                    Button { store.navigateToUtilities(.diagnostics) } label: {
                        accessibleHopRow(icon: "globe.asia.australia.fill", title: exitTitle, subtitle: exitSubtitle, tint: .blue)
                    }.buttonStyle(.plain)
                }
            } else {
                HStack(spacing: 4) {
                    latencyHopNode(
                        icon: "iphone",
                        title: "本机",
                        subtitle: ConcordStore.localWiFiIPv4Address() ?? "蜂窝/局域网",
                        tint: .primary
                    )

                    hopConnector

                    latencyHopNode(
                        icon: "shield.lefthalf.filled",
                        title: "TUN 栈",
                        subtitle: "\(store.effectiveCongestionController.uppercased()) · \(store.effectiveMTU)",
                        tint: store.isConnected ? .green : .secondary
                    )

                    hopConnector

                    Button {
                        store.selectedTab = .policy
                    } label: {
                        latencyHopNode(
                            icon: "server.rack",
                            title: activeNode,
                            subtitle: delayBadgeString(activeDelay),
                            tint: delayTint(activeDelay)
                        )
                    }
                    .buttonStyle(.plain)

                    hopConnector

                    Button {
                        store.navigateToUtilities(.diagnostics)
                    } label: {
                        latencyHopNode(
                            icon: "globe.asia.australia.fill",
                            title: exitTitle,
                            subtitle: exitSubtitle,
                            tint: .blue
                        )
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 2)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func latencyHopNode(icon: String, title: String, subtitle: String, tint: Color) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(tint.opacity(0.12), in: Circle())

            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Text(subtitle)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, minHeight: 54)
        .contentShape(Rectangle())
    }

    private func accessibleHopRow(icon: String, title: String, subtitle: String, tint: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(tint.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                Text(subtitle).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private var hopConnector: some View {
        Image(systemName: "chevron.right")
            .font(.caption2.weight(.bold))
            .foregroundStyle(.tertiary)
    }

    // Card 3: Policy Latency (`最快节点` vs `当前策略组`)
    private var policyLatencyCard: some View {
        let fastestNodes = store.nodeDelays
            .filter { $0.value > 0 && $0.key.uppercased() != "DIRECT" }
            .sorted { $0.value < $1.value }
            .prefix(4)

        let groups = (store.proxyGroups?.groups ?? []).filter { !$0.hidden }.prefix(4)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("策略延迟", systemImage: "speedometer")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                Picker("策略展示模式", selection: $policyCardShowFastest) {
                    Text("最快节点").tag(true)
                    Text("当前策略组").tag(false)
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }

            if !store.isConnected {
                Text("启动 VPN 后显示已测速的最快代理节点与各策略组实时指向。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if policyCardShowFastest {
                if fastestNodes.isEmpty {
                    HStack {
                        Text("尚无延迟测试结果")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            Task { await store.testAllVisibleGroups() }
                        } label: {
                            if store.isTestingAllGroups {
                                ProgressView().controlSize(.mini)
                            } else {
                                Text("测试全部")
                                    .font(.caption.weight(.semibold))
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(store.isTestingAllGroups)
                    }
                } else {
                    ForEach(Array(fastestNodes), id: \.key) { item in
                        HStack(spacing: 8) {
                            let badge = NodeFlagHelper.badge(for: item.key)
                            if !badge.isEmpty {
                                Text(badge).font(.footnote)
                            }
                            Text(item.key)
                                .font(.footnote.weight(.medium))
                                .lineLimit(1)
                            Spacer()
                            Text("\(item.value) ms")
                                .font(.caption.monospacedDigit().weight(.bold))
                                .foregroundStyle(delayTint(item.value))
                        }
                        .padding(.vertical, 3)
                    }
                }
            } else {
                ForEach(Array(groups)) { g in
                    Button {
                        store.selectedTab = .policy
                    } label: {
                        HStack {
                            Text(g.name)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(g.now ?? "自动")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if let now = g.now, let ms = store.nodeDelays[now], ms > 0 {
                                Text("\(ms) ms")
                                    .font(.caption2.monospacedDigit().weight(.bold))
                                    .foregroundStyle(delayTint(ms))
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // Card 4: Tailscale Mesh & AI Integration (MCP Server)
    private var meshAndMcpCard: some View {
        let tsBrief = store.runtimeSnapshot?.tailscaleBrief
        let mcpLive = store.isConnected && (store.runtimeSnapshot?.mcpListeningEndpoint != nil)
        let tsLive = store.isConnected && store.tailscaleSettings.enabled && (tsBrief?.state == "running")

        return VStack(alignment: .leading, spacing: 10) {
            cardHeader(
                icon: "network",
                tint: .teal,
                title: "私有组网与 AI 集成",
                trailingText: store.mcpSettings.enabled ? "MCP :\(store.mcpSettings.port)" : "按需开启"
            )

            HStack(spacing: 10) {
                Button {
                    store.navigateToConfigure(.tailscale)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                                .foregroundStyle(store.tailscaleSettings.enabled ? .teal : .secondary)
                            Text("Tailscale")
                                .font(.footnote.weight(.semibold))
                            Spacer()
                            Circle()
                                .fill(tsLive ? Color.green : (store.tailscaleSettings.enabled ? Color.orange : Color.secondary.opacity(0.3)))
                                .frame(width: 7, height: 7)
                        }
                        Text(store.tailscaleSettings.enabled
                             ? (store.isConnected ? (tsBrief?.ipv4 ?? "状态: \(tsBrief?.state ?? "连接中")") : "已配置（连接 VPN 后启动）")
                             : "未开启 (0 MB 占用)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let brief = tsBrief, store.isConnected && store.tailscaleSettings.enabled {
                            Text("\(brief.onlinePeers) 台在线 / 共 \(brief.totalPeers) 台")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(11)
                    .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
                    .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    store.navigateToConfigure(.mcp)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Image(systemName: "terminal.fill")
                                .foregroundStyle(store.mcpSettings.enabled ? .purple : .secondary)
                            Text("AI 集成")
                                .font(.footnote.weight(.semibold))
                            Spacer()
                            Circle()
                                .fill(mcpLive ? Color.green : (store.mcpSettings.enabled ? Color.purple.opacity(0.45) : Color.secondary.opacity(0.3)))
                                .frame(width: 7, height: 7)
                        }
                        Text(mcpLive
                             ? "监听中 · 29 工具"
                             : (store.mcpSettings.enabled ? "待机 · /v1/mcp (29 工具)" : "已关闭"))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if store.isConnected {
                            Text("已响应 \(store.runtimeSnapshot?.mcpCallCount ?? 0) 次调用")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(11)
                    .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
                    .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // Card 5: Traffic Split Bar & Subscription Quota
    private var trafficSplitAndQuotaCard: some View {
        let totalDown = store.runtimeSnapshot?.traffic.totalDown ?? 0
        let totalUp = store.runtimeSnapshot?.traffic.totalUp ?? 0
        let (rawSum, overflow) = max(0, totalDown).addingReportingOverflow(max(0, totalUp))
        let totalBytes = overflow ? Int64.max : rawSum
        let sessionSum = max(1, Double(totalBytes))
        let downRatio = Double(max(0, totalDown)) / sessionSum

        return VStack(alignment: .leading, spacing: 10) {
            cardHeader(
                icon: "chart.bar.fill",
                tint: .indigo,
                title: "流量用量",
                trailingText: "本次合计 \(ByteFormatter.formatBytes(totalBytes))"
            )

            GeometryReader { geo in
                let w = max(0, geo.size.width)
                let downW = totalBytes == 0 ? w * 0.5 : max(8, min(w - 8, w * downRatio))
                HStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.blue)
                        .frame(width: max(4, downW - 1.5), height: 8)
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.orange)
                        .frame(maxWidth: .infinity, minHeight: 8, maxHeight: 8)
                }
            }
            .frame(height: 8)

            HStack {
                Label("下载 \(ByteFormatter.formatBytes(totalDown))", systemImage: "arrow.down.circle.fill")
                    .foregroundStyle(.blue)
                Spacer()
                Label("上传 \(ByteFormatter.formatBytes(totalUp))", systemImage: "arrow.up.circle.fill")
                    .foregroundStyle(.orange)
            }
            .font(.caption.monospacedDigit())

            if let quota = store.activeProfile.quota {
                Divider()
                HStack {
                    Text("订阅套餐余量")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let exp = quota.expireUnix, exp > 0 {
                        Text("至 \(Date(timeIntervalSince1970: TimeInterval(exp)).formatted(date: .abbreviated, time: .omitted))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                ProgressView(value: quota.usageFraction)
                    .tint(quota.usageFraction > 0.85 ? .orange : .accentColor)
                HStack {
                    Text("已用 \(ByteFormatter.formatBytes(quota.usedBytes))")
                    Spacer()
                    Text("剩余 \(ByteFormatter.formatBytes(quota.remainingBytes)) / \(ByteFormatter.formatBytes(quota.totalBytes))")
                        .fontWeight(.medium)
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // Card 6: Events & Configuration Warnings
    private var eventsAndWarningsCard: some View {
        let warnings = store.runtimeSnapshot?.warnings ?? []
        let recentWarnLogs = (store.runtimeSnapshot?.recentLogs ?? [])
            .filter { entry in
                let lv = entry.normalizedLevel
                if eventLevelFilter == "error" { return lv == "error" }
                if eventLevelFilter == "warn" { return lv == "warning" || lv == "error" }
                return lv == "warning" || lv == "error" || lv == "info"
            }
            .suffix(3)
            .reversed()

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("事件与告警", systemImage: "bell.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("事件过滤", selection: $eventLevelFilter) {
                    Text("全部").tag("all")
                    Text("告警").tag("warn")
                    Text("错误").tag("error")
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }

            if warnings.isEmpty && recentWarnLogs.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(store.isConnected ? "内核运行平稳，暂无配置告警" : "启动 VPN 后在此实时汇总内核事件与配置告警")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            } else {
                ForEach(warnings.prefix(3)) { warn in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 1) {
                            if !warn.path.isEmpty {
                                Text(warn.path)
                                    .font(.caption2.monospaced().weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            Text(warn.message)
                                .font(.caption)
                        }
                    }
                }

                ForEach(Array(recentWarnLogs)) { log in
                    HStack(alignment: .top, spacing: 8) {
                        Circle()
                            .fill(log.normalizedLevel == "error" ? Color.red : (log.normalizedLevel == "warning" ? Color.orange : Color.blue))
                            .frame(width: 6, height: 6)
                            .padding(.top, 5)
                        Text(log.text)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var customizeFooterButton: some View {
        Button {
            showCustomizeSheet = true
        } label: {
            Text("自定义首页 ›")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.vertical, 10)
                .padding(.horizontal, 16)
                .contentShape(Rectangle())
        }
    }

    private func cardHeader(icon: String, tint: Color, title: String, trailingText: String) -> some View {
        HStack {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(trailingText)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func outboundTitle(_ mode: String) -> String {
        switch mode {
        case "direct": return "直接连接"
        case "global": return "全局代理"
        default: return "规则模式"
        }
    }

    private func delayBadgeString(_ val: Int?) -> String {
        guard let val else { return store.isConnected ? "待测速" : "离线" }
        return val > 0 ? "\(val) ms" : "超时"
    }

    private func delayTint(_ val: Int?) -> Color {
        guard let val else { return .secondary }
        if val <= 0 { return .red }
        return val < 180 ? .green : (val < 450 ? .orange : .red)
    }
}

// MARK: - Tactile Slide-to-Start / Slide-to-Stop Bar

struct SlideToStartSwitchCard: View {
    @EnvironmentObject private var store: ConcordStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragOffset: CGFloat = 0

    private let trackHeight: CGFloat = 56
    private let thumbSize: CGFloat = 48

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill((store.isConnected ? Color.green : Color.accentColor).opacity(0.15))
                        .frame(width: 42, height: 42)
                    Image(systemName: store.isConnected ? "bolt.shield.fill" : "shield.lefthalf.filled")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(store.isConnected ? .green : Color.accentColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(store.isConnected ? "VPN 引擎运行中" : "欢迎使用 Concord")
                        .font(.headline)
                    Text(store.isConnected
                         ? "在线 \(ByteFormatter.formatUptime(store.runtimeSnapshot?.uptimeSeconds ?? 0)) · \(store.effectiveCongestionController.uppercased()) 用户态协议栈"
                         : "纯 Rust 用户态协议栈 · 支持模块重写、Tailscale 与 MCP")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()

                if store.isConnected || store.vpnStatus == .disconnecting {
                    Button {
                        let gen = UIImpactFeedbackGenerator(style: .medium)
                        gen.impactOccurred()
                        store.stopTunnel()
                    } label: {
                        Text(store.vpnStatus == .disconnecting ? "停止中…" : "断开")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.red)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.red.opacity(0.14), in: Capsule())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.vpnStatus == .disconnecting)
                }
            }

            GeometryReader { geo in
                let maxTravel = max(1, geo.size.width - thumbSize - 8)
                let progress = min(1.0, max(0.0, dragOffset / maxTravel))

                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(store.isConnected ? Color.red.opacity(0.12) : Color.accentColor.opacity(0.12))

                    Capsule(style: .continuous)
                        .fill((store.isConnected ? Color.red : Color.green).opacity(0.22))
                        .frame(width: thumbSize + 8 + dragOffset)

                    HStack {
                        Spacer()
                        if store.isBusy || store.isTransitioning {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(store.statusTitle)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            HStack(spacing: 6) {
                                Text(store.isConnected ? "滑动以停止" : "滑动以启动")
                                    .font(.subheadline.weight(.semibold))
                                Image(systemName: "chevron.right.2")
                                    .font(.caption.weight(.bold))
                            }
                            .foregroundStyle((store.isConnected ? Color.red : Color.accentColor).opacity(1.0 - progress * 0.7))
                        }
                        Spacer()
                    }

                    Circle()
                        .fill(
                            LinearGradient(
                                colors: store.isConnected
                                    ? [Color.red, Color.orange]
                                    : [Color.accentColor, Color.teal],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: thumbSize, height: thumbSize)
                        .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                        .overlay {
                            Image(systemName: store.isConnected ? "stop.fill" : "power")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .offset(x: 4 + dragOffset)
                        .gesture(
                            DragGesture(minimumDistance: 4)
                                .onChanged { val in
                                    guard !store.isBusy && !store.isTransitioning else { return }
                                    dragOffset = min(maxTravel, max(0, val.translation.width))
                                }
                                .onEnded { val in
                                    guard !store.isBusy && !store.isTransitioning else {
                                        dragOffset = 0
                                        return
                                    }
                                    if val.translation.width > maxTravel * 0.62 {
                                        let gen = UIImpactFeedbackGenerator(style: .medium)
                                        gen.impactOccurred()
                                        if reduceMotion {
                                            dragOffset = maxTravel
                                        } else {
                                            withAnimation(.snappy(duration: 0.2)) {
                                                dragOffset = maxTravel
                                            }
                                        }
                                        Task {
                                            await store.toggleTunnel()
                                            if reduceMotion {
                                                dragOffset = 0
                                            } else {
                                                withAnimation(.snappy(duration: 0.25)) {
                                                    dragOffset = 0
                                                }
                                            }
                                        }
                                    } else if reduceMotion {
                                        dragOffset = 0
                                    } else {
                                        withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                                            dragOffset = 0
                                        }
                                    }
                                }
                        )
                }
            }
            .frame(height: trackHeight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(store.isConnected ? "停止 VPN 引擎" : "启动 VPN 引擎")
            .accessibilityHint("轻点两次即可直接切换 VPN 开关")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                Task { await store.toggleTunnel() }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

// MARK: - Customize Home Sheet

struct CustomizeHomeSheet: View {
    @EnvironmentObject private var store: ConcordStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("启动开关样式", selection: Binding(
                        get: { store.homeSettings.switchStyle },
                        set: { style in
                            store.homeSettings.switchStyle = style
                            store.saveState()
                        }
                    )) {
                        ForEach(StartSwitchStyle.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                } header: {
                    Text("启动开关")
                } footer: {
                    Text("收起后，开关显示为首页标题旁的一枚状态胶囊；点击胶囊即可随时启动或停止 VPN。")
                }

                Section("仪表盘卡片显示") {
                    ForEach(DashboardCardKind.allCases) { card in
                        let isShown = !store.homeSettings.hiddenCards.contains(card)
                        Toggle(isOn: Binding(
                            get: { isShown },
                            set: { store.toggleDashboardCard(card, visible: $0) }
                        )) {
                            Label(card.title, systemImage: card.iconName)
                        }
                    }
                }

                Section {
                    Button("恢复默认首页布局") {
                        store.restoreDefaultDashboardCards()
                    }
                }
            }
            .navigationTitle("自定义首页")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Dual-Line Throughput Sparkline

struct TrafficSparklineView: View {
    let downSamples: [Int64]
    let upSamples: [Int64]

    var body: some View {
        Canvas { context, size in
            let maxVal = max(
                1024.0,
                Double(downSamples.max() ?? 0),
                Double(upSamples.max() ?? 0)
            )

            for frac in [0.25, 0.62, 1.0] {
                let y = size.height * frac
                var grid = Path()
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(
                    grid,
                    with: .color(.secondary.opacity(0.14)),
                    style: StrokeStyle(lineWidth: 0.6, dash: [3, 3])
                )
            }

            drawSeries(samples: upSamples, maxVal: maxVal, size: size, color: .orange, fillOpacity: 0.09, in: &context)
            drawSeries(samples: downSamples, maxVal: maxVal, size: size, color: .blue, fillOpacity: 0.16, in: &context)
        }
    }

    private func drawSeries(
        samples: [Int64],
        maxVal: Double,
        size: CGSize,
        color: Color,
        fillOpacity: Double,
        in context: inout GraphicsContext
    ) {
        guard samples.count >= 2 else { return }
        let stepX = size.width / CGFloat(samples.count - 1)
        var linePath = Path()
        var areaPath = Path()

        for (i, sample) in samples.enumerated() {
            let x = CGFloat(i) * stepX
            let normalized = min(1.0, max(0.0, Double(sample) / maxVal))
            let y = size.height - CGFloat(normalized) * (size.height - 4) - 2
            let pt = CGPoint(x: x, y: y)
            if i == 0 {
                linePath.move(to: pt)
                areaPath.move(to: CGPoint(x: x, y: size.height))
                areaPath.addLine(to: pt)
            } else {
                linePath.addLine(to: pt)
                areaPath.addLine(to: pt)
            }
        }
        areaPath.addLine(to: CGPoint(x: size.width, y: size.height))
        areaPath.closeSubpath()

        context.fill(areaPath, with: .color(color.opacity(fillOpacity)))
        context.stroke(linePath, with: .color(color), lineWidth: 1.8)
    }
}
