import SwiftUI
import UIKit

/// Surge 6-inspired unified Requests & Diagnostics hub:
/// Combines Active TCP/UDP Connections, Live MITM HTTP Captures, and Engine Logs in one tab.
struct ActivityView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var filterText: String = ""
    @State private var selectedLogLevel: String = "all"
    @State private var selectedExchange: ConcordMitmExchangeSummary?

    private var filteredConnections: [ConcordConnectionItem] {
        let all = store.runtimeSnapshot?.activeConnections ?? []
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        return all.filter { item in
            item.displayTarget.localizedCaseInsensitiveContains(q)
                || item.rule.localizedCaseInsensitiveContains(q)
                || item.chains.joined(separator: " ").localizedCaseInsensitiveContains(q)
        }
    }

    private var filteredLogs: [ConcordLogEntry] {
        let all = (store.runtimeSnapshot?.recentLogs ?? []).reversed()
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        return all.filter { entry in
            let levelMatch = (selectedLogLevel == "all") || (entry.level.lowercased() == selectedLogLevel)
            let textMatch = q.isEmpty || entry.text.localizedCaseInsensitiveContains(q)
            return levelMatch && textMatch
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("诊断视图", selection: $store.requestsSubTab) {
                    ForEach(RequestsSubTab.allCases, id: \.self) { sub in
                        Text(sub.rawValue).tag(sub)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                if !store.isConnected {
                    ContentUnavailableView(
                        "隧道未运行",
                        systemImage: "waveform.slash",
                        description: Text("启动 Concord 后可在此统一检索 TCP/UDP 请求链路、MITM 解密抓包报文与内核实时日志。")
                    )
                } else {
                    switch store.requestsSubTab {
                    case .connections:
                        connectionsList
                    case .captures:
                        capturesList
                    case .logs:
                        logsList
                    }
                }
            }
            .navigationTitle("请求与抓包")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $filterText, prompt: searchPrompt)
            .onSubmit(of: .search) {
                if store.requestsSubTab == .captures {
                    Task { await store.refreshMitmCaptures(searchText: filterText) }
                }
            }
            .toolbar {
                if store.isConnected {
                    ToolbarItem(placement: .topBarTrailing) {
                        toolbarMenu
                    }
                }
            }
            .sheet(item: $selectedExchange) { item in
                MitmExchangeDetailSheet(summary: item)
            }
        }
    }

    private var searchPrompt: String {
        switch store.requestsSubTab {
        case .connections: return "搜索目标主机、规则或代理链"
        case .captures: return "筛选抓包 URL / Host / 方法"
        case .logs: return "搜索日志内容"
        }
    }

    @ViewBuilder
    private var toolbarMenu: some View {
        switch store.requestsSubTab {
        case .connections:
            Button(role: .destructive) {
                Task { await store.closeAllConnections() }
            } label: {
                Label("断开全部", systemImage: "xmark.circle")
            }
            .disabled((store.runtimeSnapshot?.activeConnections.isEmpty ?? true))

        case .captures:
            HStack(spacing: 12) {
                Button {
                    Task { await store.refreshMitmCaptures(searchText: filterText) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("刷新抓包列表")
            }

        case .logs:
            Menu {
                Picker("日志级别", selection: $selectedLogLevel) {
                    Text("全部级别").tag("all")
                    Text("Error").tag("error")
                    Text("Warning").tag("warning")
                    Text("Info").tag("info")
                    Text("Debug").tag("debug")
                }

                Button {
                    let joined = filteredLogs.reversed().map { "[\($0.level.uppercased())] \($0.text)" }.joined(separator: "\n")
                    UIPasteboard.general.string = joined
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
                Image(systemName: "line.3.horizontal.decrease.circle")
            }
        }
    }

    // MARK: - 1. Active Connections

    private var connectionsList: some View {
        List {
            Section("活跃连接 (\(store.runtimeSnapshot?.openConnectionCount ?? 0))") {
                if filteredConnections.isEmpty {
                    Text("暂无匹配的活跃连接")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredConnections) { conn in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(conn.network.uppercased())
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.blue.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                                    .foregroundStyle(.blue)

                                Text(conn.displayTarget)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)

                                Spacer()

                                Text("↓ \(ByteFormatter.formatBytes(conn.download))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }

                            HStack {
                                Text("\(conn.rule)\(conn.rulePayload.map { "(\($0))" } ?? "")")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)

                                Spacer()

                                Text(conn.chains.reversed().joined(separator: " → "))
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(Color.accentColor)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 2)
                        .swipeActions(edge: .trailing) {
                            Button("断开", role: .destructive) {
                                Task { await store.closeConnection(id: conn.id) }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 2. Live MITM HTTP Captures

    @ViewBuilder
    private var capturesList: some View {
        if !store.mitmSettings.enableCapture {
            ContentUnavailableView {
                Label("HTTP 抓包未开启", systemImage: "pause.circle")
            } description: {
                Text("为保护 PacketTunnel 50 MB 内存预算，HTTP 报文缓存默认按需开启。")
            } actions: {
                Button("开启 HTTP 抓包与 MitM") {
                    store.mitmSettings.enableCapture = true
                    store.mitmSettings.enableMitm = true
                    Task {
                        await store.hotReloadTunnelIfConnected()
                        await store.refreshMitmCaptures(searchText: filterText)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        } else {
            List {
                if let answer = store.mitmCaptureAnswer, !answer.exchanges.isEmpty {
                    Section("已捕获报文 (匹配 \(answer.matched) / 缓存 \(answer.held))") {
                        ForEach(answer.exchanges) { ex in
                            Button {
                                selectedExchange = ex
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(ex.method)
                                            .font(.caption.monospaced().weight(.bold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.blue.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                                            .foregroundStyle(.blue)

                                        captureStatusBadge(ex.status)

                                        if ex.rewritten == true {
                                            Text("已改写")
                                                .font(.system(size: 10, weight: .semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.purple.opacity(0.15), in: Capsule())
                                                .foregroundStyle(.purple)
                                        }

                                        Spacer()

                                        Text("\(ex.duration) ms")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }

                                    Text(ex.host)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)

                                    Text(ex.path)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                } else {
                    Section {
                        Text("暂未捕获到匹配的 HTTP/HTTPS 报文，访问已配置的 MitM 主机名后下拉刷新即可查看。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 6)
                    }
                }
            }
            .refreshable {
                await store.refreshMitmCaptures(searchText: filterText)
            }
            .task {
                await store.refreshMitmCaptures(searchText: filterText)
            }
        }
    }

    private func captureStatusBadge(_ code: Int) -> some View {
        let tint: Color = (200..<300).contains(code) ? .green : ((300..<400).contains(code) ? .orange : (code == 0 ? .secondary : .red))
        return Text(code == 0 ? "进行中" : "\(code)")
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(tint)
    }

    // MARK: - 3. Engine Logs

    private var logsList: some View {
        List {
            Section("实时日志 (\(filteredLogs.count))") {
                if filteredLogs.isEmpty {
                    Text("暂无匹配的日志")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredLogs) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(entry.level.uppercased())
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(logColor(entry.level))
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
    }

    private func logColor(_ level: String) -> Color {
        switch level.lowercased() {
        case "error": return .red
        case "warning", "warn": return .orange
        case "debug": return .secondary
        default: return .blue
        }
    }
}
