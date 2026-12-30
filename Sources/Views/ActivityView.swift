import SwiftUI
import UIKit

/// Utilities Tab (`工具`):
/// - 当前会话: 最近的请求 (HTTP 捕获 + HAR 1.2 导出) · 活动连接 · 流量与内存统计 · 日志
/// - 其他工具: 网络诊断 · DNS 查询 · 生效规则表 · 外部资源
struct ActivityView: View {
    @EnvironmentObject private var store: ConcordStore

    var body: some View {
        NavigationStack(path: $store.utilitiesNavigationPath) {
            List {
                Section("当前会话") {
                    NavigationLink(value: UtilitiesRoute.requests) {
                        utilityRow(
                            title: "最近的请求",
                            subtitle: store.mitmSettings.enableCapture
                                ? "已缓存 \(store.mitmCaptureAnswer?.held ?? 0) 条 HTTP/HTTPS 报文 · 支持 HAR 1.2 与 cURL"
                                : "按需开启 HTTP 解密捕获",
                            icon: "waveform.badge.magnifyingglass",
                            tint: .purple
                        )
                    }

                    NavigationLink(value: UtilitiesRoute.connections) {
                        utilityRow(
                            title: "活动连接",
                            subtitle: store.isConnected
                                ? "当前 \(store.runtimeSnapshot?.openConnectionCount ?? 0) 条并发 TCP/UDP 会话"
                                : "VPN 未运行",
                            icon: "arrow.left.arrow.right.circle.fill",
                            tint: .blue
                        )
                    }

                    NavigationLink(value: UtilitiesRoute.memoryStats) {
                        let mem = store.runtimeSnapshot?.memoryFootprintMB ?? 0
                        utilityRow(
                            title: "流量与内存统计",
                            subtitle: store.isConnected
                                ? String(format: "物理内存 %.2f / 50.0 MB · 组件级内存拆解", mem)
                                : "查看规则表、DNS、脚本与 Go 堆内存预算",
                            icon: "chart.pie.fill",
                            tint: .indigo
                        )
                    }

                    NavigationLink(value: UtilitiesRoute.logs) {
                        utilityRow(
                            title: "日志",
                            subtitle: store.isConnected
                                ? "已缓冲 \(store.runtimeSnapshot?.recentLogs.count ?? 0) 条引擎实时日志"
                                : "查看 Concord 内核运行日志",
                            icon: "doc.plaintext.fill",
                            tint: .teal
                        )
                    }
                }

                Section {
                    NavigationLink(value: UtilitiesRoute.diagnostics) {
                        utilityRow(
                            title: "网络诊断",
                            subtitle: "一键检测内存水位、加密 DNS、主策略延迟、出口 IP 与组网连通性",
                            icon: "stethoscope",
                            tint: .green
                        )
                    }

                    NavigationLink(value: UtilitiesRoute.dnsLookup) {
                        utilityRow(
                            title: "DNS 查询",
                            subtitle: "通过内置 DNS 引擎解析 A / AAAA / HTTPS / MX / TXT 并管理 Fake-IP",
                            icon: "magnifyingglass.circle.fill",
                            tint: .cyan
                        )
                    }

                    NavigationLink(value: UtilitiesRoute.rules) {
                        utilityRow(
                            title: "生效规则表",
                            subtitle: store.effectiveRules.isEmpty
                                ? "浏览当前生效的全部分流规则与模块注入规则"
                                : "当前共 \(store.effectiveRules.count) 条生效规则",
                            icon: "list.number",
                            tint: .orange
                        )
                    }

                    if !store.providers.isEmpty {
                        NavigationLink(value: UtilitiesRoute.providers) {
                            utilityRow(
                                title: "外部资源",
                                subtitle: "共 \(store.providers.count) 个外部代理/规则集合",
                                icon: "externaldrive.fill.badge.icloud",
                                tint: .pink
                            )
                        }
                    }
                } header: {
                    Text("其他工具")
                } footer: {
                    Text("网络诊断工具可助你快速定位分流、DNS 解析或代理出口问题。")
                }
            }
            .navigationTitle("工具")
            .navigationDestination(for: UtilitiesRoute.self) { route in
                switch route {
                case .requests:
                    RecentRequestsInspectorView()
                case .connections:
                    ActiveConnectionsToolView()
                case .memoryStats:
                    CoreMemoryBreakdownView()
                case .logs:
                    EngineLogsToolView()
                case .diagnostics:
                    SurgeNetworkDiagnosticsView()
                case .dnsLookup:
                    DnsLookupToolView()
                case .rules:
                    RulesBrowserView()
                case .providers:
                    ProvidersToolView()
                }
            }
        }
    }

    private func utilityRow(title: String, subtitle: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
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

// MARK: - 1. Recent Requests / HTTP Capture + HAR 1.2 Export

struct RecentRequestsInspectorView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var searchText = ""
    @State private var scopeFilter = "all" // all, 2xx, 3xx, error, rewritten
    @State private var selectedExchange: ConcordMitmExchangeSummary?
    @State private var exportedHARURL: URL?
    @State private var isExportingHAR = false

    private var filteredExchanges: [ConcordMitmExchangeSummary] {
        let raw = store.mitmCaptureAnswer?.exchanges ?? []
        return raw.filter { ex in
            if store.mitmSettings.hideAppleRequests && ex.isAppleDomain {
                return false
            }
            switch scopeFilter {
            case "2xx":
                guard (200..<300).contains(ex.status) else { return false }
            case "3xx":
                guard (300..<400).contains(ex.status) else { return false }
            case "error":
                guard ex.status >= 400 || (ex.error?.isEmpty == false) else { return false }
            case "rewritten":
                guard ex.rewritten == true else { return false }
            default:
                break
            }
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !q.isEmpty else { return true }
            return ex.url.localizedCaseInsensitiveContains(q)
                || ex.host.localizedCaseInsensitiveContains(q)
                || ex.method.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        Group {
            if !store.isConnected {
                ContentUnavailableView {
                    Label("VPN 未运行", systemImage: "waveform.slash")
                } description: {
                    Text("启动 VPN 后即可捕获和查看 HTTP/HTTPS 请求。")
                } actions: {
                    Button("立即启动 VPN") {
                        Task { await store.startTunnel() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isBusy || store.isTransitioning)
                }
            } else if !store.mitmSettings.enableCapture {
                ContentUnavailableView {
                    Label("HTTP 捕获未开启", systemImage: "record.circle")
                } description: {
                    Text("为控制隧道扩展 50 MB 内存水位，HTTP 内容捕获默认按需开启。")
                } actions: {
                    Button("立即开启 HTTP 捕获与 MitM") {
                        store.mitmSettings.enableCapture = true
                        store.mitmSettings.enableMitm = true
                        Task {
                            await store.hotReloadTunnelIfConnected()
                            await store.refreshMitmCaptures(searchText: searchText)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                VStack(spacing: 0) {
                    scopePillBar
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(Color(.systemGroupedBackground))

                    List {
                        if filteredExchanges.isEmpty {
                            Section {
                                Text("暂无匹配的 HTTP/HTTPS 请求记录。确认已在「MitM」配置解密域名并信任 CA 根证书后，下拉即可刷新。")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .padding(.vertical, 6)
                            }
                        } else {
                            Section("已捕获请求 (\(filteredExchanges.count) / 缓存 \(store.mitmCaptureAnswer?.held ?? 0))") {
                                ForEach(filteredExchanges) { ex in
                                    Button {
                                        selectedExchange = ex
                                    } label: {
                                        HStack(spacing: 8) {
                                            requestCell(ex)
                                            Image(systemName: "chevron.right")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.tertiary)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .refreshable {
                        await store.refreshMitmCaptures(searchText: searchText)
                    }
                }
            }
        }
        .navigationTitle("最近的请求")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索 URL、主机名或方法")
        .onSubmit(of: .search) {
            Task { await store.refreshMitmCaptures(searchText: searchText) }
        }
        .onChange(of: searchText) { _, newValue in
            if newValue.isEmpty && store.isConnected && store.mitmSettings.enableCapture {
                Task { await store.refreshMitmCaptures(searchText: "") }
            }
        }
        .toolbar {
            if store.isConnected && store.mitmSettings.enableCapture {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        Button {
                            Task { await store.refreshMitmCaptures(searchText: searchText) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .accessibilityLabel("刷新请求列表")

                        Menu {
                            Toggle("隐藏 *.apple.com / iCloud 请求", isOn: Binding(
                                get: { store.mitmSettings.hideAppleRequests },
                                set: { val in
                                    store.mitmSettings.hideAppleRequests = val
                                    store.saveState()
                                }
                            ))

                            Divider()

                            Button {
                                let snapshotExchanges = filteredExchanges
                                Task {
                                    isExportingHAR = true
                                    defer { isExportingHAR = false }
                                    do {
                                        exportedHARURL = try await store.exportCapturesHARFileURL(exchanges: snapshotExchanges)
                                    } catch {
                                        store.errorMessage = "导出 HAR 失败：\(error.localizedDescription)"
                                    }
                                }
                            } label: {
                                Label("导出当前筛选为 HAR 1.2 文件…", systemImage: "square.and.arrow.up")
                            }
                            .disabled(isExportingHAR || filteredExchanges.isEmpty)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel("抓包过滤与 HAR 导出")
                    }
                }
            }
        }
        .sheet(item: $selectedExchange) { item in
            MitmExchangeDetailSheet(summary: item)
        }
        .sheet(
            isPresented: Binding(
                get: { exportedHARURL != nil },
                set: { if !$0 { exportedHARURL = nil } }
            )
        ) {
            if let url = exportedHARURL {
                ActivityShareSheet(items: [url])
                    .presentationDetents([.medium, .large])
            }
        }
        .task {
            if store.isConnected && store.mitmSettings.enableCapture {
                await store.refreshMitmCaptures(searchText: searchText)
            }
        }
    }

    private var scopePillBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                scopeChip("all", "全部")
                scopeChip("2xx", "2xx 成功")
                scopeChip("3xx", "3xx 重定向")
                scopeChip("error", "4xx / 5xx")
                scopeChip("rewritten", "已改写")
            }
        }
    }

    private func scopeChip(_ key: String, _ title: String) -> some View {
        let active = (scopeFilter == key)
        return Button {
            scopeFilter = key
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .frame(minHeight: 34)
                .background(active ? Color.accentColor : Color(.secondarySystemGroupedBackground), in: Capsule())
                .foregroundStyle(active ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    private func requestCell(_ ex: ConcordMitmExchangeSummary) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(ex.method)
                    .font(.caption2.monospaced().weight(.bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(methodTint(ex.method).opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(methodTint(ex.method))

                statusPill(ex.status)

                if ex.rewritten == true {
                    Text("已改写")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.purple.opacity(0.15), in: Capsule())
                        .foregroundStyle(.purple)
                }

                Spacer()

                Text("\(ByteFormatter.formatBytes(ex.responseSize)) · \(ex.duration) ms")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Text(ex.host)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Text(ex.path)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.vertical, 2)
    }

    private func methodTint(_ m: String) -> Color {
        switch m.uppercased() {
        case "GET": return .blue
        case "POST": return .teal
        case "PUT", "PATCH": return .orange
        case "DELETE": return .red
        default: return .indigo
        }
    }

    private func statusPill(_ code: Int) -> some View {
        let tint: Color = (200..<300).contains(code) ? .green : ((300..<400).contains(code) ? .orange : (code == 0 ? .secondary : .red))
        return Text(code == 0 ? "进行中" : "\(code)")
            .font(.caption.monospacedDigit().weight(.bold))
            .foregroundStyle(tint)
    }
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - 2. Active TCP/UDP Connections (with Local Snapshot Freeze so Global Sparklines Keep Running!)

struct ActiveConnectionsToolView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var filterText = ""
    @State private var hideApple = false
    @State private var frozenSnapshot: [ConcordConnectionItem]?

    private var sourceConnections: [ConcordConnectionItem] {
        frozenSnapshot ?? (store.runtimeSnapshot?.activeConnections ?? [])
    }

    private var filteredConnections: [ConcordConnectionItem] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        return sourceConnections.filter { item in
            if hideApple && item.isAppleDomain { return false }
            return item.matchesSearchQuery(q)
        }
    }

    var body: some View {
        Group {
            if !store.isConnected {
                ContentUnavailableView {
                    Label("VPN 未运行", systemImage: "network.slash")
                } description: {
                    Text("启动 VPN 后可实时查看并发 TCP/UDP 连接、命中规则与出站链路。")
                } actions: {
                    Button("立即启动 VPN") {
                        Task { await store.startTunnel() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isBusy || store.isTransitioning)
                }
            } else {
                List {
                    Section(
                        "\(frozenSnapshot != nil ? "已冻结列表" : "活动连接") (显示 \(filteredConnections.count) / 总并发 \(store.runtimeSnapshot?.openConnectionCount ?? 0))"
                    ) {
                        if filteredConnections.isEmpty {
                            Text("当前没有匹配的活动连接")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(filteredConnections) { conn in
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Text(conn.network.uppercased())
                                            .font(.caption2.monospaced().weight(.bold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background((conn.network.lowercased() == "udp" ? Color.orange : Color.blue).opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                                            .foregroundStyle(conn.network.lowercased() == "udp" ? .orange : .blue)

                                        Text(conn.displayTarget)
                                            .font(.subheadline.weight(.medium))
                                            .lineLimit(1)

                                        Spacer()

                                        Text("↓\(ByteFormatter.formatBytes(conn.download)) ↑\(ByteFormatter.formatBytes(conn.upload))")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }

                                    HStack {
                                        Text("\(conn.rule)\(conn.rulePayload.map { "(\($0))" } ?? "")")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)

                                        Spacer()

                                        Text(conn.chains.reversed().joined(separator: " ▸ "))
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(Color.accentColor)
                                            .lineLimit(1)
                                    }
                                }
                                .padding(.vertical, 2)
                                .swipeActions(edge: .trailing) {
                                    Button("断开", role: .destructive) {
                                        Task {
                                            await store.closeConnection(id: conn.id)
                                            if frozenSnapshot != nil {
                                                frozenSnapshot?.removeAll { $0.id == conn.id }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("活动连接")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $filterText, prompt: "筛选主机名、IP、规则或策略链")
        .toolbar {
            if store.isConnected {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        Button {
                            if frozenSnapshot != nil {
                                frozenSnapshot = nil
                            } else {
                                frozenSnapshot = store.runtimeSnapshot?.activeConnections ?? []
                            }
                        } label: {
                            Image(systemName: frozenSnapshot != nil ? "play.circle.fill" : "pause.circle")
                        }
                        .accessibilityLabel(frozenSnapshot != nil ? "恢复实时刷新" : "冻结当前连接列表")

                        Menu {
                            Toggle("隐藏 Apple / iCloud 连接", isOn: $hideApple)
                            Divider()
                            Button(role: .destructive) {
                                Task {
                                    await store.closeAllConnections()
                                    frozenSnapshot = nil
                                }
                            } label: {
                                Label("断开全部活动连接", systemImage: "xmark.circle")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
        }
    }
}

// MARK: - 3. Core Memory & Traffic Breakdown (`core.stats`)

struct CoreMemoryBreakdownView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var showRawJSON = false

    var body: some View {
        List {
            if !store.isConnected {
                Section {
                    Text("启动 VPN 后可查看隧道扩展进程的组件级物理内存拆解（50 MB 上限）。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("iOS 隧道扩展 50 MB 预算水位") {
                    let mem = store.runtimeSnapshot?.memoryFootprintMB ?? 0
                    LabeledContent("系统物理足迹 (phys_footprint)", value: String(format: "%.2f / 50.0 MB", mem))
                        .monospacedDigit()
                    if let stats = store.coreStatsBreakdown {
                        LabeledContent("常驻集 (RSS)", value: ByteFormatter.formatBytes(Int64(stats.rssBytes)))
                            .monospacedDigit()
                        LabeledContent("可回收空闲缓冲池", value: ByteFormatter.formatBytes(Int64(stats.sharedIdleBytes)))
                            .monospacedDigit()
                    }
                    Button {
                        Task { await store.releaseEngineMemory() }
                    } label: {
                        Label("主动释放空闲缓冲池与内存页", systemImage: "memorychip")
                            .fontWeight(.medium)
                    }
                }

                if let stats = store.coreStatsBreakdown {
                    Section("内核各子系统内存占用") {
                        LabeledContent("主分流规则表 (\(stats.ruleCount) 条)", value: ByteFormatter.formatBytes(Int64(stats.ruleTableBytes)))
                            .monospacedDigit()
                        LabeledContent("DNS 缓存 (\(stats.dnsCacheEntries) 条)", value: ByteFormatter.formatBytes(Int64(stats.dnsCacheBytes)))
                            .monospacedDigit()
                        LabeledContent("并发会话状态", value: "TCP \(stats.openTCP) · UDP \(stats.udpFlows)")
                            .monospacedDigit()
                        LabeledContent("QuickJS 模块脚本引擎", value: ByteFormatter.formatBytes(Int64(stats.quickJsBytes)))
                            .monospacedDigit()
                        LabeledContent("Tailscale Go 运行时堆", value: stats.tailscaleGoBytes == 0 ? "未加载 (0 B)" : ByteFormatter.formatBytes(Int64(stats.tailscaleGoBytes)))
                            .monospacedDigit()
                    }

                    Section {
                        DisclosureGroup("查看 core.stats 原始 JSON", isExpanded: $showRawJSON) {
                            Text(stats.rawPrettyJSON)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
        .navigationTitle("流量与内存统计")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if store.isConnected {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await store.refreshCoreStats() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新内存统计")
                }
            }
        }
        .task {
            if store.isConnected {
                await store.refreshCoreStats()
            }
        }
    }
}

// MARK: - 4. Engine Real-Time Logs

struct EngineLogsToolView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var filterText = ""
    @State private var selectedLevel = "all"

    private var filteredLogs: [ConcordLogEntry] {
        let all = (store.runtimeSnapshot?.recentLogs ?? []).reversed()
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        return all.filter { entry in
            let levelOk = (selectedLevel == "all") || (entry.normalizedLevel == selectedLevel)
            let queryOk = q.isEmpty || entry.text.localizedCaseInsensitiveContains(q)
            return levelOk && queryOk
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("日志级别", selection: $selectedLevel) {
                Text("全部").tag("all")
                Text("Debug").tag("debug")
                Text("Info").tag("info")
                Text("Warn").tag("warning")
                Text("Error").tag("error")
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            List {
                if filteredLogs.isEmpty {
                    Text(store.isConnected ? "暂无匹配的日志记录" : "VPN 未运行")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredLogs) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(entry.level.uppercased())
                                    .font(.caption2.monospaced().weight(.bold))
                                    .foregroundStyle(logColor(entry.normalizedLevel))
                                Spacer()
                                if entry.time > 0 {
                                    Text(Date(timeIntervalSince1970: TimeInterval(entry.time) / 1000.0).formatted(date: .omitted, time: .standard))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            Text(entry.text)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("日志")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $filterText, prompt: "搜索日志关键字")
        .toolbar {
            if store.isConnected {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            let text = filteredLogs.reversed().map { "[\($0.level.uppercased())] \($0.text)" }.joined(separator: "\n")
                            UIPasteboard.general.string = text
                            store.showBanner("已复制 \(filteredLogs.count) 条日志")
                        } label: {
                            Label("复制日志文本", systemImage: "doc.on.doc")
                        }

                        Button(role: .destructive) {
                            Task { await store.clearTunnelLogs() }
                        } label: {
                            Label("清空日志缓冲", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
    }

    private func logColor(_ normalizedLevel: String) -> Color {
        switch normalizedLevel {
        case "error": return .red
        case "warning": return .orange
        case "debug": return .secondary
        default: return .blue
        }
    }
}

// MARK: - 5. Network Diagnostics

struct SurgeNetworkDiagnosticsView: View {
    @EnvironmentObject private var store: ConcordStore

    var body: some View {
        List {
            if !store.isConnected {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("需先启动 VPN 才能运行网络诊断", systemImage: "info.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text("启动 VPN 后，将自动检测扩展 50 MB 物理内存水位、内置加密 DNS 延迟、当前生效出站策略连通性、公网出口 IP 与 Tailscale 状态。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button {
                            Task { await store.startTunnel() }
                        } label: {
                            Text(store.isBusy || store.isTransitioning ? store.statusTitle : "立即启动 VPN")
                                .fontWeight(.semibold)
                        }
                        .disabled(store.isBusy || store.isTransitioning)
                    }
                    .padding(.vertical, 4)
                }
            } else {
                Section {
                    Button {
                        Task { await store.runNetworkDiagnostics() }
                    } label: {
                        HStack {
                            Label(store.isRunningDiagnostics ? "正在执行诊断…" : "开始全面网络诊断", systemImage: "stethoscope")
                                .fontWeight(.semibold)
                            Spacer()
                            if store.isRunningDiagnostics {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(store.isRunningDiagnostics)
                } footer: {
                    Text("依次测试扩展内存水位、内置加密 DNS 解析延迟、当前生效策略（含直连/全局/规则模式）连通性、公网出口 IP 与 Tailscale 状态。")
                }
            }

            if !store.diagnosticSteps.isEmpty {
                Section("诊断结果") {
                    ForEach(store.diagnosticSteps) { step in
                        HStack(alignment: .top, spacing: 10) {
                            stepStatusIcon(step.state)
                                .padding(.top, 2)

                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(step.title)
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                    if let lat = step.latencyText {
                                        Text(lat)
                                            .font(.caption.monospacedDigit().weight(.bold))
                                            .foregroundStyle(step.state == .failed ? .red : .secondary)
                                    }
                                }
                                Text(step.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }

                Section {
                    Button {
                        let report = store.diagnosticSteps
                            .map { "[\($0.state)] \($0.title): \($0.detail) (\($0.latencyText ?? "-"))" }
                            .joined(separator: "\n")
                        UIPasteboard.general.string = report
                        store.showBanner("已复制诊断报告")
                    } label: {
                        Label("复制诊断报告文本", systemImage: "doc.on.doc")
                    }
                }
            }
        }
        .navigationTitle("网络诊断")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if store.isConnected && store.diagnosticSteps.isEmpty {
                await store.runNetworkDiagnostics()
            }
        }
    }

    @ViewBuilder
    private func stepStatusIcon(_ state: DiagnosticStepResult.State) -> some View {
        switch state {
        case .running:
            ProgressView().controlSize(.small)
        case .ok:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .warning:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        }
    }
}

// MARK: - 6. DNS Lookup & Fake-IP Tool

struct DnsLookupToolView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var domain = "www.apple.com"
    @State private var qtype = "A"
    @State private var result: ConcordDnsQueryResult?
    @State private var queryLatencyMs: Int?
    @State private var isQuerying = false

    private let commonTypes = ["A", "AAAA", "HTTPS", "CNAME", "TXT"]
    private let extraTypes = ["MX", "NS", "SRV", "SVCB", "PTR", "SOA", "CAA"]

    var body: some View {
        Form {
            if !store.isConnected {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(.orange)
                        Text("需先启动 VPN 隧道才能通过内置加密 DNS 引擎执行实时解析。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("启动") {
                            Task { await store.startTunnel() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(store.isBusy || store.isTransitioning)
                    }
                }
            }

            Section("内置 DNS 引擎实时解析") {
                TextField("输入域名（或粘贴 URL 自动提取主机名）", text: $domain)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .font(.subheadline.monospaced())
                    .onSubmit {
                        if store.isConnected && !isQuerying && !domain.trimmingCharacters(in: .whitespaces).isEmpty {
                            Task { await runLookup() }
                        }
                    }

                HStack(spacing: 8) {
                    Picker("常用记录类型", selection: Binding(
                        get: { commonTypes.contains(qtype) ? qtype : "A" },
                        set: { qtype = $0 }
                    )) {
                        ForEach(commonTypes, id: \.self) { t in
                            Text(t).tag(t)
                        }
                    }
                    .pickerStyle(.segmented)

                    Menu {
                        Section("常用记录") {
                            ForEach(commonTypes, id: \.self) { t in
                                Button {
                                    qtype = t
                                } label: {
                                    HStack {
                                        Text(t)
                                        if qtype == t { Image(systemName: "checkmark") }
                                    }
                                }
                            }
                        }
                        Section("高级记录") {
                            ForEach(extraTypes, id: \.self) { t in
                                Button {
                                    qtype = t
                                } label: {
                                    HStack {
                                        Text(t)
                                        if qtype == t { Image(systemName: "checkmark") }
                                    }
                                }
                            }
                        }
                    } label: {
                        Text(extraTypes.contains(qtype) ? qtype : "更多")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                extraTypes.contains(qtype) ? Color.accentColor : Color(.tertiarySystemFill),
                                in: Capsule()
                            )
                            .foregroundStyle(extraTypes.contains(qtype) ? .white : .primary)
                    }
                    .buttonStyle(.borderless)
                }

                Button {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    Task { await runLookup() }
                } label: {
                    HStack {
                        Label("执行 DNS 查询 (\(qtype))", systemImage: "magnifyingglass")
                            .fontWeight(.semibold)
                        Spacer()
                        if isQuerying {
                            ProgressView()
                        }
                    }
                }
                .disabled(!store.isConnected || isQuerying || domain.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if let res = result {
                let flags = [
                    res.authenticData ? "DNSSEC (AD)" : nil,
                    res.truncated ? "TC (截断)" : nil
                ].compactMap { $0 }.joined(separator: " · ")

                Section("应答记录 (\(res.rcodeName)\(queryLatencyMs.map { " · \($0) ms" } ?? "")\(flags.isEmpty ? "" : " · \(flags)"))") {
                    if res.answers.isEmpty {
                        Text("未返回 Answer 记录")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(res.answers) { rec in
                            dnsRecordRow(rec, tint: .cyan)
                        }
                    }
                }

                if !res.authorities.isEmpty {
                    Section("权威记录 (Authority · \(res.authorities.count))") {
                        ForEach(res.authorities) { rec in
                            dnsRecordRow(rec, tint: .indigo)
                        }
                    }
                }
            }

            if store.isConnected {
                Section("缓存维护") {
                    Button {
                        Task { await store.flushDNSCache() }
                    } label: {
                        Label("清空 DNS 缓存与 Fake-IP 映射表", systemImage: "trash.slash")
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("DNS 查询")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func dnsRecordRow(_ rec: ConcordDnsRecord, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(rec.recordTypeName)
                    .font(.caption2.monospaced().weight(.bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(tint)
                Text(rec.name)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Text("TTL \(rec.ttl)s")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            Text(rec.data)
                .font(.subheadline.monospaced().weight(.medium))
                .textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }

    private func runLookup() async {
        isQuerying = true
        defer { isQuerying = false }
        let start = Date()
        do {
            let ans = try await store.queryDNS(domain: domain, qtype: qtype)
            queryLatencyMs = Int(Date().timeIntervalSince(start) * 1000)
            result = ans
        } catch {
            store.errorMessage = "DNS 查询失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - 7. Effective Rules Browser

struct RulesBrowserView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var searchText = ""

    private var filteredRules: [(Int, ConcordRuleEntry)] {
        let indexed = Array(store.effectiveRules.enumerated())
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return Array(indexed.prefix(300)) }
        return indexed.filter { _, rule in
            rule.type.localizedCaseInsensitiveContains(q)
                || rule.payload.localizedCaseInsensitiveContains(q)
                || rule.target.localizedCaseInsensitiveContains(q)
        }
        .prefix(300)
        .map { $0 }
    }

    var body: some View {
        Group {
            if !store.isConnected {
                ContentUnavailableView {
                    Label("VPN 未运行", systemImage: "list.number")
                } description: {
                    Text("启动 VPN 后可检索当前配置与模块合并后的生效规则表。")
                } actions: {
                    Button("立即启动 VPN") {
                        Task { await store.startTunnel() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isBusy || store.isTransitioning)
                }
            } else {
                List {
                    Section("生效规则 (共 \(store.effectiveRules.count) 条，展示前 \(filteredRules.count) 条)") {
                        ForEach(filteredRules, id: \.0) { idx, rule in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("#\(idx + 1)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                    Text(rule.type)
                                        .font(.caption2.monospaced().weight(.bold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                                        .foregroundStyle(.orange)
                                    Spacer()
                                    Text(rule.target)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                                if !rule.payload.isEmpty {
                                    Text(rule.payload)
                                        .font(.footnote.monospaced())
                                        .textSelection(.enabled)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
        }
        .navigationTitle("生效规则表")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "筛选域名、CIDR、类型或目标策略")
        .toolbar {
            if store.isConnected {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await store.refreshEffectiveRules() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新规则表")
                }
            }
        }
        .task {
            if store.isConnected {
                await store.refreshEffectiveRules()
            }
        }
    }
}

// MARK: - 8. External Providers Tool View

struct ProvidersToolView: View {
    @EnvironmentObject private var store: ConcordStore

    var body: some View {
        List {
            Section("外部资源 (\(store.providers.count))") {
                ForEach(store.providers) { provider in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(provider.name)
                                    .font(.subheadline.weight(.semibold))
                                Text(provider.isRuleProvider ? "RULE" : "PROXY")
                                    .font(.caption2.monospaced().weight(.bold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color(.tertiarySystemFill), in: Capsule())
                                    .foregroundStyle(.secondary)
                            }
                            Text("\((provider.vehicleType ?? "HTTP").uppercased()) · \(provider.count ?? 0) \(provider.itemUnitLabel)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("立即更新") {
                            Task { await store.updateProvider(name: provider.name) }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.semibold))
                    }
                }
            }
        }
        .navigationTitle("外部资源")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if store.isConnected {
                await store.refreshProviders()
            }
        }
    }
}
