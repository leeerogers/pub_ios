import SwiftUI
import UIKit

/// Profiles & Subscriptions manager (`配置与订阅`).
struct ProfilesView: View {
    @EnvironmentObject private var store: ConcordStore

    @State private var showImportSubSheet = false
    @State private var editingProfile: ConcordProfileItem?
    @State private var showNewProfileSheet = false
    @State private var profileToConfirmUpdate: ConcordProfileItem?

    @State private var subName = ""
    @State private var subURL = ""
    @State private var isImporting = false
    @State private var importInlineError: String?

    var body: some View {
        List {
            Section("配置文件与订阅 (\(store.profiles.count))") {
                ForEach(store.profiles) { profile in
                    let isActive = (store.activeProfile.id == profile.id)
                    HStack(spacing: 8) {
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

                                Spacer(minLength: 4)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if profile.subscriptionURL != nil {
                            Button {
                                profileToConfirmUpdate = profile
                            } label: {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .frame(width: 36, height: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .disabled(store.isBusy)
                            .accessibilityLabel("更新订阅 \(profile.name)")
                        }

                        Button {
                            editingProfile = profile
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .frame(width: 36, height: 36)
                                .contentShape(Rectangle())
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
        }
        .navigationTitle("配置与订阅")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        subName = ""
                        subURL = ""
                        importInlineError = nil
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
                    Image(systemName: "plus.circle.fill")
                }
            }
        }
        .confirmationDialog(
            "从远端更新订阅？",
            isPresented: Binding(
                get: { profileToConfirmUpdate != nil },
                set: { if !$0 { profileToConfirmUpdate = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = profileToConfirmUpdate {
                Button("拉取并更新「\(target.name)」") {
                    profileToConfirmUpdate = nil
                    Task { await store.updateSubscriptionProfile(target.id) }
                }
            }
            Button("取消", role: .cancel) {
                profileToConfirmUpdate = nil
            }
        } message: {
            Text("拉取成功后将覆盖该订阅当前的本地 YAML 内容（若远端返回校验失败则自动保留原配置）。")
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
                    Text("支持完整 Clash/Mihomo YAML 配置及 Base64 节点订阅链接（自动转换并校验语法）。")
                }

                if let importInlineError {
                    Section("导入未通过") {
                        Label(importInlineError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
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
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        Task {
                            isImporting = true
                            importInlineError = nil
                            defer { isImporting = false }
                            do {
                                try await store.importSubscription(name: subName, urlString: subURL)
                                showImportSubSheet = false
                            } catch {
                                importInlineError = error.localizedDescription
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
        .presentationDetents([.medium, .large])
    }
}

struct ProfileYAMLEditorSheet: View {
    @EnvironmentObject private var store: ConcordStore
    @Environment(\.dismiss) private var dismiss

    let existing: ConcordProfileItem?

    @State private var name: String = ""
    @State private var subURL: String = ""
    @State private var yamlText: String = ""
    @State private var initialSnapshot: (name: String, subURL: String, yaml: String) = ("", "", "")
    @State private var showDiscardConfirm = false
    @State private var validationResult: String?
    @State private var validationPassed: Bool = false
    @State private var validationIssues: [ConcordValidateIssue] = []
    @State private var saveErrorMessage: String?

    private var isDirty: Bool {
        name != initialSnapshot.name || subURL != initialSnapshot.subURL || yamlText != initialSnapshot.yaml
    }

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
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                            Task { await runValidation() }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.semibold))
                    }
                } footer: {
                    if let validationResult {
                        Text(validationResult)
                            .foregroundStyle(validationPassed ? .green : .red)
                    }
                }

                if let saveErrorMessage {
                    Section("保存失败") {
                        Text(saveErrorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                if !validationIssues.isEmpty {
                    Section("校验明细 (\(validationIssues.count))") {
                        ForEach(validationIssues) { issue in
                            VStack(alignment: .leading, spacing: 3) {
                                let loc = [issue.path, issue.line.map { "第 \($0) 行" }].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                                if !loc.isEmpty {
                                    Text(loc)
                                        .font(.caption2.monospaced().weight(.semibold))
                                        .foregroundStyle(.red)
                                }
                                Text(issue.message)
                                    .font(.caption)
                            }
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .interactiveDismissDisabled(isDirty)
            .navigationTitle(existing == nil ? "新建配置" : "编辑配置")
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
                            do {
                                let issues = try await store.validateComposedYAML(baseYAML: yamlText)
                                if let first = issues.first {
                                    validationIssues = issues
                                    validationPassed = false
                                    saveErrorMessage = "配置校验未通过：\(first.message)"
                                    return
                                }
                                await store.saveManualProfile(
                                    existingId: existing?.id,
                                    name: name,
                                    subscriptionURL: subURL,
                                    yamlText: yamlText
                                )
                                dismiss()
                            } catch {
                                saveErrorMessage = error.localizedDescription
                            }
                        }
                    }
                    .disabled(yamlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("收起键盘") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                }
            }
            .confirmationDialog(
                "放弃未保存的配置修改？",
                isPresented: $showDiscardConfirm,
                titleVisibility: .visible
            ) {
                Button("放弃修改", role: .destructive) {
                    dismiss()
                }
                Button("继续编辑", role: .cancel) {}
            }
            .onAppear {
                if initialSnapshot.yaml.isEmpty {
                    if let existing {
                        name = existing.name
                        subURL = existing.subscriptionURL ?? ""
                        yamlText = existing.yamlText
                    } else {
                        name = "自定义配置"
                        subURL = ""
                        yamlText = ConcordProfileItem.builtInDefault.yamlText
                    }
                    initialSnapshot = (name, subURL, yamlText)
                }
            }
        }
    }

    private func runValidation() async {
        saveErrorMessage = nil
        do {
            let issues = try await store.validateComposedYAML(baseYAML: yamlText)
            validationIssues = issues
            if issues.isEmpty {
                validationPassed = true
                validationResult = "✓ Concord 内核校验通过，无语法或兼容错误"
            } else {
                validationPassed = false
                validationResult = "共检出 \(issues.count) 项配置错误"
            }
        } catch {
            validationPassed = false
            validationResult = "校验失败：\(error.localizedDescription)"
        }
    }
}
