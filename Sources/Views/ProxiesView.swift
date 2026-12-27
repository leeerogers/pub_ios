import SwiftUI
import UIKit

/// Surge 6.11 `SGUProxySelectViewController` Policy Tab:
/// - Top horizontal group category filter strip (`全部策略组` + individual group pills)
/// - 3 Surge Display Modes: `双列卡片` (`SGUProxySelectCardViewTile`), `大尺寸卡片` (`SGUProxySelectCardCellView`), `列表视图` (`SGUProxySelectTableCell`)
/// - Collapsible group headers (`SGUProxySelectHeaderView`) with per-group latency benchmark & `测试全部`
/// - Regional flag badges, color-coded latency boxes (`delayBox`), and Surge long-press `contextMenu`
struct ProxiesView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var selectedGroupFilter: String = "__all__"
    @State private var collapsedGroupNames: Set<String> = []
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

    private var displayedGroups: [ConcordGroupInfo] {
        if selectedGroupFilter == "__all__" {
            return visibleGroups
        }
        let match = visibleGroups.filter { $0.name == selectedGroupFilter }
        return match.isEmpty ? visibleGroups : match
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
                        Label("隧道尚未运行", systemImage: "point.3.connected.trianglepath.dotted")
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
                        "当前配置中没有策略组",
                        systemImage: "tray",
                        description: Text("请检查订阅配置文件，或在右上角菜单开启「显示隐藏策略组」。")
                    )
                } else {
                    ScrollView {
                        VStack(spacing: 16) {
                            categoryPillBar

                            ForEach(displayedGroups) { group in
                                policyGroupSection(group)
                            }

                            if !store.providers.isEmpty {
                                providersSection
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 28)
                    }
                    .background(Color(.systemGroupedBackground))
                    .searchable(text: $searchText, prompt: "筛选策略或节点名称")
                }
            }
            .navigationTitle("策略组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if store.isConnected {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            Picker("视图样式", selection: Binding(
                                get: { store.homeSettings.policyDisplayMode },
                                set: { mode in
                                    store.homeSettings.policyDisplayMode = mode
                                    store.saveState()
                                }
                            )) {
                                ForEach(PolicyDisplayMode.allCases) { mode in
                                    Label(mode.title, systemImage: mode.iconName).tag(mode)
                                }
                            }
                        } label: {
                            Image(systemName: store.homeSettings.policyDisplayMode.iconName)
                        }
                        .accessibilityLabel("切换策略视图样式")
                    }

                    ToolbarItem(placement: .topBarTrailing) {
                        HStack(spacing: 12) {
                            if store.isTestingAllGroups {
                                ProgressView().controlSize(.small)
                            } else {
                                Button {
                                    Task { await store.testAllVisibleGroups() }
                                } label: {
                                    Image(systemName: "speedometer")
                                }
                                .accessibilityLabel("测试全部策略组延迟")
                            }

                            Menu {
                                Button {
                                    Task { await store.testAllVisibleGroups() }
                                } label: {
                                    Label("测试全部策略延迟", systemImage: "bolt.horizontal.fill")
                                }

                                Button {
                                    Task {
                                        await store.refreshProxyGroups()
                                        await store.refreshProviders()
                                    }
                                } label: {
                                    Label("刷新策略列表", systemImage: "arrow.clockwise")
                                }

                                Divider()

                                Button {
                                    if collapsedGroupNames.count == visibleGroups.count {
                                        collapsedGroupNames.removeAll()
                                    } else {
                                        collapsedGroupNames = Set(visibleGroups.map(\.name))
                                    }
                                } label: {
                                    Label(
                                        collapsedGroupNames.count == visibleGroups.count ? "展开全部策略组" : "收起全部策略组",
                                        systemImage: "rectangle.compress.vertical"
                                    )
                                }

                                Toggle("显示隐藏策略组", isOn: $showHiddenGroups)
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }
                            .accessibilityLabel("更多策略选项")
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

    // MARK: - Surge 6 Top Category Pill Strip (`SGUProxySelectCategoryScrollView`)

    private var categoryPillBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                categoryPill(
                    id: "__all__",
                    title: "全部 (\(visibleGroups.count))",
                    subtitle: nil
                )

                ForEach(visibleGroups) { group in
                    categoryPill(
                        id: group.name,
                        title: group.name,
                        subtitle: group.now
                    )
                }
            }
        }
    }

    private func categoryPill(id: String, title: String, subtitle: String?) -> some View {
        let isSelected = (selectedGroupFilter == id)
        return Button {
            withAnimation(.snappy(duration: 0.2)) {
                selectedGroupFilter = id
            }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.caption.weight(.semibold))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption2)
                        .opacity(0.8)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                isSelected ? Color.accentColor : Color(.secondarySystemGroupedBackground),
                in: Capsule()
            )
            .foregroundStyle(isSelected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Group Section (`SGUProxySelectHeaderView` + Cards / Table)

    @ViewBuilder
    private func policyGroupSection(_ group: ConcordGroupInfo) -> some View {
        let members = filteredMembers(for: group)
        let isCollapsed = collapsedGroupNames.contains(group.name)
        let isSelectable = ["select", "smart"].contains(group.type.lowercased())

        if !members.isEmpty || searchText.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                // Header
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            if isCollapsed {
                                collapsedGroupNames.remove(group.name)
                            } else {
                                collapsedGroupNames.insert(group.name)
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.secondary)
                            Text(group.name)
                                .font(.headline)
                                .foregroundStyle(.primary)
                            Text(groupTypeDisplay(group.type))
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                                .foregroundStyle(.secondary)
                            if let fixed = group.fixed, !fixed.isEmpty {
                                Label("已锁定", systemImage: "pin.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    if let now = group.now, isCollapsed {
                        Text(now)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if store.testingGroupNames.contains(group.name) {
                        ProgressView().controlSize(.mini)
                    } else {
                        Button {
                            Task { await store.testGroupDelays(group: group) }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "bolt.horizontal.fill")
                                Text("测试延迟")
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("测试 \(group.name) 延迟")
                    }
                }

                if !isCollapsed {
                    switch store.homeSettings.policyDisplayMode {
                    case .compactCards:
                        let cols = [
                            GridItem(.flexible(), spacing: 10),
                            GridItem(.flexible(), spacing: 10)
                        ]
                        LazyVGrid(columns: cols, spacing: 10) {
                            ForEach(members, id: \.self) { member in
                                surgeCompactTile(member: member, group: group, isSelectable: isSelectable)
                            }
                        }

                    case .fullCards:
                        VStack(spacing: 9) {
                            ForEach(members, id: \.self) { member in
                                surgeFullCardRow(member: member, group: group, isSelectable: isSelectable)
                            }
                        }

                    case .list:
                        VStack(spacing: 1) {
                            ForEach(members, id: \.self) { member in
                                surgeTableRow(member: member, group: group, isSelectable: isSelectable)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
            }
        }
    }

    // Mode 1: Surge Compact 2-Column Tile (`SGUProxySelectCardViewTile`)
    private func surgeCompactTile(member: String, group: ConcordGroupInfo, isSelectable: Bool) -> some View {
        let isCurrent = (group.now == member)
        let proto = nodeTypeMap[member]?.uppercased() ?? "POLICY"
        let flag = NodeFlagHelper.badge(for: member)

        return Button {
            handleTap(member: member, group: group, isSelectable: isSelectable)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 5) {
                    if !flag.isEmpty {
                        Text(flag)
                            .font(.footnote)
                    }
                    Text(member)
                        .font(.footnote.weight(isCurrent ? .bold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 2)
                }

                Spacer(minLength: 0)

                HStack(alignment: .center) {
                    Text(proto)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    delayBoxView(for: member)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 72, alignment: .topLeading)
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isCurrent ? Color.accentColor.opacity(0.09) : Color(.secondarySystemGroupedBackground))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(isCurrent ? Color.accentColor : Color.primary.opacity(0.04), lineWidth: isCurrent ? 1.8 : 0.6)
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            nodeContextMenu(member: member, group: group, isSelectable: isSelectable)
        }
    }

    // Mode 2: Surge Full-Size Card (`SGUProxySelectCardCellView`)
    private func surgeFullCardRow(member: String, group: ConcordGroupInfo, isSelectable: Bool) -> some View {
        let isCurrent = (group.now == member)
        let proto = nodeTypeMap[member]?.uppercased() ?? "POLICY"
        let flag = NodeFlagHelper.badge(for: member)

        return Button {
            handleTap(member: member, group: group, isSelectable: isSelectable)
        } label: {
            HStack(spacing: 12) {
                Text(flag.isEmpty ? "🌐" : flag)
                    .font(.title3)
                    .frame(width: 38, height: 38)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text(member)
                        .font(.subheadline.weight(isCurrent ? .bold : .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("\(proto)\(isCurrent ? " · 当前生效策略" : "")")
                        .font(.caption2.monospaced())
                        .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                }

                Spacer()

                delayBoxView(for: member)
            }
            .padding(13)
            .background {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(isCurrent ? Color.accentColor.opacity(0.09) : Color(.secondarySystemGroupedBackground))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(isCurrent ? Color.accentColor : Color.clear, lineWidth: 1.6)
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            nodeContextMenu(member: member, group: group, isSelectable: isSelectable)
        }
    }

    // Mode 3: Surge Table Row (`SGUProxySelectTableCell`)
    private func surgeTableRow(member: String, group: ConcordGroupInfo, isSelectable: Bool) -> some View {
        let isCurrent = (group.now == member)
        let proto = nodeTypeMap[member]?.uppercased() ?? "POLICY"
        let flag = NodeFlagHelper.badge(for: member)

        return Button {
            handleTap(member: member, group: group, isSelectable: isSelectable)
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(isCurrent ? Color.accentColor : Color.clear)
                    .frame(width: 7, height: 7)

                if !flag.isEmpty {
                    Text(flag).font(.subheadline)
                }

                Text(member)
                    .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer()

                Text(proto)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)

                delayBoxView(for: member)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Color(.secondarySystemGroupedBackground))
        }
        .buttonStyle(.plain)
        .contextMenu {
            nodeContextMenu(member: member, group: group, isSelectable: isSelectable)
        }
    }

    @ViewBuilder
    private func nodeContextMenu(member: String, group: ConcordGroupInfo, isSelectable: Bool) -> some View {
        if isSelectable {
            Button {
                Task { await store.selectProxy(group: group.name, proxy: member) }
            } label: {
                Label("选用此策略", systemImage: "checkmark.circle")
            }
        }

        if group.type.lowercased() == "smart", group.fixed != nil {
            Button {
                Task { await store.selectProxy(group: group.name, proxy: "") }
            } label: {
                Label("取消手动固定并恢复自动优选", systemImage: "pin.slash")
            }
        }

        Button {
            Task { await store.testSingleProxyDelay(proxyName: member, testURL: group.testUrl) }
        } label: {
            Label("单独测试延迟", systemImage: "bolt.fill")
        }

        Button {
            Task { await store.probeOutboundIP(proxyName: member) }
        } label: {
            Label("探测该策略出口公网 IP", systemImage: "globe.asia.australia")
        }

        Button {
            UIPasteboard.general.string = member
            store.showBanner("已复制策略名称")
        } label: {
            Label("复制策略名称", systemImage: "doc.on.doc")
        }
    }

    private func handleTap(member: String, group: ConcordGroupInfo, isSelectable: Bool) {
        let gen = UISelectionFeedbackGenerator()
        gen.selectionChanged()
        if isSelectable {
            Task { await store.selectProxy(group: group.name, proxy: member) }
        } else {
            Task { await store.testSingleProxyDelay(proxyName: member, testURL: group.testUrl) }
        }
    }

    // MARK: - External Resources (`Proxy Providers`)

    private var providersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("外部资源 (Proxy Providers · \(store.providers.count))")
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
                        Label("更新", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(12)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    private func filteredMembers(for group: ConcordGroupInfo) -> [String] {
        let all = group.all ?? []
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        if group.name.localizedCaseInsensitiveContains(q) {
            return all
        }
        return all.filter { $0.localizedCaseInsensitiveContains(q) }
    }

    private func groupTypeDisplay(_ raw: String) -> String {
        switch raw.lowercased() {
        case "select": return "手动选择"
        case "url-test": return "自动测速"
        case "fallback": return "故障转移"
        case "load-balance": return "负载均衡"
        case "smart": return "SMART"
        default: return raw.uppercased()
        }
    }

    @ViewBuilder
    private func delayBoxView(for proxyName: String) -> some View {
        if let val = store.nodeDelays[proxyName] {
            if val > 0 {
                let tint: Color = val < 180 ? .green : (val < 450 ? .orange : .red)
                Text("\(val) ms")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .foregroundStyle(tint)
            } else {
                Text(val == -1 ? "超时" : "失败")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.red.opacity(0.13), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .foregroundStyle(.red)
            }
        } else {
            Text("—")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }
}
