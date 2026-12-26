import SwiftUI
import UIKit

struct ActivityView: View {
    @EnvironmentObject private var store: ConcordStore

    enum Mode: String, CaseIterable {
        case connections = "活跃连接"
        case logs = "内核日志"
    }

    @State private var mode: Mode = .connections
    @State private var filterText: String = ""
    @State private var selectedLogLevel: String = "all"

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
                Picker("视图", selection: $mode) {
                    ForEach(Mode.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                if !store.isConnected {
                    ContentUnavailableView(
                        "隧道未连接",
                        systemImage: "waveform.slash",
                        description: Text("启动隧道后可实时查看所有 TCP/UDP 分流连接、规则命中链路及 Concord 内核日志。")
                    )
                } else {
                    switch mode {
                    case .connections:
                        connectionsList
                    case .logs:
                        logsList
                    }
                }
            }
            .navigationTitle("实时活动")
            .searchable(text: $filterText, prompt: mode == .connections ? "搜索域名、规则或出站节点" : "搜索日志关键字")
            .toolbar {
                if store.isConnected {
                    ToolbarItem(placement: .topBarTrailing) {
                        switch mode {
                        case .connections:
                            Button(role: .destructive) {
                                Task { await store.closeAllConnections() }
                            } label: {
                                Label("全部断开", systemImage: "xmark.circle")
                            }
                            .disabled((store.runtimeSnapshot?.activeConnections.isEmpty ?? true))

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
                                    Label("复制当前日志", systemImage: "doc.on.doc")
                                }

                                Button(role: .destructive) {
                                    Task { await store.clearTunnelLogs() }
                                } label: {
                                    Label("清空缓冲日志", systemImage: "trash")
                                }
                            } label: {
                                Label("日志操作", systemImage: "line.3.horizontal.decrease.circle")
                            }
                        }
                    }
                }
            }
        }
    }

    private var connectionsList: some View {
        List {
            Section("活跃连接 (\(store.runtimeSnapshot?.openConnectionCount ?? 0))") {
                if filteredConnections.isEmpty {
                    Text("当前没有匹配的活跃连接")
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

    private var logsList: some View {
        List {
            Section("内核日志 (\(filteredLogs.count))") {
                if filteredLogs.isEmpty {
                    Text("暂无日志记录")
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
