import SwiftUI

struct ProfilesView: View {
    @EnvironmentObject private var store: ConcordStore

    @State private var showImportSubSheet = false
    @State private var editingProfile: ConcordProfileItem?
    @State private var showNewProfileSheet = false

    @State private var subName = ""
    @State private var subURL = ""
    @State private var isImporting = false

    var body: some View {
        NavigationStack {
            List {
                Section("配置文件与订阅 (\(store.profiles.count))") {
                    ForEach(store.profiles) { profile in
                        let isActive = (store.activeProfile.id == profile.id)
                        HStack(spacing: 12) {
                            Button {
                                Task { await store.setActiveProfile(profile.id) }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(isActive ? Color.accentColor : Color.secondary.opacity(0.4))
                                        .font(.title3)

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(profile.name)
                                            .font(.subheadline.weight(isActive ? .semibold : .regular))
                                            .foregroundStyle(.primary)

                                        HStack(spacing: 8) {
                                            Text(profile.subscriptionURL != nil ? "远程订阅" : "本地 YAML")
                                                .font(.caption2)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(Color(.tertiarySystemFill), in: Capsule())

                                            Text(profile.updatedAt.formatted(date: .abbreviated, time: .shortened))
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }

                                        if let quota = profile.quota {
                                            Text("已用 \(ByteFormatter.formatBytes(quota.usedBytes)) / \(ByteFormatter.formatBytes(quota.totalBytes))")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                            .buttonStyle(.plain)

                            Spacer()

                            if profile.subscriptionURL != nil {
                                Button {
                                    Task { await store.updateSubscriptionProfile(profile.id) }
                                } label: {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("更新订阅 \(profile.name)")
                            }

                            Button {
                                editingProfile = profile
                            } label: {
                                Image(systemName: "slider.horizontal.3")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("编辑配置 \(profile.name)")
                        }
                        .padding(.vertical, 2)
                    }
                    .onDelete { offsets in
                        Task { await store.deleteProfiles(at: offsets) }
                    }
                }

                Section {
                    Picker("TCP 拥塞控制", selection: Binding(
                        get: { store.networkOptions.congestionController },
                        set: { val in
                            store.networkOptions.congestionController = val
                            store.saveState()
                        }
                    )) {
                        Text("BBR").tag("bbr")
                        Text("CUBIC").tag("cubic")
                        Text("Reno").tag("reno")
                    }

                    Picker("虚拟网卡 MTU", selection: Binding(
                        get: { store.networkOptions.mtu },
                        set: { val in
                            store.networkOptions.mtu = val
                            store.saveState()
                        }
                    )) {
                        Text("1360 (兼容嵌套隧道)").tag(1360)
                        Text("1400 (推荐默认)").tag(1400)
                        Text("1500 (标准以太网)").tag(1500)
                        Text("4064 (高吞吐)").tag(4064)
                    }

                    Toggle("启用隧道 IPv6 栈", isOn: Binding(
                        get: { store.networkOptions.enableIPv6 },
                        set: { val in
                            store.networkOptions.enableIPv6 = val
                            Task { await store.hotReloadTunnelIfConnected() }
                        }
                    ))

                    VStack(alignment: .leading, spacing: 4) {
                        Text("延迟测速 URL")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("https://www.gstatic.com/generate_204", text: Binding(
                            get: { store.networkOptions.delayTestURL },
                            set: { val in
                                store.networkOptions.delayTestURL = val
                                store.saveState()
                            }
                        ))
                        .font(.footnote.monospaced())
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    }
                } header: {
                    Text("用户态 TUN 协议栈参数")
                } footer: {
                    Text("拥塞控制与 MTU 的变更将在下次重新连接隧道时生效；配置与订阅切换支持在线无损热重载。")
                }
            }
            .navigationTitle("配置与订阅")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            subName = ""
                            subURL = ""
                            showImportSubSheet = true
                        } label: {
                            Label("从订阅 URL 导入", systemImage: "cloud.fill")
                        }

                        Button {
                            showNewProfileSheet = true
                        } label: {
                            Label("新建 / 粘贴 Clash YAML", systemImage: "doc.badge.plus")
                        }
                    } label: {
                        Label("新增配置", systemImage: "plus.circle.fill")
                    }
                }
            }
            .sheet(isPresented: $showImportSubSheet) {
                importSubscriptionSheet
            }
            .sheet(item: $editingProfile) { prof in
                ProfileYAMLEditorSheet(existing: prof)
            }
            .sheet(isPresented: $showNewProfileSheet) {
                ProfileYAMLEditorSheet(existing: nil)
            }
        }
    }

    private var importSubscriptionSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("备注名称（可选）", text: $subName)
                    TextField("https://sub.example.com/api/v1/client/subscribe?token=...", text: $subURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Mihomo / Clash / Sub-Store 订阅")
                } footer: {
                    Text("支持完整 Clash/Mihomo YAML 配置及 Base64 节点订阅链接（自动通过 Concord 内核转换并校验语法）。")
                }
            }
            .navigationTitle("导入订阅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showImportSubSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task {
                            isImporting = true
                            defer { isImporting = false }
                            do {
                                try await store.importSubscription(name: subName, urlString: subURL)
                                showImportSubSheet = false
                            } catch {
                                store.errorMessage = "导入失败：\(error.localizedDescription)"
                            }
                        }
                    } label: {
                        if isImporting {
                            ProgressView()
                        } else {
                            Text("拉取")
                        }
                    }
                    .disabled(isImporting || subURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

struct ProfileYAMLEditorSheet: View {
    @EnvironmentObject private var store: ConcordStore
    @Environment(\.dismiss) private var dismiss

    let existing: ConcordProfileItem?

    @State private var name: String = ""
    @State private var subURL: String = ""
    @State private var yamlText: String = ""
    @State private var validationResult: String?
    @State private var validationIssues: [ConcordValidateIssue] = []

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("配置名称", text: $name)
                    TextField("可选订阅 URL", text: $subURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    TextEditor(text: $yamlText)
                        .font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 280)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    HStack {
                        Text("Clash / Mihomo YAML")
                        Spacer()
                        Button("内核预检 (concord -t)") {
                            Task { await runValidation() }
                        }
                        .font(.caption.weight(.semibold))
                    }
                } footer: {
                    if let validationResult {
                        Text(validationResult)
                    }
                }

                if !validationIssues.isEmpty {
                    Section("校验明细 (\(validationIssues.count))") {
                        ForEach(validationIssues) { issue in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("[\((issue.severity ?? "warning").uppercased())] \(issue.path ?? "")")
                                    .font(.caption2.monospaced().weight(.semibold))
                                    .foregroundStyle((issue.severity == "error") ? .red : .orange)
                                Text(issue.message)
                                    .font(.caption)
                            }
                        }
                    }
                }
            }
            .navigationTitle(existing == nil ? "新建配置" : "编辑配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        Task {
                            await store.saveManualProfile(
                                existingId: existing?.id,
                                name: name,
                                subscriptionURL: subURL,
                                yamlText: yamlText
                            )
                            dismiss()
                        }
                    }
                    .disabled(yamlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let existing {
                    name = existing.name
                    subURL = existing.subscriptionURL ?? ""
                    yamlText = existing.yamlText
                } else {
                    name = "自定义配置"
                    yamlText = ConcordProfileItem.builtInDefault.yamlText
                }
            }
        }
    }

    private func runValidation() async {
        do {
            let issues = try await store.validateComposedYAML(baseYAML: yamlText)
            validationIssues = issues
            if issues.isEmpty {
                validationResult = "✓ Concord 内核校验通过，无语法错误或兼容警告"
            } else {
                let errCount = issues.filter { ($0.severity ?? "error") == "error" }.count
                validationResult = "共检出 \(errCount) 个错误，\(issues.count - errCount) 条提示"
            }
        } catch {
            validationResult = "校验失败：\(error.localizedDescription)"
        }
    }
}
