import SwiftUI

struct ProxiesView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var selectedGroupName: String = ""
    @State private var showHiddenGroups: Bool = false
    @State private var searchText: String = ""

    private var visibleGroups: [ConcordGroupInfo] {
        guard let pg = store.proxyGroups else { return [] }
        let byName = Dictionary(uniqueKeysWithValues: pg.groups.map { ($0.name, $0) })
        var ordered: [ConcordGroupInfo] = pg.order.compactMap { byName[$0] }
        for g in pg.groups where !ordered.contains(where: { $0.name == g.name }) {
            ordered.append(g)
        }
        return ordered.filter { showHiddenGroups || !$0.hidden }
    }

    private var activeGroup: ConcordGroupInfo? {
        if let match = visibleGroups.first(where: { $0.name == selectedGroupName }) {
            return match
        }
        return visibleGroups.first
    }

    private var nodeTypeMap: [String: String] {
        var map: [String: String] = [:]
        if let pg = store.proxyGroups {
            for n in pg.nodes {
                map[n.name] = n.type
            }
            for g in pg.groups {
                map[g.name] = g.type
            }
        }
        return map
    }

    var body: some View {
        NavigationStack {
            Group {
                if !store.isConnected {
                    ContentUnavailableView {
                        Label("隧道尚未连接", systemImage: "network.slash")
                    } description: {
                        Text("启动 Concord 隧道后即可实时切换策略组节点、并发测试 URL 延迟与更新 Proxy Providers。")
                    } actions: {
                        Button("立即启动隧道") {
                            Task { await store.startTunnel() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else if visibleGroups.isEmpty {
                    ContentUnavailableView(
                        "暂无可用策略组",
                        systemImage: "tray",
                        description: Text("当前配置未定义可展示的策略组，请检查配置文件或点击右上角刷新。")
                    )
                } else {
                    List {
                        Section {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(visibleGroups) { group in
                                        let isSelected = (activeGroup?.name == group.name)
                                        Button {
                                            selectedGroupName = group.name
                                        } label: {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(group.name)
                                                    .font(.subheadline.weight(.semibold))
                                                Text("\(group.type.uppercased()) · \(group.now ?? "自动")")
                                                    .font(.caption2)
                                                    .lineLimit(1)
                                            }
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 8)
                                            .background(
                                                isSelected ? Color.accentColor : Color(.tertiarySystemFill),
                                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            )
                                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                        .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))

                        if let group = activeGroup {
                            Section {
                                let members = filteredMembers(for: group)
                                let isSelectable = (group.type.lowercased() == "select" || group.type.lowercased() == "smart")
                                ForEach(members, id: \.self) { member in
                                    let isCurrent = (group.now == member)
                                    Button {
                                        if isSelectable {
                                            Task { await store.selectProxy(group: group.name, proxy: member) }
                                        } else {
                                            Task { await store.testSingleProxyDelay(proxyName: member, testURL: group.testUrl) }
                                        }
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: isCurrent ? "checkmark.circle.fill" : "circle")
                                                .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary.opacity(0.4))
                                                .font(.body.weight(.semibold))

                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(member)
                                                    .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                                    .foregroundStyle(.primary)
                                                if let proto = nodeTypeMap[member] {
                                                    Text(proto.uppercased())
                                                        .font(.caption2.monospaced())
                                                        .foregroundStyle(.secondary)
                                                }
                                            }

                                            Spacer()

                                            delayBadge(for: member)
                                        }
                                        .frame(minHeight: 38)
                                    }
                                    .swipeActions(edge: .trailing) {
                                        Button("测速") {
                                            Task { await store.testSingleProxyDelay(proxyName: member, testURL: group.testUrl) }
                                        }
                                        .tint(.blue)
                                    }
                                }
                            } header: {
                                HStack {
                                    Text("\(group.name) (\(group.all?.count ?? 0))")
                                    Spacer()
                                    if store.testingGroupNames.contains(group.name) {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Button {
                                            Task { await store.testGroupDelays(group: group) }
                                        } label: {
                                            Label("整组测速", systemImage: "bolt.horizontal.fill")
                                                .font(.caption.weight(.semibold))
                                        }
                                    }
                                }
                            }
                        }

                        if !store.providers.isEmpty {
                            Section("Proxy Providers (\(store.providers.count))") {
                                ForEach(store.providers) { provider in
                                    HStack {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(provider.name)
                                                .font(.subheadline.weight(.medium))
                                            Text("\(provider.vehicleType ?? provider.type ?? "HTTP") · \(provider.count ?? 0) 个节点")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Button {
                                            Task { await store.updateProvider(name: provider.name) }
                                        } label: {
                                            Label("更新", systemImage: "arrow.triangle.2.circlepath")
                                                .labelStyle(.iconOnly)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                }
                            }
                        }
                    }
                    .searchable(text: $searchText, prompt: "筛选节点名称")
                }
            }
            .navigationTitle("策略与节点")
            .toolbar {
                if store.isConnected {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button {
                                Task {
                                    await store.refreshProxyGroups()
                                    await store.refreshProviders()
                                }
                            } label: {
                                Label("刷新策略组", systemImage: "arrow.clockwise")
                            }

                            Toggle("显示隐藏策略组", isOn: $showHiddenGroups)
                        } label: {
                            Label("更多", systemImage: "ellipsis.circle")
                        }
                    }
                }
            }
            .task {
                if store.isConnected {
                    await store.refreshProxyGroups()
                    await store.refreshProviders()
                }
            }
        }
    }

    private func filteredMembers(for group: ConcordGroupInfo) -> [String] {
        let all = group.all ?? []
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        return all.filter { $0.localizedCaseInsensitiveContains(q) }
    }

    @ViewBuilder
    private func delayBadge(for proxyName: String) -> some View {
        if let val = store.nodeDelays[proxyName] {
            if val > 0 {
                let tint: Color = val < 180 ? .green : (val < 450 ? .orange : .red)
                Text("\(val) ms")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(tint.opacity(0.14), in: Capsule())
                    .foregroundStyle(tint)
            } else {
                Text(val == -1 ? "超时" : "失败")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.red.opacity(0.14), in: Capsule())
                    .foregroundStyle(.red)
            }
        } else {
            Text("—")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }
}
