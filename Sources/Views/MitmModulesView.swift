import SwiftUI

// MARK: - Surge / Loon / QX / Stash Modules Sub-View (pushed inside MoreToolboxView)

struct ModulesManagerView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var showImportURLSheet = false
    @State private var showManualModuleSheet = false
    @State private var importURLString = ""
    @State private var isImporting = false

    var body: some View {
        Group {
            if store.modules.isEmpty {
                ContentUnavailableView {
                    Label("尚未安装模块", systemImage: "puzzlepiece.extension")
                } description: {
                    Text("Concord 原生支持 Surge .sgmodule、Loon .plugin、Quantumult X 片段与 Stash .stoverride（含 QuickJS 脚本、Header/Body/jq 重写与 #!arguments 参数）。")
                } actions: {
                    HStack(spacing: 12) {
                        Button("从 URL 导入") {
                            importURLString = ""
                            showImportURLSheet = true
                        }
                        .buttonStyle(.borderedProminent)

                        Button("粘贴模块") {
                            showManualModuleSheet = true
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } else {
                List {
                    Section {
                        ForEach(store.modules) { mod in
                            NavigationLink {
                                ModuleDetailView(moduleId: mod.id)
                            } label: {
                                moduleRow(mod)
                            }
                        }
                        .onDelete { offsets in
                            Task { await store.deleteModules(at: offsets) }
                        }
                    } header: {
                        HStack {
                            Text("已安装模块 (\(store.modules.count))")
                            Spacer()
                            if store.isConnected {
                                Button("刷新状态") {
                                    Task { await store.refreshModuleStatuses() }
                                }
                                .font(.caption)
                            }
                        }
                    } footer: {
                        Text("启用含 [MITM] hostname 的模块后，请确保已在「MitM 解密与 CA 根证书」中安装并完全信任 Concord 根证书。")
                    }
                }
            }
        }
        .navigationTitle("模块覆写")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        importURLString = ""
                        showImportURLSheet = true
                    } label: {
                        Label("从 URL 导入模块 (.sgmodule)", systemImage: "link.badge.plus")
                    }

                    Button {
                        showManualModuleSheet = true
                    } label: {
                        Label("新建 / 粘贴模块源码", systemImage: "doc.badge.plus")
                    }

                    if store.modules.contains(where: { $0.sourceURL?.isEmpty == false }) {
                        Divider()
                        Button {
                            Task { await store.updateAllRemoteModules() }
                        } label: {
                            Label("更新全部远程模块", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                } label: {
                    Image(systemName: "plus.circle.fill")
                }
            }
        }
        .sheet(isPresented: $showImportURLSheet) {
            importModuleURLSheet
        }
        .sheet(isPresented: $showManualModuleSheet) {
            ModuleEditorSheet(existingModule: nil)
        }
    }

    private func moduleRow(_ mod: InstalledSurgeModule) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(mod.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)

                    Text(mod.format.uppercased())
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)

                    if let liveStatus = store.moduleStatuses[mod.engineKey], store.isConnected {
                        Text(liveStatus.inForce ? "生效中" : (mod.enabled ? "受限" : "已停用"))
                            .font(.system(size: 10, weight: .semibold))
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
                        Label("\(mod.issueCount) 警告", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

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
            }
            .navigationTitle("从 URL 导入模块")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showImportURLSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task {
                            isImporting = true
                            defer { isImporting = false }
                            do {
                                try await store.importModuleFromURL(importURLString)
                                showImportURLSheet = false
                                store.showBanner("模块已导入")
                            } catch {
                                store.errorMessage = error.localizedDescription
                            }
                        }
                    } label: {
                        if isImporting {
                            ProgressView()
                        } else {
                            Text("导入")
                        }
                    }
                    .disabled(isImporting || importURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - MitM & Root CA Sub-View (pushed inside MoreToolboxView)

struct MitmConfigView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var newHostname = ""
    @State private var showRotateCAConfirm = false

    var body: some View {
        List {
            Section {
                Toggle("由客户端接管 MitM 与模块合成", isOn: bindingAndReload(\.overrideProfileMitm))
                if store.mitmSettings.overrideProfileMitm {
                    Toggle("启用 MitM 引擎", isOn: bindingAndReload(\.enableMitm))
                    Toggle("解密 HTTPS (TLS)", isOn: bindingAndReload(\.decryptTLS))
                        .disabled(!store.mitmSettings.enableMitm)
                    Toggle("支持客户端 HTTP/2 (h2)", isOn: bindingAndReload(\.enableH2))
                    Toggle("跳过上游证书校验", isOn: bindingAndReload(\.skipServerCertVerify))
                    Toggle("记录 HTTP 抓包明细", isOn: bindingAndReload(\.enableCapture))
                }
            } header: {
                Text("MitM 解密引擎")
            } footer: {
                Text("开启「记录 HTTP 抓包明细」后，可直接前往底部「请求 → HTTP 抓包」查看解密后的报文 Header、Body 与重写动作。")
            }

            Section {
                if let cert = store.caCertificate {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                            Text(cert.subject)
                                .font(.subheadline.weight(.semibold))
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
                        Label("通过 Safari 一键安装 CA 描述文件", systemImage: "safari.fill")
                            .fontWeight(.medium)
                    }

                    ShareLink(
                        item: cert.pem,
                        preview: SharePreview("Concord-MITM-CA.pem")
                    ) {
                        Label("导出 CA 证书 PEM 文本", systemImage: "square.and.arrow.up")
                    }

                    Button(role: .destructive) {
                        showRotateCAConfirm = true
                    } label: {
                        Label("重新生成 CA 根证书", systemImage: "arrow.counterclockwise")
                    }
                } else {
                    Button {
                        Task { await store.generateOrRotateMitmCA() }
                    } label: {
                        Label("立即生成 MitM CA 根证书", systemImage: "plus.seal.fill")
                    }
                }
            } header: {
                Text("MitM 根证书 (Root CA)")
            } footer: {
                Text("安装信任两步：① 点击上方按钮在 Safari 允许下载后，去「设置 → 已下载描述文件」完成安装；② 去「设置 → 通用 → 关于本机 → 证书信任设置」开启对应 Concord CA 的完全信任。")
            }

            if store.mitmSettings.overrideProfileMitm {
                Section {
                    HStack {
                        TextField("新增解密域名，如 *.example.com 或 -exclude.com", text: $newHostname)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)

                        Button("添加") {
                            let clean = newHostname.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !clean.isEmpty else { return }
                            if !store.mitmSettings.hostnames.contains(clean) {
                                store.mitmSettings.hostnames.append(clean)
                                newHostname = ""
                                Task { await store.hotReloadTunnelIfConnected() }
                            }
                        }
                        .disabled(newHostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if store.mitmSettings.hostnames.isEmpty {
                        Text("暂无额外自定义域名（已启用 Surge 模块内的 [MITM] hostname 会自动合并生效）")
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
                    Text("自定义 MitM 主机名 (\(store.mitmSettings.hostnames.count))")
                }
            }
        }
        .navigationTitle("MitM 与根证书")
        .navigationBarTitleDisplayMode(.inline)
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

// MARK: - Module Detail, Source Editor & Exchange Detail Sheets

struct ModuleDetailView: View {
    @EnvironmentObject private var store: ConcordStore
    let moduleId: UUID

    @State private var draftArguments: [String: String] = [:]
    @State private var showSourceEditor = false
    @State private var inspectionIssues: [ConcordMitmIssue] = []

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
                        if !mod.author.isEmpty {
                            LabeledContent("作者", value: mod.author)
                        }
                        if let url = mod.sourceURL, !url.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("远程地址")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(url)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                        LabeledContent("规则 / 重写 / 脚本", value: "\(mod.ruleCount) / \(mod.rewriteCount) / \(mod.scriptCount)")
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
                                                get: { currentVal.lowercased() == "true" || currentVal == "1" },
                                                set: { on in
                                                    draftArguments[arg.name] = (arg.defaultValue == "1" || arg.defaultValue == "0")
                                                        ? (on ? "1" : "0")
                                                        : (on ? "true" : "false")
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

                            Button("保存并应用模块参数") {
                                Task {
                                    try? await store.saveOrUpdateModule(
                                        existingId: mod.id,
                                        fallbackName: mod.name,
                                        sourceURL: mod.sourceURL,
                                        rawText: mod.rawText,
                                        arguments: draftArguments
                                    )
                                    await reloadIssues(for: mod)
                                    store.showBanner("模块参数已更新")
                                }
                            }
                            .fontWeight(.semibold)
                        } header: {
                            Text("模块参数 (#!arguments)")
                        }
                    }

                    if store.isConnected, let status = store.moduleStatuses[mod.engineKey] {
                        Section("运行时状态") {
                            LabeledContent("当前生效", value: status.inForce ? "是 (In Force)" : "未生效")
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
                                Label("重新拉取远程 JS 脚本依赖", systemImage: "arrow.down.doc")
                            }
                        }
                    }

                    if !inspectionIssues.isEmpty {
                        Section("内核静态诊断 (\(inspectionIssues.count))") {
                            ForEach(inspectionIssues) { issue in
                                VStack(alignment: .leading, spacing: 3) {
                                    if let line = issue.index {
                                        Text("第 \(line) 行")
                                            .font(.caption2.monospaced().weight(.semibold))
                                            .foregroundStyle(.orange)
                                    }
                                    Text(issue.message ?? issue.detail ?? issue.text ?? "未知问题")
                                        .font(.caption)
                                }
                            }
                        }
                    }

                    Section {
                        Button {
                            showSourceEditor = true
                        } label: {
                            Label("查看 / 编辑模块源码", systemImage: "chevron.left.forwardslash.chevron.right")
                        }
                    }
                }
                .navigationTitle(mod.name)
                .navigationBarTitleDisplayMode(.inline)
                .sheet(isPresented: $showSourceEditor) {
                    ModuleEditorSheet(existingModule: mod)
                }
                .task {
                    draftArguments = mod.arguments
                    await reloadIssues(for: mod)
                }
            } else {
                ContentUnavailableView("模块不存在", systemImage: "questionmark.folder")
            }
        }
    }

    private func isBooleanLike(_ val: String) -> Bool {
        let lower = val.lowercased()
        return lower == "true" || lower == "false"
    }

    private func reloadIssues(for mod: InstalledSurgeModule) async {
        if let view = try? await store.inspectModuleText(mod.rawText, arguments: mod.arguments) {
            inspectionIssues = view.issues.values.flatMap { $0 }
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
    @State private var previewSummary: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("元数据") {
                    TextField("模块备注名（留空自动读取 #!name）", text: $name)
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
                        Text("模块内容 (.sgmodule / .plugin / .stoverride)")
                        Spacer()
                        Button("校验解析") {
                            Task { await runPreview() }
                        }
                        .font(.caption.weight(.semibold))
                    }
                } footer: {
                    if let previewSummary {
                        Text(previewSummary)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(existingModule == nil ? "新建 / 粘贴模块" : "编辑模块")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        Task {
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
                                store.errorMessage = "解析保存模块失败：\(error.localizedDescription)"
                            }
                        }
                    }
                    .disabled(rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let mod = existingModule {
                    name = mod.name
                    sourceURL = mod.sourceURL ?? ""
                    rawText = mod.rawText
                } else if rawText.isEmpty {
                    rawText = """
                    #!name=示例 Surge 模块
                    #!desc=演示 URL 重写与 MITM Hostname

                    [URL Rewrite]
                    ^https?://example\\.com/old https://example.com/new 302

                    [MITM]
                    hostname = %APPEND% example.com
                    """
                }
            }
        }
    }

    private func runPreview() async {
        do {
            let view = try await store.inspectModuleText(rawText)
            let issues = view.issues.values.reduce(0) { $0 + $1.count }
            previewSummary = "识别格式：\(view.format.uppercased()) · 名称：\(view.meta.name ?? "未声明") · 参数 \(view.arguments.count) 个 · 脚本 \(view.declaredScripts.count) 个 · 警告 \(issues) 条"
        } catch {
            previewSummary = "解析失败：\(error.localizedDescription)"
        }
    }
}

struct MitmExchangeDetailSheet: View {
    @EnvironmentObject private var store: ConcordStore
    @Environment(\.dismiss) private var dismiss
    let summary: ConcordMitmExchangeSummary

    @State private var detail: ConcordMitmExchangeDetail?
    @State private var reqBody: ConcordMitmBody?
    @State private var respBody: ConcordMitmBody?
    @State private var loading = true

    var body: some View {
        NavigationStack {
            List {
                Section("请求概览") {
                    LabeledContent("方法与状态", value: "\(summary.method) · \(summary.status)")
                    LabeledContent("协议与耗时", value: "\(detail?.proto ?? "HTTP") · \(summary.duration) ms")
                    VStack(alignment: .leading, spacing: 4) {
                        Text("URL")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(summary.url)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    if let orig = detail?.originalUrl, !orig.isEmpty, orig != summary.url {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("改写前原始 URL")
                                .font(.caption)
                                .foregroundStyle(.purple)
                            Text(orig)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                    if let actions = detail?.actionKinds ?? summary.actionKinds, !actions.isEmpty {
                        LabeledContent("命中动作", value: actions.joined(separator: ", "))
                    }
                }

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
                }

                if let reqBody {
                    Section("Request Body") {
                        Text(reqBody.previewText)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }

                if let respBody {
                    Section("Response Body\(respBody.truncated == true ? " (已截断)" : "")") {
                        Text(respBody.previewText)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }

                if loading {
                    Section {
                        HStack {
                            ProgressView()
                            Text("正在从隧道读取报文详情…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("报文 #\(summary.id)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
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
    }
}
