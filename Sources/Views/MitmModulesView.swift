import SwiftUI
import UIKit

// MARK: - Modules Manager with Category Filter Bar

struct ModulesManagerView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var showImportURLSheet = false
    @State private var showManualModuleSheet = false
    @State private var importURLString = ""
    @State private var importInlineError: String?
    @State private var isImporting = false
    @State private var selectedCategory = "__all__"

    private var availableCategories: [String] {
        let cats = Set(store.modules.map { $0.category.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        return cats.sorted()
    }

    private var filteredModules: [InstalledSurgeModule] {
        guard selectedCategory != "__all__" else { return store.modules }
        return store.modules.filter { $0.category.trimmingCharacters(in: .whitespacesAndNewlines) == selectedCategory }
    }

    var body: some View {
        Group {
            if store.modules.isEmpty {
                ContentUnavailableView {
                    Label("尚未安装模块", systemImage: "puzzlepiece.extension")
                } description: {
                    Text("原生支持 Surge .sgmodule、Loon .plugin、Quantumult X 片段与 Stash .stoverride（含 QuickJS 脚本、Header/Body/jq 重写与 #!arguments 参数）。")
                } actions: {
                    HStack(spacing: 12) {
                        Button("从 URL 安装") {
                            importURLString = ""
                            importInlineError = nil
                            showImportURLSheet = true
                        }
                        .buttonStyle(.borderedProminent)

                        Button("新建本地模块") {
                            showManualModuleSheet = true
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } else {
                VStack(spacing: 0) {
                    if !availableCategories.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                categoryChip("__all__", "全部 (\(store.modules.count))")
                                ForEach(availableCategories, id: \.self) { cat in
                                    categoryChip(cat, cat)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                        }
                        .background(Color(.systemGroupedBackground))
                    }

                    List {
                        if !store.mitmSettings.overrideProfileMitm {
                            Section {
                                Label("当前在「MitM」中关闭了客户端接管，已安装的模块不会注入配置。", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }

                        Section {
                            ForEach(filteredModules) { mod in
                                moduleRow(mod)
                            }
                            .onDelete { offsets in
                                let idsToDelete = offsets.map { filteredModules[$0].id }
                                let realOffsets = IndexSet(
                                    store.modules.enumerated().compactMap { idx, item in
                                        idsToDelete.contains(item.id) ? idx : nil
                                    }
                                )
                                Task { await store.deleteModules(at: realOffsets) }
                            }
                        } header: {
                            HStack {
                                let enabled = store.modules.filter(\.enabled).count
                                Text("已启用 \(enabled) / 共 \(store.modules.count) 个模块")
                                Spacer()
                                if store.isConnected {
                                    Button("刷新状态") {
                                        Task { await store.refreshModuleStatuses() }
                                    }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                                }
                            }
                        } footer: {
                            Text("启用含 [MITM] hostname 的模块后，请确保已在「MitM」中安装并完全信任 Concord CA 根证书。")
                        }
                    }
                }
            }
        }
        .navigationTitle("模块")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        importURLString = ""
                        importInlineError = nil
                        showImportURLSheet = true
                    } label: {
                        Label("从 URL 安装模块 (.sgmodule)", systemImage: "link.badge.plus")
                    }

                    Button {
                        showManualModuleSheet = true
                    } label: {
                        Label("新建本地模块", systemImage: "doc.badge.plus")
                    }

                    if store.modules.contains(where: { $0.sourceURL?.isEmpty == false }) {
                        Divider()
                        Button {
                            Task { await store.updateAllRemoteModules() }
                        } label: {
                            Label("检查并更新所有模块", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(store.isBusy)
                    }
                } label: {
                    Image(systemName: "plus.circle.fill")
                }
                .accessibilityLabel("安装或管理模块")
            }
        }
        .sheet(isPresented: $showImportURLSheet) {
            importModuleURLSheet
        }
        .sheet(isPresented: $showManualModuleSheet) {
            ModuleEditorSheet(existingModule: nil)
        }
    }

    private func categoryChip(_ id: String, _ title: String) -> some View {
        let active = (selectedCategory == id)
        return Button {
            selectedCategory = id
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .frame(minHeight: 34)
                .background(active ? Color.indigo : Color(.secondarySystemGroupedBackground), in: Capsule())
                .foregroundStyle(active ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    /// Separates the detail navigation tap target from the trailing `Toggle` so tapping near the switch
    /// never accidentally pushes `ModuleDetailView`, and routes via the parent `NavigationStack` path!
    private func moduleRow(_ mod: InstalledSurgeModule) -> some View {
        HStack(spacing: 12) {
            Button {
                store.pushModuleDetail(mod.id)
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(mod.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(mod.format.uppercased())
                            .font(.caption2.monospaced().weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                            .foregroundStyle(Color.accentColor)

                        if let liveStatus = store.moduleStatuses[mod.engineKey], store.isConnected {
                            Text(liveStatus.inForce ? "生效中" : (mod.enabled ? "受限" : "已停用"))
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background((liveStatus.inForce ? Color.green : Color.orange).opacity(0.15), in: Capsule())
                                .foregroundStyle(liveStatus.inForce ? .green : .orange)
                        }
                    }

                    if !mod.subtitle.isEmpty {
                        Text(mod.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    HStack(spacing: 10) {
                        if mod.ruleCount > 0 {
                            Label("\(mod.ruleCount) 规则", systemImage: "arrow.triangle.branch")
                        }
                        if mod.rewriteCount > 0 {
                            Label("\(mod.rewriteCount) 重写", systemImage: "arrow.left.arrow.right")
                        }
                        if mod.scriptCount > 0 {
                            Label("\(mod.scriptCount) 脚本", systemImage: "curlybraces")
                        }
                        if !mod.declaredArguments.isEmpty {
                            Label("\(mod.declaredArguments.count) 参数", systemImage: "slider.horizontal.3")
                        }
                        if mod.issueCount > 0 {
                            Label("\(mod.issueCount) 提示", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Toggle(
                "启用 \(mod.name)",
                isOn: Binding(
                    get: { mod.enabled },
                    set: { newVal in
                        Task { await store.toggleModule(mod.id, enabled: newVal) }
                    }
                )
            )
            .labelsHidden()

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 3)
    }

    private var importModuleURLSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://example.com/module.sgmodule", text: $importURLString)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("远程模块链接")
                } footer: {
                    Text("支持 Surge (.sgmodule)、Loon (.plugin)、Quantumult X 片段及 Stash (.stoverride) 链接。")
                }

                if let importInlineError {
                    Section("安装失败") {
                        Label(importInlineError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("安装模块")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showImportURLSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        Task {
                            isImporting = true
                            importInlineError = nil
                            defer { isImporting = false }
                            do {
                                try await store.importModuleFromURL(importURLString)
                                showImportURLSheet = false
                                store.showBanner("模块已安装")
                            } catch {
                                importInlineError = error.localizedDescription
                            }
                        }
                    } label: {
                        if isImporting {
                            ProgressView()
                        } else {
                            Text("安装")
                        }
                    }
                    .disabled(isImporting || importURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - MitM & Root CA View

struct MitmConfigView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var newHostname = ""
    @State private var showRotateCAConfirm = false

    var body: some View {
        List {
            Section {
                Toggle("由客户端接管 MitM 与模块合成", isOn: bindingAndReload(\.overrideProfileMitm))
                if store.mitmSettings.overrideProfileMitm {
                    Toggle("启用全局 MitM 解密引擎", isOn: bindingAndReload(\.enableMitm))
                    Toggle("解密 HTTPS (TLS)", isOn: bindingAndReload(\.decryptTLS))
                    Toggle("支持客户端 HTTP/2 (h2)", isOn: bindingAndReload(\.enableH2))
                    Toggle("跳过服务端证书校验", isOn: bindingAndReload(\.skipServerCertVerify))
                    Toggle("捕获 HTTP 报文供查看器检索", isOn: bindingAndReload(\.enableCapture))
                    Toggle("在捕获结果中隐藏 *.apple.com 请求", isOn: Binding(
                        get: { store.mitmSettings.hideAppleRequests },
                        set: { val in
                            store.mitmSettings.hideAppleRequests = val
                            store.saveState()
                        }
                    ))
                }
            } header: {
                Text("MitM 引擎")
            } footer: {
                Text("当启用包含 [MITM] hostname 的模块且「解密 HTTPS (TLS)」打开时，模块声明的域名也会自动解密重写。")
            }

            Section {
                if let cert = store.caCertificate {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Image(systemName: store.isCaTrustedBySystem ? "checkmark.seal.fill" : "exclamationmark.shield.fill")
                                .foregroundStyle(store.isCaTrustedBySystem ? .green : .orange)
                            Text(cert.subject)
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(store.isCaTrustedBySystem ? "系统已信任" : "待开启信任")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background((store.isCaTrustedBySystem ? Color.green : Color.orange).opacity(0.15), in: Capsule())
                                .foregroundStyle(store.isCaTrustedBySystem ? .green : .orange)
                        }
                        Text("SHA-256 指纹：\(cert.fingerprint)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Text("有效期至：\(String(cert.notAfter.prefix(10)))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)

                    Button {
                        Task { await store.installMitmProfileViaSafari() }
                    } label: {
                        Label("安装 CA 证书描述文件 (Safari)", systemImage: "safari.fill")
                            .fontWeight(.medium)
                    }

                    ShareLink(
                        item: cert.pem,
                        preview: SharePreview("Concord-MITM-CA.pem")
                    ) {
                        Label("导出 CA 证书 PEM 文件", systemImage: "square.and.arrow.up")
                    }

                    Button(role: .destructive) {
                        showRotateCAConfirm = true
                    } label: {
                        Label("生成新的 CA 证书", systemImage: "arrow.counterclockwise")
                    }
                } else {
                    Button {
                        Task { await store.generateOrRotateMitmCA() }
                    } label: {
                        Label("生成新的 CA 根证书", systemImage: "plus.seal.fill")
                    }
                }
            } header: {
                Text("CA 根证书")
            } footer: {
                Text("安装信任两步：① 点击上方按钮在 Safari 允许下载后，去「系统设置 → 已下载描述文件」完成安装；② 去「系统设置 → 通用 → 关于本机 → 证书信任设置」开启对应 Concord CA 的完全信任。")
            }

            if store.mitmSettings.overrideProfileMitm {
                Section {
                    HStack {
                        TextField("添加主机名，如 *.example.com 或 -*.apple.com", text: $newHostname)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .submitLabel(.done)
                            .onSubmit {
                                appendPendingHostname(silentIfEmpty: true)
                            }

                        Button("添加") {
                            appendPendingHostname(silentIfEmpty: false)
                        }
                        .buttonStyle(.borderless)
                        .fontWeight(.semibold)
                        .disabled(newHostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if store.mitmSettings.hostnames.isEmpty {
                        Text("暂无额外自定义主机名（已启用模块内的 [MITM] hostname 会自动合并生效）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.mitmSettings.hostnames, id: \.self) { host in
                            Text(host)
                                .font(.subheadline.monospaced())
                        }
                        .onDelete { offsets in
                            store.mitmSettings.hostnames.remove(atOffsets: offsets)
                            Task { await store.hotReloadTunnelIfConnected() }
                        }
                    }
                } header: {
                    Text("主机名 (\(store.mitmSettings.hostnames.count))")
                } footer: {
                    Text("不建议对 *.apple.com 开启 MitM 解密，iOS 系统的证书固定策略会导致部分系统服务拒绝连接。")
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("MitM")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            store.refreshSystemCATrustState()
        }
        .onDisappear {
            if !newHostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                appendPendingHostname(silentIfEmpty: true)
            }
        }
        .confirmationDialog(
            "重新生成 MitM CA 根证书？",
            isPresented: $showRotateCAConfirm,
            titleVisibility: .visible
        ) {
            Button("重新生成（旧证书将失效）", role: .destructive) {
                Task { await store.generateOrRotateMitmCA() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("生成新根证书后，必须重新在 iOS 系统安装描述文件并开启完全信任。")
        }
    }

    private func appendPendingHostname(silentIfEmpty: Bool) {
        let clean = newHostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if store.mitmSettings.hostnames.contains(clean) {
            newHostname = ""
            if !silentIfEmpty {
                store.showBanner("主机名「\(clean)」已在列表中")
            }
            return
        }
        store.mitmSettings.hostnames.append(clean)
        newHostname = ""
        Task { await store.hotReloadTunnelIfConnected() }
    }

    private func bindingAndReload(_ keyPath: WritableKeyPath<ManagedMitmSettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { store.mitmSettings[keyPath: keyPath] },
            set: { val in
                store.mitmSettings[keyPath: keyPath] = val
                Task { await store.hotReloadTunnelIfConnected() }
            }
        )
    }
}

// MARK: - Module Detail & Source Editor

struct ModuleDetailView: View {
    @EnvironmentObject private var store: ConcordStore
    let moduleId: UUID

    @State private var draftArguments: [String: String] = [:]
    @State private var didInitializeDraft = false
    @State private var isSavingArguments = false
    @State private var showResetArgsConfirm = false
    @State private var showSourceEditor = false
    @State private var inspectionIssues: [ConcordMitmIssue] = []
    @State private var ignoredLineNumbers: [Int] = []
    @State private var lastScriptLogs: [String] = []

    private var module: InstalledSurgeModule? {
        store.modules.first(where: { $0.id == moduleId })
    }

    var body: some View {
        Group {
            if let mod = module {
                Form {
                    Section("模块信息") {
                        LabeledContent("名称", value: mod.name)
                        LabeledContent("识别格式", value: mod.format.uppercased())
                        if !mod.category.isEmpty {
                            LabeledContent("分类", value: mod.category)
                        }
                        if !mod.author.isEmpty {
                            LabeledContent("作者", value: mod.author)
                        }
                        if let url = mod.sourceURL, !url.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("外部 URL")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(url)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                        LabeledContent("规则 / 重写 / 脚本", value: "\(mod.ruleCount) / \(mod.rewriteCount) / \(mod.scriptCount)")

                        let remoteURLs = ModuleResourceSupport.extractRemoteResourceURLs(from: mod.rawText)
                        if !remoteURLs.isEmpty {
                            let cachedCount = remoteURLs.filter { mod.cachedScripts?[$0]?.isEmpty == false }.count
                            LabeledContent("外部脚本缓存", value: "\(cachedCount) / \(remoteURLs.count) 已就绪")

                            Button {
                                Task {
                                    await store.syncModuleScripts(moduleId: mod.id, forceRefresh: true)
                                    if let refreshed = store.modules.first(where: { $0.id == mod.id }) {
                                        await reloadIssues(for: refreshed)
                                    }
                                }
                            } label: {
                                HStack {
                                    if store.syncingModuleIds.contains(mod.id) {
                                        ProgressView().controlSize(.small)
                                        Text("正在同步外部脚本资源…")
                                    } else {
                                        Label("同步 / 更新外部脚本资源", systemImage: "arrow.down.doc.fill")
                                    }
                                }
                            }
                            .disabled(store.syncingModuleIds.contains(mod.id))
                        }
                    }

                    if !mod.declaredArguments.isEmpty {
                        Section {
                            ForEach(mod.declaredArguments) { arg in
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(arg.label?.isEmpty == false ? arg.label! : arg.name)
                                            .font(.subheadline.weight(.medium))
                                        Spacer()
                                        Text(arg.name)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                    }

                                    if let desc = arg.desc, !desc.isEmpty {
                                        Text(desc)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }

                                    let currentVal = draftArguments[arg.name] ?? mod.arguments[arg.name] ?? arg.defaultValue
                                    if isBooleanLike(arg.defaultValue) {
                                        Toggle(
                                            "启用此选项",
                                            isOn: Binding(
                                                get: {
                                                    let clean = currentVal.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")).lowercased()
                                                    return clean == "true"
                                                },
                                                set: { on in
                                                    draftArguments[arg.name] = on ? "true" : "false"
                                                }
                                            )
                                        )
                                    } else {
                                        TextField(
                                            "默认：\(arg.defaultValue)",
                                            text: Binding(
                                                get: { currentVal },
                                                set: { draftArguments[arg.name] = $0 }
                                            )
                                        )
                                        .keyboardType(arg.number ? .decimalPad : .default)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                        .font(.subheadline.monospaced())
                                        .padding(8)
                                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8))
                                    }
                                }
                                .padding(.vertical, 4)
                            }

                            Button {
                                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                                Task {
                                    await commitArguments(for: mod, silent: false)
                                }
                            } label: {
                                HStack {
                                    if isSavingArguments {
                                        ProgressView().controlSize(.small)
                                        Text("正在保存并热重载…")
                                    } else {
                                        Label(
                                            hasUnsavedChanges(for: mod) ? "保存并应用参数（有未保存修改）" : "保存并应用参数",
                                            systemImage: "checkmark.circle.fill"
                                        )
                                        .fontWeight(.semibold)
                                    }
                                }
                            }
                            .disabled(isSavingArguments)

                            Button(role: .destructive) {
                                showResetArgsConfirm = true
                            } label: {
                                Label("恢复默认参数", systemImage: "arrow.counterclockwise")
                            }
                            .disabled(isSavingArguments)
                        } header: {
                            Text("编辑参数 (#!arguments)")
                        } footer: {
                            Text("修改后点击「保存并应用参数」（或直接返回上一页）即自动落盘并热重载至运行中的 VPN 隧道。")
                        }
                    }

                    let parsed = ModuleResourceSupport.parsePanelsAndTaskScripts(for: mod)
                    if !parsed.panels.isEmpty || !parsed.taskScripts.isEmpty {
                        Section {
                            ForEach(parsed.panels) { panel in
                                let state = store.panelStates[panel.id]
                                let isRunning = store.runningScriptNames.contains(panel.scriptName)
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Circle()
                                            .fill(panelStyleColor(state?.style ?? panel.style))
                                            .frame(width: 8, height: 8)
                                        Text(state?.title ?? panel.title)
                                            .font(.subheadline.weight(.semibold))
                                        Spacer()
                                        Button {
                                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                                            Task {
                                                if hasUnsavedChanges(for: mod) {
                                                    await commitArguments(for: mod, silent: true)
                                                }
                                                if let out = await store.runModuleTaskScript(
                                                    scriptName: panel.scriptName,
                                                    panelId: panel.id,
                                                    fallbackTitle: panel.title
                                                ) {
                                                    lastScriptLogs = out.logs
                                                }
                                            }
                                        } label: {
                                            if isRunning {
                                                ProgressView().controlSize(.small)
                                            } else {
                                                Label("刷新面板", systemImage: "arrow.clockwise")
                                                    .font(.caption.weight(.semibold))
                                                    .padding(.horizontal, 10)
                                                    .padding(.vertical, 6)
                                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                                            }
                                        }
                                        .buttonStyle(.borderless)
                                        .disabled(!store.isConnected || !mod.enabled || isRunning)
                                    }

                                    Text(state?.content ?? (panel.defaultContent.isEmpty ? "连接 VPN 后点击「刷新面板」手动触发脚本并查看结果" : panel.defaultContent))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                                .padding(.vertical, 4)
                            }

                            ForEach(parsed.taskScripts) { taskScript in
                                let isRunning = store.runningScriptNames.contains(taskScript.name)
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(taskScript.name)
                                            .font(.subheadline.weight(.medium))
                                        Text(taskScript.detail)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button {
                                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                                        Task {
                                            if hasUnsavedChanges(for: mod) {
                                                await commitArguments(for: mod, silent: true)
                                            }
                                            let matchingPanel = parsed.panels.first { $0.scriptName == taskScript.name }
                                            if let out = await store.runModuleTaskScript(
                                                scriptName: taskScript.name,
                                                panelId: matchingPanel?.id,
                                                fallbackTitle: matchingPanel?.title
                                            ) {
                                                lastScriptLogs = out.logs
                                            }
                                        }
                                    } label: {
                                        if isRunning {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Label("立即运行", systemImage: "play.fill")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 11)
                                                .padding(.vertical, 6)
                                                .background(
                                                    (!store.isConnected || !mod.enabled) ? Color.secondary.opacity(0.35) : Color.accentColor,
                                                    in: Capsule()
                                                )
                                        }
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(!store.isConnected || !mod.enabled || isRunning)
                                }
                            }

                            if !lastScriptLogs.isEmpty {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("最近一次执行日志")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Text(lastScriptLogs.joined(separator: "\n"))
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                                .padding(.vertical, 2)
                            }
                        } header: {
                            Text("面板与任务脚本")
                        } footer: {
                            Text(store.isConnected
                                 ? "点击「刷新面板」或「立即运行」将在隧道内实时执行脚本（自动识别蜂窝 pdp_ip0 与 Wi-Fi en0 网络环境）。"
                                 : "请先在首页连接 VPN 后再手动运行面板或任务脚本；连接及切换蜂窝/Wi-Fi 时 network-changed 脚本也会自动触发。")
                        }
                    }

                    if store.isConnected, let status = store.moduleStatuses[mod.engineKey] {
                        Section("运行时状态") {
                            LabeledContent("当前生效", value: status.inForce ? "是" : "未生效")
                            if !status.refusedRules.isEmpty {
                                ForEach(status.refusedRules) { refused in
                                    Text("第 \(refused.line) 行未采纳：\(refused.detail)")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            }
                            Button {
                                Task { await store.refetchModuleScripts(engineKey: mod.engineKey) }
                            } label: {
                                Label("重新拉取外部脚本资源", systemImage: "arrow.down.doc")
                            }
                        }
                    }

                    if !inspectionIssues.isEmpty || !ignoredLineNumbers.isEmpty {
                        Section("静态诊断 (\(inspectionIssues.count + (ignoredLineNumbers.isEmpty ? 0 : 1)))") {
                            ForEach(inspectionIssues) { issue in
                                VStack(alignment: .leading, spacing: 3) {
                                    if let line = issue.index {
                                        Text("第 \(line) 行\(issue.kind.map { " · \($0)" } ?? "")")
                                            .font(.caption2.monospaced().weight(.semibold))
                                            .foregroundStyle(.orange)
                                    }
                                    Text(issue.message ?? "语法或兼容提示")
                                        .font(.caption)
                                }
                            }
                            if !ignoredLineNumbers.isEmpty {
                                Text("已按平台条件忽略第 \(ignoredLineNumbers.map(String.init).joined(separator: ", ")) 行")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Section {
                        Button {
                            showSourceEditor = true
                        } label: {
                            Label("编辑模块源码", systemImage: "chevron.left.forwardslash.chevron.right")
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .navigationTitle(mod.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if !mod.declaredArguments.isEmpty && hasUnsavedChanges(for: mod) {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("保存") {
                                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                                Task { await commitArguments(for: mod, silent: false) }
                            }
                            .fontWeight(.bold)
                            .disabled(isSavingArguments)
                        }
                    }
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button("完成") {
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        }
                    }
                }
                .confirmationDialog(
                    "恢复所有参数为默认值？",
                    isPresented: $showResetArgsConfirm,
                    titleVisibility: .visible
                ) {
                    Button("恢复默认并保存", role: .destructive) {
                        var defaults: [String: String] = [:]
                        for arg in mod.declaredArguments {
                            defaults[arg.name] = arg.defaultValue
                        }
                        draftArguments = defaults
                        Task { await commitArguments(for: mod, silent: false) }
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("当前填写的自定义参数将被模块声明的默认值替换。")
                }
                .sheet(isPresented: $showSourceEditor) {
                    ModuleEditorSheet(existingModule: mod)
                }
                .onAppear {
                    if !didInitializeDraft {
                        var seeded: [String: String] = [:]
                        for arg in mod.declaredArguments {
                            seeded[arg.name] = mod.arguments[arg.name] ?? arg.defaultValue
                        }
                        draftArguments = seeded
                        didInitializeDraft = true
                    }
                }
                .onDisappear {
                    if let currentMod = store.modules.first(where: { $0.id == moduleId }),
                       hasUnsavedChanges(for: currentMod) {
                        let pendingArgs = draftArguments
                        Task {
                            try? await store.saveOrUpdateModule(
                                existingId: currentMod.id,
                                fallbackName: currentMod.name,
                                sourceURL: currentMod.sourceURL,
                                rawText: currentMod.rawText,
                                arguments: pendingArgs
                            )
                        }
                    }
                }
                .task {
                    let remoteURLs = ModuleResourceSupport.extractRemoteResourceURLs(from: mod.rawText)
                    let missingAny = remoteURLs.contains { mod.cachedScripts?[$0]?.isEmpty ?? true }
                    if missingAny {
                        await store.syncModuleScripts(moduleId: mod.id, forceRefresh: false, silent: true)
                    }
                    if let latest = store.modules.first(where: { $0.id == mod.id }) {
                        await reloadIssues(for: latest)
                    } else {
                        await reloadIssues(for: mod)
                    }
                }
            } else {
                ContentUnavailableView("模块不存在", systemImage: "questionmark.folder")
            }
        }
    }

    private func isBooleanLike(_ val: String) -> Bool {
        let lower = val.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")).lowercased()
        return lower == "true" || lower == "false"
    }

    private func hasUnsavedChanges(for mod: InstalledSurgeModule) -> Bool {
        guard didInitializeDraft else { return false }
        for arg in mod.declaredArguments {
            let saved = mod.arguments[arg.name] ?? arg.defaultValue
            let draft = draftArguments[arg.name] ?? saved
            if draft != saved {
                return true
            }
        }
        return false
    }

    private func commitArguments(for mod: InstalledSurgeModule, silent: Bool) async {
        guard !isSavingArguments else { return }
        isSavingArguments = true
        defer { isSavingArguments = false }

        var fullArgs: [String: String] = [:]
        for arg in mod.declaredArguments {
            fullArgs[arg.name] = draftArguments[arg.name] ?? mod.arguments[arg.name] ?? arg.defaultValue
        }

        do {
            let latestMod = store.modules.first(where: { $0.id == mod.id }) ?? mod
            try await store.saveOrUpdateModule(
                existingId: latestMod.id,
                fallbackName: latestMod.name,
                sourceURL: latestMod.sourceURL,
                rawText: latestMod.rawText,
                arguments: fullArgs
            )
            draftArguments = fullArgs
            if let updated = store.modules.first(where: { $0.id == mod.id }) {
                await reloadIssues(for: updated)
            }
            if !silent {
                store.showBanner(store.isConnected ? "模块参数已保存并热重载生效" : "模块参数已保存")
            }
        } catch {
            store.errorMessage = "保存模块参数失败：\(error.localizedDescription)"
        }
    }

    private func panelStyleColor(_ style: String) -> Color {
        switch style.lowercased() {
        case "good": return .green
        case "alert", "warning": return .orange
        case "error": return .red
        default: return .blue
        }
    }

    private func reloadIssues(for mod: InstalledSurgeModule) async {
        if let view = try? await store.inspectModuleText(mod.rawText, arguments: mod.arguments) {
            var combined = view.issues.values.flatMap { $0 }
            if let offIssues = view.off {
                combined.append(contentsOf: offIssues)
            }
            inspectionIssues = combined
            ignoredLineNumbers = (view.ignored ?? []).compactMap(\.index)
        }
    }
}

struct ModuleEditorSheet: View {
    @EnvironmentObject private var store: ConcordStore
    @Environment(\.dismiss) private var dismiss

    let existingModule: InstalledSurgeModule?

    @State private var name: String = ""
    @State private var sourceURL: String = ""
    @State private var rawText: String = ""
    @State private var initialSnapshot: (name: String, url: String, raw: String) = ("", "", "")
    @State private var showDiscardConfirm = false
    @State private var previewSummary: String?
    @State private var inlineSaveError: String?

    private var isDirty: Bool {
        name != initialSnapshot.name || sourceURL != initialSnapshot.url || rawText != initialSnapshot.raw
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("元数据") {
                    TextField("模块名称（留空读取 #!name）", text: $name)
                    TextField("可选远程更新 URL", text: $sourceURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    TextEditor(text: $rawText)
                        .font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 260)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    HStack {
                        Text("模块源码")
                        Spacer()
                        Button("预检语法") {
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                            Task { await runPreview() }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.semibold))
                    }
                } footer: {
                    if let previewSummary {
                        Text(previewSummary)
                            .foregroundStyle(.secondary)
                    }
                }

                if let inlineSaveError {
                    Section("保存失败") {
                        Label(inlineSaveError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .interactiveDismissDisabled(isDirty)
            .navigationTitle(existingModule == nil ? "新建模块" : "编辑模块")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        if isDirty {
                            showDiscardConfirm = true
                        } else {
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        Task {
                            inlineSaveError = nil
                            do {
                                let cleanURL = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
                                try await store.saveOrUpdateModule(
                                    existingId: existingModule?.id,
                                    fallbackName: name,
                                    sourceURL: cleanURL.isEmpty ? nil : cleanURL,
                                    rawText: rawText,
                                    arguments: existingModule?.arguments ?? [:]
                                )
                                dismiss()
                            } catch {
                                inlineSaveError = error.localizedDescription
                            }
                        }
                    }
                    .disabled(rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("收起键盘") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                }
            }
            .confirmationDialog(
                "放弃未保存的模块修改？",
                isPresented: $showDiscardConfirm,
                titleVisibility: .visible
            ) {
                Button("放弃修改", role: .destructive) {
                    dismiss()
                }
                Button("继续编辑", role: .cancel) {}
            }
            .onAppear {
                if initialSnapshot.raw.isEmpty {
                    if let mod = existingModule {
                        name = mod.name
                        sourceURL = mod.sourceURL ?? ""
                        rawText = mod.rawText
                    } else {
                        name = ""
                        sourceURL = ""
                        rawText = """
                        #!name=自定义模块
                        #!desc=演示 URL 重写与 MITM Hostname

                        [URL Rewrite]
                        ^https?://example\\.com/old https://example.com/new 302

                        [MITM]
                        hostname = %APPEND% example.com
                        """
                    }
                    initialSnapshot = (name, sourceURL, rawText)
                }
            }
        }
    }

    private func runPreview() async {
        inlineSaveError = nil
        do {
            let view = try await store.inspectModuleText(rawText)
            let issues = view.issues.values.reduce(0) { $0 + $1.count } + (view.off?.count ?? 0)
            previewSummary = "格式：\(view.format.uppercased()) · 名称：\(view.meta.name ?? "未声明") · 参数 \(view.arguments.count) · 脚本 \(view.declaredScripts.count) · 提示 \(issues)"
        } catch {
            previewSummary = "解析失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - Segmented Request Inspector + Shell-Safe Copy as cURL

struct MitmExchangeDetailSheet: View {
    @EnvironmentObject private var store: ConcordStore
    @Environment(\.dismiss) private var dismiss
    let summary: ConcordMitmExchangeSummary

    enum DetailTab: String, CaseIterable {
        case summary = "概览"
        case headers = "Header"
        case reqBody = "请求体"
        case respBody = "响应体"
    }

    @State private var selectedTab: DetailTab = .summary
    @State private var detail: ConcordMitmExchangeDetail?
    @State private var reqBody: ConcordMitmBody?
    @State private var respBody: ConcordMitmBody?
    @State private var loading = true

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("详情分栏", selection: $selectedTab) {
                    ForEach(DetailTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                List {
                    switch selectedTab {
                    case .summary:
                        summarySections
                    case .headers:
                        headersSections
                    case .reqBody:
                        bodySection(title: "Request Body", bodyData: reqBody, byteSize: summary.requestSize)
                    case .respBody:
                        bodySection(title: "Response Body", bodyData: respBody, byteSize: summary.responseSize)
                    }

                    if loading {
                        Section {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("正在读取解密报文…")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("\(summary.method) · \(summary.status)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button {
                            let cmd = ConcordStore.buildCurlCommand(summary: summary, detail: detail, requestBody: reqBody)
                            UIPasteboard.general.string = cmd
                            store.showBanner("已复制 cURL 命令")
                        } label: {
                            Label("复制为 cURL 命令", systemImage: "terminal")
                        }
                        .disabled(loading)

                        Button {
                            UIPasteboard.general.string = detail?.url ?? summary.url
                            store.showBanner("已复制 URL")
                        } label: {
                            Label("复制请求 URL", systemImage: "link")
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("复制 cURL 或 URL")
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                let (d, qb, pb) = await store.fetchMitmExchangeDetail(id: summary.id)
                detail = d
                reqBody = qb
                respBody = pb
                loading = false
            }
        }
        .concordToastOverlay(bottomOffset: 24)
    }

    @ViewBuilder
    private var summarySections: some View {
        Section("请求摘要") {
            VStack(alignment: .leading, spacing: 4) {
                Text("URL")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(detail?.url ?? summary.url)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }

            if let orig = detail?.originalUrl, !orig.isEmpty, orig != (detail?.url ?? summary.url) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("重写前原始 URL")
                        .font(.caption)
                        .foregroundStyle(.purple)
                    Text(orig)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }

            LabeledContent("HTTP 协议", value: detail?.proto ?? "HTTP")
            LabeledContent("状态码", value: summary.status == 0 ? "进行中" : "\(summary.status)")
            LabeledContent("Content-Type", value: summary.contentType ?? "—")
            if let actions = detail?.actionKinds ?? summary.actionKinds, !actions.isEmpty {
                LabeledContent("模块/重写动作", value: actions.joined(separator: ", "))
            }
        }

        Section("阶段耗时与大小") {
            LabeledContent("首字节耗时 (TTFB)", value: "\(detail?.ttfb ?? summary.duration) ms")
                .monospacedDigit()
            LabeledContent("总耗时", value: "\(summary.duration) ms")
                .monospacedDigit()
            LabeledContent("请求体大小", value: ByteFormatter.formatBytes(summary.requestSize))
                .monospacedDigit()
            LabeledContent("响应体大小", value: ByteFormatter.formatBytes(summary.responseSize))
                .monospacedDigit()
        }

        Section {
            Button {
                let cmd = ConcordStore.buildCurlCommand(summary: summary, detail: detail, requestBody: reqBody)
                UIPasteboard.general.string = cmd
                store.showBanner("已复制 cURL 命令到剪贴板")
            } label: {
                Label(loading ? "正在加载完整 Header 与请求体…" : "复制为 cURL 命令", systemImage: "terminal.fill")
                    .fontWeight(.medium)
            }
            .disabled(loading)
        }
    }

    @ViewBuilder
    private var headersSections: some View {
        if let detail {
            Section("Request Headers (\(detail.requestHeader.count))") {
                ForEach(detail.requestHeader.keys.sorted(), id: \.self) { k in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(k)
                            .font(.caption.monospaced().weight(.semibold))
                        Text((detail.requestHeader[k] ?? []).joined(separator: "; "))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }

            if let respHeaders = detail.responseHeader {
                Section("Response Headers (\(respHeaders.count))") {
                    ForEach(respHeaders.keys.sorted(), id: \.self) { k in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(k)
                                .font(.caption.monospaced().weight(.semibold))
                            Text((respHeaders[k] ?? []).joined(separator: "; "))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        } else if !loading {
            Section {
                Text("未获取到 Header 明细")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func bodySection(title: String, bodyData: ConcordMitmBody?, byteSize: Int64) -> some View {
        Section("\(title) (\(ByteFormatter.formatBytes(byteSize))\(bodyData?.truncated == true ? " · 已截断" : ""))") {
            if let bodyData {
                Button {
                    UIPasteboard.general.string = bodyData.previewText
                    store.showBanner("已复制 \(title)")
                } label: {
                    Label("复制正文内容", systemImage: "doc.on.doc")
                        .font(.caption.weight(.semibold))
                }
                Text(bodyData.previewText)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            } else if !loading {
                Text("无正文内容")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
