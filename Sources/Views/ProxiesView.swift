import SwiftUI

/// Surge 6-inspired Policy Group & Compact 2-Column Node Grid View
struct ProxiesView: View {
    @EnvironmentObject private var store: ConcordStore
    @AppStorage("concord.policy.compactGrid") private var useCompactGrid: Bool = true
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
                        Label("隧道尚未运行", systemImage: "arrow.triangle.branch")
                    } description: {
                        Text("启动 Concord 后即可切换策略组节点、并发测试延迟与更新外部节点集。")
                    } actions: {
                        Button("立即启动隧道") {
                            Task { await store.startTunnel() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else if visibleGroups.isEmpty {
                    ContentUnavailableView(
                        "暂无可见策略组",
                        systemImage: "tray",
                        description: Text("请检查当前订阅配置，或在右上角菜单开启「显示隐藏策略组」。")
                    )
                } else {
                    ScrollView {
                        VStack(spacing: 14) {
                            groupSelectorStrip

                            if let group = activeGroup {
                                activeGroupSection(group)
                            }

                            if !store.providers.isEmpty {
                                providersCard
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 28)
                    }
                    .background(Color(.systemGroupedBackground))
                    .searchable(text: $searchText, prompt: "筛选节点名称")
                }
            }
            .navigationTitle("策略")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if store.isConnected {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            useCompactGrid.toggle()
                        } label: {
                            Image(systemName: useCompactGrid ? "list.bullet" : "square.grid.2x2")
                        }
                        .accessibilityLabel(useCompactGrid ? "切换为列表视图" : "切换为双列紧凑视图")
                    }

                    ToolbarItem(placement: .topBarTrailing) {
                        HStack(spacing: 12) {
                            if let group = activeGroup {
                                if store.testingGroupNames.contains(group.name) {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Button {
                                        Task { await store.testGroupDelays(group: group) }
                                    } label: {
                                        Image(systemName: "bolt.horizontal.fill")
                                    }
                                    .accessibilityLabel("当前策略组测速")
                                }
                            }

                            Menu {
                                Button {
                                    Task {
                                        await store.refreshProxyGroups()
                                        await store.refreshProviders()
                                    }
                                } label: {
                                    Label("刷新策略数据", systemImage: "arrow.clockwise")
                                }
                                Toggle("显示隐藏策略组", isOn: $showHiddenGroups)
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }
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

    private var groupSelectorStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(visibleGroups) { group in
                    let isSelected = (activeGroup?.name == group.name)
                    Button {
                        selectedGroupName = group.name
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                Text(group.name)
                                    .font(.subheadline.weight(.semibold))
                                Text(group.type.uppercased())
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .opacity(0.75)
                            }
                            Text(group.now ?? "自动均衡")
                                .font(.caption2)
                                .lineLimit(1)
                                .opacity(0.9)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            isSelected ? Color.accentColor : Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private func activeGroupSection(_ group: ConcordGroupInfo) -> some View {
        let members = filteredMembers(for: group)
        let isSelectable = (group.type.lowercased() == "select" || group.type.lowercased() == "smart")

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(group.name) · \(members.count) 节点")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !isSelectable {
                    Text("自动测速组（点按节点单测延迟）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if useCompactGrid {
                let cols = [
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10)
                ]
                LazyVGrid(columns: cols, spacing: 10) {
                    ForEach(members, id: \.self) { member in
                        compactNodeCard(member: member, group: group, isSelectable: isSelectable)
                    }
                }
            } else {
                VStack(spacing: 8) {
                    ForEach(members, id: \.self) { member in
                        listNodeRow(member: member, group: group, isSelectable: isSelectable)
                    }
                }
            }
        }
    }

    private func compactNodeCard(member: String, group: ConcordGroupInfo, isSelectable: Bool) -> some View {
        let isCurrent = (group.now == member)
        let proto = nodeTypeMap[member]?.uppercased() ?? "NODE"

        return Button {
            if isSelectable {
                Task { await store.selectProxy(group: group.name, proxy: member) }
            } else {
                Task { await store.testSingleProxyDelay(proxyName: member, testURL: group.testUrl) }
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 4) {
                    Text(member)
                        .font(.footnote.weight(isCurrent ? .bold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 2)
                    if isCurrent {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    }
                }

                HStack {
                    Text(proto)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    delayText(for: member)
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, minHeight: 68, alignment: .topLeading)
            .background(
                Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 13, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(isCurrent ? Color.accentColor : Color.clear, lineWidth: 1.6)
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                Task { await store.testSingleProxyDelay(proxyName: member, testURL: group.testUrl) }
            } label: {
                Label("测试此节点延迟", systemImage: "bolt.fill")
            }
        }
    }

    private func listNodeRow(member: String, group: ConcordGroupInfo, isSelectable: Bool) -> some View {
        let isCurrent = (group.now == member)
        let proto = nodeTypeMap[member]?.uppercased() ?? "NODE"

        return Button {
            if isSelectable {
                Task { await store.selectProxy(group: group.name, proxy: member) }
            } else {
                Task { await store.testSingleProxyDelay(proxyName: member, testURL: group.testUrl) }
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isCurrent ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary.opacity(0.35))
                VStack(alignment: .leading, spacing: 2) {
                    Text(member)
                        .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                        .foregroundStyle(.primary)
                    Text(proto)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                delayText(for: member)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var providersCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("外部节点集 (Proxy Providers · \(store.providers.count))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(store.providers) { provider in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(provider.name)
                            .font(.subheadline.weight(.medium))
                        Text("\(provider.vehicleType ?? provider.type ?? "HTTP") · \(provider.count ?? 0) 节点")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        Task { await store.updateProvider(name: provider.name) }
                    } label: {
                        Label("同步", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(12)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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
    private func delayText(for proxyName: String) -> some View {
        if let val = store.nodeDelays[proxyName] {
            if val > 0 {
                let tint: Color = val < 180 ? .green : (val < 450 ? .orange : .red)
                Text("\(val) ms")
                    .font(.caption2.monospacedDigit().weight(.bold))
                    .foregroundStyle(tint)
            } else {
                Text(val == -1 ? "超时" : "失败")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.red)
            }
        } else {
            Text("—")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }
}
