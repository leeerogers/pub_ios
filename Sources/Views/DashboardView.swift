import NetworkExtension
import SwiftUI

/// Surge 6-style Home console:
/// - Top bar profile switcher capsule (`Profile ▾`) + instant tunnel switch
/// - Outbound mode segmented strip (`直连` / `规则判定` / `全局代理`)
/// - Dual-line live traffic sparkline chart + 50 MB PacketTunnel memory gauge
/// - 2×2 Surge Quick Function Tiles (MitM, Modules, HTTP Capture, Tailscale + MCP)
struct DashboardView: View {
    @EnvironmentObject private var store: ConcordStore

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

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    engineHeaderCard
                    outboundModeCard
                    trafficAndMemoryCard
                    quickFunctionGrid
                    if let quota = store.activeProfile.quota {
                        quotaCard(quota)
                    }
                    if let warnings = store.runtimeSnapshot?.warnings, !warnings.isEmpty {
                        warningsCard(warnings)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Concord")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    profileMenuButton
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        if store.isConnected {
                            Button {
                                Task {
                                    await store.hotReloadTunnelIfConnected()
                                    store.showBanner("已热重载配置")
                                }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .accessibilityLabel("热重载配置")
                        }
                    }
                }
            }
        }
    }

    // MARK: - Top Bar Profile Switcher (Surge style)

    private var profileMenuButton: some View {
        Menu {
            Section("切换激活配置") {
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

            if store.activeProfile.subscriptionURL != nil {
                Button {
                    Task { await store.updateSubscriptionProfile(store.activeProfile.id) }
                } label: {
                    Label("立即更新当前订阅", systemImage: "arrow.triangle.2.circlepath")
                }
            }

            Button {
                store.navigateToMore(.profiles)
            } label: {
                Label("管理全部配置与订阅…", systemImage: "folder.badge.gearshape")
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "doc.text.fill")
                    .font(.caption)
                Text(store.activeProfile.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.tertiarySystemFill), in: Capsule())
        }
    }

    // MARK: - 1. Engine Status & Master Switch Card

    private var engineHeaderCard: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(statusColor.opacity(0.16))
                    .frame(width: 46, height: 46)
                Image(systemName: store.isConnected ? "bolt.shield.fill" : "shield.slash")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(statusColor)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                    Text(store.statusTitle)
                        .font(.headline)
                }

                if store.isConnected, let snap = store.runtimeSnapshot {
                    Text("在线 \(ByteFormatter.formatUptime(snap.uptimeSeconds)) · \(store.networkOptions.congestionController.uppercased()) · MTU \(store.networkOptions.mtu)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text("Rust 用户态协议栈 · 点击右侧开关启动")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if store.isBusy || store.isTransitioning {
                ProgressView()
                    .padding(.trailing, 8)
            } else {
                Toggle(
                    "启动 Concord",
                    isOn: Binding(
                        get: { store.isConnected },
                        set: { _ in
                            Task { await store.toggleTunnel() }
                        }
                    )
                )
                .labelsHidden()
                .tint(.green)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 2. Outbound Mode Strip

    private var outboundModeCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("出站模式")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let pg = store.proxyGroups,
                   let first = pg.groups.first(where: { !$0.hidden }),
                   let current = first.now {
                    Button {
                        store.selectedTab = .policy
                    } label: {
                        HStack(spacing: 4) {
                            Text("\(first.name): \(current)")
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .foregroundStyle(Color.accentColor)
                    }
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
                Text("规则判定").tag("rule")
                Text("全局代理").tag("global")
            }
            .pickerStyle(.segmented)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 3. Surge-Style Live Traffic Sparkline & 50 MB Memory Card

    private var trafficAndMemoryCard: some View {
        let down = store.runtimeSnapshot?.traffic.down ?? 0
        let up = store.runtimeSnapshot?.traffic.up ?? 0
        let totalDown = store.runtimeSnapshot?.traffic.totalDown ?? 0
        let totalUp = store.runtimeSnapshot?.traffic.totalUp ?? 0
        let openConns = store.runtimeSnapshot?.openConnectionCount ?? 0

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Circle().fill(Color.blue).frame(width: 7, height: 7)
                        Text("下行")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(ByteFormatter.formatRate(down))
                        .font(.title3.monospacedDigit().weight(.bold))
                    Text("总计 \(ByteFormatter.formatBytes(totalDown))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Circle().fill(Color.teal).frame(width: 7, height: 7)
                        Text("上行")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(ByteFormatter.formatRate(up))
                        .font(.title3.monospacedDigit().weight(.bold))
                    Text("总计 \(ByteFormatter.formatBytes(totalUp))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    store.requestsSubTab = .connections
                    store.selectedTab = .requests
                } label: {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("活跃连接")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text("\(openConns)")
                            .font(.title3.monospacedDigit().weight(.bold))
                            .foregroundStyle(.primary)
                        Text("查看明细 ›")
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .buttonStyle(.plain)
            }

            TrafficSparklineView(
                downSamples: store.downRateHistory,
                upSamples: store.upRateHistory
            )
            .frame(height: 54)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("扩展物理内存 (50 MB 上限)", systemImage: "memorychip")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(store.isConnected ? String(format: "%.2f / 50.0 MB", memoryMB) : "离线")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(store.isConnected ? memoryTint : .secondary)
                }
                ProgressView(value: store.isConnected ? memoryFraction : 0)
                    .tint(memoryTint)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 4. Surge 2×2 Function Quick Tiles

    private var quickFunctionGrid: some View {
        let columns = [
            GridItem(.flexible(), spacing: 12),
            GridItem(.flexible(), spacing: 12)
        ]
        let enabledModules = store.modules.filter(\.enabled).count
        let tsBrief = store.runtimeSnapshot?.tailscaleBrief

        return LazyVGrid(columns: columns, spacing: 12) {
            // Tile 1: MitM
            functionTile(
                title: "MitM 解密",
                subtitle: store.caCertificate != nil ? "CA 根证书已就绪" : "需生成根证书",
                icon: "lock.open.rotation",
                tint: .orange,
                isOn: store.mitmSettings.enableMitm,
                onToggle: { val in
                    store.mitmSettings.enableMitm = val
                    Task { await store.hotReloadTunnelIfConnected() }
                },
                onTap: {
                    store.navigateToMore(.mitm)
                }
            )

            // Tile 2: Surge Modules
            actionTile(
                title: "模块覆写",
                subtitle: store.modules.isEmpty ? "点击导入 .sgmodule" : "\(enabledModules) / \(store.modules.count) 已启用",
                badge: enabledModules > 0 ? "ON" : "—",
                icon: "puzzlepiece.extension.fill",
                tint: .indigo,
                active: enabledModules > 0
            ) {
                store.navigateToMore(.modules)
            }

            // Tile 3: HTTP Capture
            functionTile(
                title: "HTTP 抓包",
                subtitle: store.mitmSettings.enableCapture ? "正在记录解密流量" : "按需开启调试重写",
                icon: "waveform.badge.magnifyingglass",
                tint: .purple,
                isOn: store.mitmSettings.enableCapture,
                onToggle: { val in
                    store.mitmSettings.enableCapture = val
                    if val { store.mitmSettings.enableMitm = true }
                    Task { await store.hotReloadTunnelIfConnected() }
                },
                onTap: {
                    store.requestsSubTab = .captures
                    store.selectedTab = .requests
                }
            )

            // Tile 4: Tailscale & MCP
            actionTile(
                title: "Tailscale · MCP",
                subtitle: tailscaleAndMcpSubtitle(tsBrief: tsBrief),
                badge: (store.tailscaleSettings.enabled || store.mcpSettings.enabled) ? "ACTIVE" : "OFF",
                icon: "point.3.filled.connected.trianglepath.dotted",
                tint: .teal,
                active: store.tailscaleSettings.enabled || store.mcpSettings.enabled
            ) {
                store.navigateToMore(.tailscale)
            }
        }
    }

    private func tailscaleAndMcpSubtitle(tsBrief: TailscaleRuntimeBrief?) -> String {
        var parts: [String] = []
        if store.tailscaleSettings.enabled {
            if let ip = tsBrief?.ipv4, !ip.isEmpty {
                parts.append(ip)
            } else {
                parts.append("TS \(tsBrief?.state ?? "待机")")
            }
        }
        if store.mcpSettings.enabled {
            parts.append("MCP :\(store.mcpSettings.port)")
        }
        return parts.isEmpty ? "组网与远端 Agent 控制" : parts.joined(separator: " · ")
    }

    private func functionTile(
        title: String,
        subtitle: String,
        icon: String,
        tint: Color,
        isOn: Bool,
        onToggle: @escaping (Bool) -> Void,
        onTap: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isOn ? .white : tint)
                    .frame(width: 32, height: 32)
                    .background(isOn ? tint : tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                Spacer()

                Toggle(
                    title,
                    isOn: Binding(get: { isOn }, set: { onToggle($0) })
                )
                .labelsHidden()
                .scaleEffect(0.86)
            }

            Button(action: onTap) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
        }
        .padding(13)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func actionTile(
        title: String,
        subtitle: String,
        badge: String,
        icon: String,
        tint: Color,
        active: Bool,
        onTap: @escaping () -> Void
    ) -> some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(active ? .white : tint)
                        .frame(width: 32, height: 32)
                        .background(active ? tint : tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                    Spacer()

                    Text(badge)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background((active ? tint : Color.secondary).opacity(0.14), in: Capsule())
                        .foregroundStyle(active ? tint : .secondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    Text(subtitle)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(13)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Quota & Warnings Cards

    private func quotaCard(_ quota: SubscriptionQuota) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("订阅套餐流量", systemImage: "chart.bar.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let exp = quota.expireUnix, exp > 0 {
                    Text("至 \(Date(timeIntervalSince1970: TimeInterval(exp)).formatted(date: .abbreviated, time: .omitted))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            ProgressView(value: quota.usageFraction)
            HStack {
                Text("已用 \(ByteFormatter.formatBytes(quota.usedBytes))")
                Spacer()
                Text("剩余 \(ByteFormatter.formatBytes(quota.remainingBytes)) / \(ByteFormatter.formatBytes(quota.totalBytes))")
                    .fontWeight(.medium)
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func warningsCard(_ warnings: [ConcordWarning]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("内核配置告警 (\(warnings.count))", systemImage: "exclamationmark.triangle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)

            ForEach(warnings.prefix(6)) { warn in
                VStack(alignment: .leading, spacing: 2) {
                    if !warn.path.isEmpty {
                        Text(warn.path)
                            .font(.caption2.monospaced().weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(warn.message)
                        .font(.caption)
                        .foregroundStyle(.primary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var statusColor: Color {
        switch store.vpnStatus {
        case .connected: return .green
        case .connecting, .reasserting, .disconnecting: return .orange
        default: return .secondary
        }
    }
}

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

            // Subtle baseline grid lines
            for frac in [0.25, 0.65, 1.0] {
                let y = size.height * frac
                var grid = Path()
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(grid, with: .color(.secondary.opacity(0.12)), lineWidth: 0.6)
            }

            drawSeries(samples: upSamples, maxVal: maxVal, size: size, color: .teal, fillOpacity: 0.08, in: &context)
            drawSeries(samples: downSamples, maxVal: maxVal, size: size, color: .blue, fillOpacity: 0.14, in: &context)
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
