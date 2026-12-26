import NetworkExtension
import SwiftUI

struct DashboardView: View {
    @EnvironmentObject private var store: ConcordStore
    @Binding var selectedTab: Int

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
            List {
                Section {
                    heroConnectionCard
                }
                .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
                .listRowBackground(Color(.secondarySystemGroupedBackground))

                Section("路由模式") {
                    Picker(
                        "路由模式",
                        selection: Binding(
                            get: { store.networkOptions.routingMode },
                            set: { mode in
                                Task { await store.setRoutingMode(mode) }
                            }
                        )
                    ) {
                        Text("规则分流").tag("rule")
                        Text("全局代理").tag("global")
                        Text("全部直连").tag("direct")
                    }
                    .pickerStyle(.segmented)
                    .padding(.vertical, 4)
                }

                if store.isConnected, let snap = store.runtimeSnapshot {
                    Section("实时遥测与 50 MB 扩展内存水位") {
                        HStack(spacing: 16) {
                            metricTile(
                                title: "下行速率",
                                value: ByteFormatter.formatRate(snap.traffic.down),
                                sub: "累计 \(ByteFormatter.formatBytes(snap.traffic.totalDown))",
                                icon: "arrow.down.circle.fill",
                                tint: .blue
                            )
                            Divider()
                            metricTile(
                                title: "上行速率",
                                value: ByteFormatter.formatRate(snap.traffic.up),
                                sub: "累计 \(ByteFormatter.formatBytes(snap.traffic.totalUp))",
                                icon: "arrow.up.circle.fill",
                                tint: .teal
                            )
                        }
                        .padding(.vertical, 4)

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Label("PacketTunnel 物理内存", systemImage: "memorychip")
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                Text(String(format: "%.2f / 50.0 MB", snap.memoryFootprintMB))
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(memoryTint)
                            }
                            ProgressView(value: memoryFraction)
                                .tint(memoryTint)
                            HStack {
                                Text("Concord Watchdog 阈值 44 MB · PID \(snap.pid)")
                                Spacer()
                                Text("活跃连接 \(snap.openConnectionCount)")
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section("当前生效环境") {
                    Button {
                        selectedTab = 3
                    } label: {
                        HStack {
                            Label("订阅配置", systemImage: "doc.text")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(store.activeProfile.name)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    Button {
                        selectedTab = 2
                    } label: {
                        HStack {
                            Label("HTTPS MITM 解密", systemImage: "lock.open.rotation")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(store.mitmSettings.enableMitm ? "已开启" : "已关闭")
                                .foregroundStyle(store.mitmSettings.enableMitm ? .green : .secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    Button {
                        selectedTab = 2
                    } label: {
                        let enabledCount = store.modules.filter(\.enabled).count
                        HStack {
                            Label("Surge / Stash 模块", systemImage: "puzzlepiece.extension")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("\(enabledCount) / \(store.modules.count) 已启用")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    HStack {
                        Label("拥塞控制 / MTU", systemImage: "gauge.with.dots.needle.67percent")
                        Spacer()
                        Text("\(store.networkOptions.congestionController.uppercased()) · \(store.networkOptions.mtu)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                if let quota = store.activeProfile.quota {
                    Section("订阅流量余量") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("已用 \(ByteFormatter.formatBytes(quota.usedBytes))")
                                    .font(.subheadline.monospacedDigit())
                                Spacer()
                                Text("剩余 \(ByteFormatter.formatBytes(quota.remainingBytes)) / \(ByteFormatter.formatBytes(quota.totalBytes))")
                                    .font(.subheadline.monospacedDigit().weight(.medium))
                            }
                            ProgressView(value: quota.usageFraction)
                            if let exp = quota.expireUnix, exp > 0 {
                                Text("到期日期：\(Date(timeIntervalSince1970: TimeInterval(exp)).formatted(date: .abbreviated, time: .omitted))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                if let warnings = store.runtimeSnapshot?.warnings, !warnings.isEmpty {
                    Section("内核结构化告警 (\(warnings.count))") {
                        ForEach(warnings.prefix(12)) { warn in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Image(systemName: warn.level == "warning" ? "exclamationmark.triangle.fill" : "info.circle.fill")
                                        .foregroundStyle(warn.level == "warning" ? .orange : .blue)
                                        .font(.caption)
                                    Text(warn.path.isEmpty ? warn.level.uppercased() : warn.path)
                                        .font(.caption.monospaced().weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                Text(warn.message)
                                    .font(.footnote)
                                    .foregroundStyle(.primary)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle("Concord")
            .toolbar {
                if store.isConnected {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            Task {
                                await store.hotReloadTunnelIfConnected()
                                store.showBanner("已热重载隧道配置")
                            }
                        } label: {
                            Label("热重载", systemImage: "arrow.clockwise")
                        }
                    }
                }
            }
        }
    }

    private var heroConnectionCard: some View {
        VStack(spacing: 16) {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(statusColor.opacity(0.15))
                        .frame(width: 52, height: 52)
                    Image(systemName: store.isConnected ? "checkmark.shield.fill" : "bolt.shield")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(statusColor)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(store.statusTitle)
                        .font(.headline)
                    if store.isConnected, let snap = store.runtimeSnapshot {
                        Text("已持续运行 \(ByteFormatter.formatUptime(snap.uptimeSeconds)) · Rust 引擎")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("纯 Rust 用户态 TUN 栈 · Mihomo & Surge 模块兼容")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }

            Button {
                Task { await store.toggleTunnel() }
            } label: {
                HStack(spacing: 8) {
                    if store.isBusy || store.isTransitioning {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: store.isConnected ? "stop.fill" : "play.fill")
                    }
                    Text(store.isConnected ? "断开 Concord 隧道" : (store.isTransitioning ? "正在处理…" : "启动 Concord 隧道"))
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .frame(minHeight: 46)
            }
            .buttonStyle(.borderedProminent)
            .tint(store.isConnected ? .red : .accentColor)
            .disabled(store.isBusy)
        }
        .padding(.vertical, 4)
    }

    private var statusColor: Color {
        switch store.vpnStatus {
        case .connected: return .green
        case .connecting, .reasserting, .disconnecting: return .orange
        default: return .secondary
        }
    }

    private func metricTile(title: String, value: String, sub: String, icon: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .foregroundStyle(tint)
                    .font(.caption)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.title3.monospacedDigit().weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(sub)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
