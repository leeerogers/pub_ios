import Combine
import Darwin
import Foundation
import NetworkExtension
import Security
import UIKit

/// Matches Surge 6.11's 5-tab `SGUTabBarController`:
/// 首页 (StartV6) · 配置 (Configure) · 策略 (Policy) · 工具 (Utilities) · 更多 (More)
enum ConcordTab: Int, Hashable {
    case home = 0
    case configure = 1
    case policy = 2
    case utilities = 3
    case more = 4
}

enum UtilitiesRoute: Hashable {
    case requests
    case connections
    case memoryStats
    case logs
    case diagnostics
    case dnsLookup
    case rules
    case providers
}

enum ConfigureRoute: Hashable {
    case profiles
    case modules
    case mitm
    case tailscale
    case mcp
    case networkStack
    case dnsLookup
    case rules
}

enum MoreRoute: Hashable {
    case profiles
    case warnings
    case modules
    case mitm
    case tailscale
    case mcp
    case networkStack
    case customizeHome
}

@MainActor
final class ConcordStore: ObservableObject {
    // MARK: - Navigation State

    @Published var selectedTab: ConcordTab = .home
    @Published var configureNavigationPath: [ConfigureRoute] = []
    @Published var utilitiesNavigationPath: [UtilitiesRoute] = []
    @Published var moreNavigationPath: [MoreRoute] = []

    // MARK: - Published Runtime State

    @Published var vpnStatus: NEVPNStatus = .invalid
    @Published var isBusy: Bool = false
    @Published var bannerMessage: String?
    @Published var errorMessage: String?
    @Published var isRequestsFrozen: Bool = false

    @Published var profiles: [ConcordProfileItem] = []
    @Published var activeProfileId: UUID?
    @Published var proxySelections: [String: String] = [:]
    @Published var networkOptions = TunnelNetworkOptions()
    @Published var homeSettings = HomeAppearanceSettings()

    @Published var mitmSettings = ManagedMitmSettings()
    @Published var modules: [InstalledSurgeModule] = []
    @Published var caCertificate: ConcordMitmCertificateInfo?
    @Published var moduleStatuses: [String: ConcordMitmModuleStatus] = [:]
    @Published var mitmCaptureAnswer: ConcordMitmQueryAnswer?
    @Published var panelStates: [String: SurgePanelRuntimeState] = [:]
    @Published var runningScriptNames: Set<String> = []
    @Published var syncingModuleIds: Set<UUID> = []

    @Published var tailscaleSettings = ManagedTailscaleSettings()
    @Published var tailscaleStatus: ConcordMeshStatus?
    @Published var peerPingResults: [String: ConcordMeshPingResult] = [:]
    @Published var isRequestingTailscaleLogin: Bool = false

    @Published var mcpSettings = ManagedMcpSettings()

    @Published var proxyGroups: ConcordProxyGroups?
    @Published var nodeDelays: [String: Int] = [:]
    @Published var testingGroupNames: Set<String> = []
    @Published var isTestingAllGroups: Bool = false
    @Published var providers: [ConcordProviderInfo] = []
    @Published var outboundIpProbe: ConcordOutboundIpSummary?
    @Published var effectiveRules: [ConcordRuleEntry] = []
    @Published var coreStatsBreakdown: ConcordCoreStatsBreakdown?
    @Published var diagnosticSteps: [DiagnosticStepResult] = []
    @Published var isRunningDiagnostics: Bool = false

    @Published var runtimeSnapshot: TunnelIPC.RuntimeSnapshot?
    @Published var downRateHistory: [Int64] = Array(repeating: 0, count: 48)
    @Published var upRateHistory: [Int64] = Array(repeating: 0, count: 48)
    @Published var peakDownRate: Int64 = 0
    @Published var peakUpRate: Int64 = 0

    static var tunnelBundleIdentifier: String {
        let base = Bundle.main.bundleIdentifier ?? "app.concord.ios"
        return "\(base).tunnel"
    }

    private var tunnelManager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?
    private var pollingTask: Task<Void, Never>?

    private var storageDirURL: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ConcordState", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var localCoreHomeURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("concord-inspector", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var activeProfile: ConcordProfileItem {
        if let id = activeProfileId, let match = profiles.first(where: { $0.id == id }) {
            return match
        }
        return profiles.first ?? .builtInDefault
    }

    var isConnected: Bool {
        vpnStatus == .connected
    }

    var isTransitioning: Bool {
        vpnStatus == .connecting || vpnStatus == .disconnecting || vpnStatus == .reasserting
    }

    var statusTitle: String {
        switch vpnStatus {
        case .invalid: return "未设置"
        case .disconnected: return "已停止"
        case .connecting: return "启动中…"
        case .connected: return "运行中"
        case .reasserting: return "重连中…"
        case .disconnecting: return "停止中…"
        @unknown default: return "未知"
        }
    }

    var primaryVisibleGroup: ConcordGroupInfo? {
        guard let pg = proxyGroups else { return nil }
        let byName = Dictionary(uniqueKeysWithValues: pg.groups.map { ($0.name, $0) })
        for name in pg.order {
            if let g = byName[name], !g.hidden {
                return g
            }
        }
        return pg.groups.first(where: { !$0.hidden }) ?? pg.groups.first
    }

    init() {
        loadPersistedState()
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            if let conn = notification.object as? NEVPNConnection {
                Task { @MainActor in
                    self.handleVPNStatusChange(conn.status)
                }
            }
        }

        Task {
            await bootstrapLocalCoreAndCA()
            await reloadTunnelManager()
        }
    }

    deinit {
        if let statusObserver {
            NotificationCenter.default.removeObserver(statusObserver)
        }
        pollingTask?.cancel()
    }

    // MARK: - Cross-Tab Deep Navigation

    func navigateToConfigure(_ route: ConfigureRoute) {
        selectedTab = .configure
        configureNavigationPath = [route]
    }

    func navigateToUtilities(_ route: UtilitiesRoute) {
        selectedTab = .utilities
        utilitiesNavigationPath = [route]
    }

    func navigateToMore(_ route: MoreRoute) {
        selectedTab = .more
        moreNavigationPath = [route]
    }

    // MARK: - Persistence

    private struct PersistedBundle: Codable {
        var profiles: [ConcordProfileItem]
        var activeProfileId: UUID?
        var proxySelections: [String: String]
        var networkOptions: TunnelNetworkOptions
        var mitmSettings: ManagedMitmSettings
        var modules: [InstalledSurgeModule]
        var tailscaleSettings: ManagedTailscaleSettings?
        var mcpSettings: ManagedMcpSettings?
        var homeSettings: HomeAppearanceSettings?
    }

    private var stateFileURL: URL {
        storageDirURL.appendingPathComponent("state.json")
    }

    private func loadPersistedState() {
        if let data = try? Data(contentsOf: stateFileURL),
           let decoded = try? JSONDecoder().decode(PersistedBundle.self, from: data) {
            profiles = decoded.profiles.isEmpty ? [.builtInDefault] : decoded.profiles
            activeProfileId = decoded.activeProfileId ?? profiles.first?.id
            proxySelections = decoded.proxySelections
            networkOptions = decoded.networkOptions
            mitmSettings = decoded.mitmSettings
            modules = decoded.modules
            if let ts = decoded.tailscaleSettings {
                tailscaleSettings = ts
            }
            if let mcp = decoded.mcpSettings {
                mcpSettings = mcp
            }
            if let hs = decoded.homeSettings {
                homeSettings = hs
            }
        } else {
            profiles = [.builtInDefault]
            activeProfileId = profiles.first?.id
        }
    }

    func saveState() {
        let bundle = PersistedBundle(
            profiles: profiles,
            activeProfileId: activeProfileId,
            proxySelections: proxySelections,
            networkOptions: networkOptions,
            mitmSettings: mitmSettings,
            modules: modules,
            tailscaleSettings: tailscaleSettings,
            mcpSettings: mcpSettings,
            homeSettings: homeSettings
        )
        if let data = try? JSONEncoder().encode(bundle) {
            try? data.write(to: stateFileURL, options: .atomic)
        }
    }

    func toggleDashboardCard(_ kind: DashboardCardKind, visible: Bool) {
        if visible {
            homeSettings.hiddenCards.removeAll { $0 == kind }
        } else if !homeSettings.hiddenCards.contains(kind) {
            homeSettings.hiddenCards.append(kind)
        }
        saveState()
    }

    func restoreDefaultDashboardCards() {
        homeSettings.hiddenCards = []
        homeSettings.switchStyle = .collapsesWhenRunning
        saveState()
    }

    // MARK: - Local Inspector Core & MITM CA Lifecycle

    func bootstrapLocalCoreAndCA() async {
        do {
            _ = SharedKeychain.restoreMitmCAFromKeychain(toHome: localCoreHomeURL)
            try await ConcordCoreSession.shared.ensureInitialized(
                homeURL: localCoreHomeURL,
                workerThreads: 1
            )
            let certResp: ConcordMitmCertificateResponse = try await ConcordCoreSession.shared.call(method: "mitm.certificate")
            if let existing = certResp.certificate {
                caCertificate = existing
                mitmSettings.caFingerprint = existing.fingerprint
                _ = SharedKeychain.exportMitmCAToKeychain(fromHome: localCoreHomeURL)
                saveState()
            } else {
                await generateOrRotateMitmCA(silent: true)
            }
            ModuleResourceSupport.seedInspectorManagedResources(modules: modules, homeURL: localCoreHomeURL)
            await autoHealMissingModuleScripts()
        } catch {
            // Non-fatal on launch.
        }
    }

    func generateOrRotateMitmCA(silent: Bool = false) async {
        do {
            try await ConcordCoreSession.shared.ensureInitialized(homeURL: localCoreHomeURL, workerThreads: 1)
            let generated: ConcordMitmCertificateResponse = try await ConcordCoreSession.shared.call(
                method: "mitm.generateCertificate"
            )
            if let cert = generated.certificate {
                caCertificate = cert
                mitmSettings.caFingerprint = cert.fingerprint
                _ = SharedKeychain.exportMitmCAToKeychain(fromHome: localCoreHomeURL)
                saveState()
                if isConnected {
                    _ = try? await sendExtensionRequest(.reloadMitmCA)
                    await hotReloadTunnelIfConnected()
                }
                if !silent {
                    showBanner("已生成新的 MitM CA 根证书，请重新安装并信任描述文件")
                }
            }
        } catch {
            if !silent {
                errorMessage = "生成根证书失败：\(error.localizedDescription)"
            }
        }
    }

    func installMitmProfileViaSafari() async {
        if caCertificate == nil {
            await generateOrRotateMitmCA(silent: true)
        }
        guard let cert = caCertificate else {
            errorMessage = "当前尚无可用的 MitM CA 根证书"
            return
        }
        do {
            let url = try await LocalCertServer.shared.startServing(certificate: cert)
            await UIApplication.shared.open(url)
        } catch {
            errorMessage = "启动本地证书安装服务失败：\(error.localizedDescription)"
        }
    }

    // MARK: - VPN Manager & Connection Control

    func reloadTunnelManager() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            let matched = managers.first { mgr in
                (mgr.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.tunnelBundleIdentifier
            }
            if let matched {
                tunnelManager = matched
                handleVPNStatusChange(matched.connection.status)
            } else {
                vpnStatus = .disconnected
            }
        } catch {
            errorMessage = "读取系统 VPN 配置失败：\(error.localizedDescription)"
        }
    }

    func toggleTunnel() async {
        if isConnected || isTransitioning {
            stopTunnel()
        } else {
            await startTunnel()
        }
    }

    func startTunnel() async {
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            SharedKeychain.clearLastTunnelError()
            let launchConfig = makeLaunchConfiguration()
            let encodedPayload = try TunnelIPC.encodeLaunchConfig(launchConfig)
            _ = SharedKeychain.saveLaunchConfigData(encodedPayload)

            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            let manager = managers.first { mgr in
                (mgr.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.tunnelBundleIdentifier
            } ?? NETunnelProviderManager()

            let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
            proto.providerBundleIdentifier = Self.tunnelBundleIdentifier
            proto.serverAddress = "Concord (\(launchConfig.profileName))"
            if encodedPayload.count <= 48_000 {
                proto.providerConfiguration = [
                    TunnelIPC.providerConfigPayloadKey: encodedPayload
                ]
            } else {
                proto.providerConfiguration = [
                    "profileName": launchConfig.profileName,
                    "storage": "keychain"
                ]
            }

            manager.protocolConfiguration = proto
            manager.localizedDescription = "Concord"
            manager.isEnabled = true

            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            tunnelManager = manager
            handleVPNStatusChange(manager.connection.status)

            if encodedPayload.count <= 48_000 {
                try manager.connection.startVPNTunnel(options: [
                    TunnelIPC.providerConfigPayloadKey: encodedPayload as NSData
                ])
            } else {
                try manager.connection.startVPNTunnel(options: nil)
            }
        } catch {
            errorMessage = "启动隧道失败：\(error.localizedDescription)"
        }
    }

    func stopTunnel() {
        tunnelManager?.connection.stopVPNTunnel()
    }

    func hotReloadTunnelIfConnected() async {
        saveState()
        let launchConfig = makeLaunchConfiguration()

        if let encoded = try? TunnelIPC.encodeLaunchConfig(launchConfig) {
            _ = SharedKeychain.saveLaunchConfigData(encoded)
            if let manager = tunnelManager,
               let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
                proto.serverAddress = "Concord (\(launchConfig.profileName))"
                if encoded.count <= 48_000 {
                    proto.providerConfiguration = [TunnelIPC.providerConfigPayloadKey: encoded]
                } else {
                    proto.providerConfiguration = [
                        "profileName": launchConfig.profileName,
                        "storage": "keychain"
                    ]
                }
                manager.protocolConfiguration = proto
                try? await manager.saveToPreferences()
            }
        }

        guard isConnected else { return }
        do {
            _ = try await sendExtensionRequest(.reloadConfig(launchConfig))
            await refreshTunnelDataAfterApply()
        } catch {
            errorMessage = "热重载配置失败：\(error.localizedDescription)"
        }
    }

    private func makeLaunchConfiguration() -> TunnelIPC.LaunchConfiguration {
        let sysVer = ProcessInfo.processInfo.operatingSystemVersionString
        let composed = ProfileComposer.compose(
            baseYAML: activeProfile.yamlText,
            routingMode: networkOptions.routingMode,
            enableIPv6: networkOptions.enableIPv6,
            mitm: mitmSettings,
            modules: modules,
            tailscale: tailscaleSettings,
            systemVersionString: sysVer
        )
        let inboundPorts = ProfileComposer.resolvedTailscaleInboundTCPPorts(
            tailscale: tailscaleSettings,
            mcp: mcpSettings
        )
        let attached = ProfileComposer.collectAttachedScripts(from: modules)
        return TunnelIPC.LaunchConfiguration(
            profileName: activeProfile.name,
            composedYAML: composed,
            selections: proxySelections,
            networkOptions: networkOptions,
            mitmCapture: mitmSettings.enableCapture,
            caFingerprint: mitmSettings.caFingerprint.isEmpty ? nil : mitmSettings.caFingerprint,
            tailscaleEnabled: tailscaleSettings.overrideProfileMesh && tailscaleSettings.enabled,
            tailscaleInboundTCPPorts: inboundPorts,
            mcpSettings: mcpSettings,
            attachedScripts: attached.isEmpty ? nil : attached
        )
    }

    private func handleVPNStatusChange(_ newStatus: NEVPNStatus) {
        let oldStatus = vpnStatus
        vpnStatus = newStatus

        if newStatus == .connected {
            startPollingLoop()
            if oldStatus != .connected {
                Task {
                    await refreshTunnelDataAfterApply()
                }
            }
        } else if newStatus == .disconnected || newStatus == .invalid {
            pollingTask?.cancel()
            pollingTask = nil
            runtimeSnapshot = nil
            tailscaleStatus = nil
            isRequestingTailscaleLogin = false
            coreStatsBreakdown = nil
            downRateHistory = Array(repeating: 0, count: 48)
            upRateHistory = Array(repeating: 0, count: 48)
            peakDownRate = 0
            peakUpRate = 0

            if let startupErr = SharedKeychain.consumeLastTunnelError() {
                errorMessage = "隧道启动异常：\(startupErr)"
            } else if oldStatus == .connecting || oldStatus == .disconnecting {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    guard let self, !self.isConnected else { return }
                    if let delayedErr = SharedKeychain.consumeLastTunnelError() {
                        self.errorMessage = "隧道启动异常：\(delayedErr)"
                    }
                }
            }
        }
    }

    private func startPollingLoop() {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.isConnected && !self.isRequestsFrozen {
                    await self.pollRuntimeSnapshot()
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func refreshTunnelDataAfterApply() async {
        await pollRuntimeSnapshot()
        await refreshProxyGroups()
        await refreshProviders()
        await refreshModuleStatuses()
        if tailscaleSettings.enabled {
            await refreshTailscaleStatus()
        }
        if mitmSettings.enableCapture {
            await refreshMitmCaptures()
        }
    }

    // MARK: - Tailscale Mesh Operations

    func refreshTailscaleStatus() async {
        guard isConnected else {
            tailscaleStatus = nil
            return
        }
        if let st: ConcordMeshStatus = try? await callTunnelDecoded(
            method: "mesh.status",
            params: ["network": "tailscale"]
        ) {
            tailscaleStatus = st
        }
    }

    func startTailscaleInteractiveLogin(forceNewLink: Bool = false) async {
        guard isConnected else {
            errorMessage = "请先启动 Concord 隧道后再执行 Tailscale 交互式登录"
            return
        }

        // 1. Check if tsnet already fetched an interactive login URL without restarting the backend.
        await refreshTailscaleStatus()
        if !forceNewLink {
            if let readyStr = tailscaleStatus?.login.url ?? runtimeSnapshot?.tailscaleBrief?.loginURL,
               !readyStr.isEmpty,
               let readyURL = URL(string: readyStr) {
                await UIApplication.shared.open(readyURL)
                return
            }
            if tailscaleStatus?.state == "running", tailscaleStatus?.own != nil {
                showBanner("Tailscale 已登录并在线")
                return
            }
        }

        guard !isRequestingTailscaleLogin else { return }
        isRequestingTailscaleLogin = true
        defer { isRequestingTailscaleLogin = false }

        do {
            // Only invoke `mesh.login` when explicitly requesting a fresh link or when tsnet is not already fetching one.
            let currentLoginPhase = tailscaleStatus?.login.state ?? "idle"
            if forceNewLink || currentLoginPhase != "fetching" {
                do {
                    _ = try await callTunnelRPC(method: "mesh.login", params: ["network": "tailscale"])
                } catch {
                    // If tsnet transitioned to ready or running in the meantime, continue polling status.
                    await refreshTailscaleStatus()
                    if let readyStr = tailscaleStatus?.login.url,
                       !readyStr.isEmpty,
                       let readyURL = URL(string: readyStr) {
                        await UIApplication.shared.open(readyURL)
                        return
                    }
                    if tailscaleStatus?.state == "running" {
                        showBanner("Tailscale 已登录并在线")
                        return
                    }
                    throw error
                }
            }

            // Wait up to 25 seconds (50 x 0.5s) for controlplane handshake over cellular / proxy.
            for _ in 0..<50 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard isConnected else { return }
                await refreshTailscaleStatus()
                if let urlStr = tailscaleStatus?.login.url ?? runtimeSnapshot?.tailscaleBrief?.loginURL,
                   !urlStr.isEmpty,
                   let url = URL(string: urlStr) {
                    await UIApplication.shared.open(url)
                    return
                }
                if tailscaleStatus?.state == "running", tailscaleStatus?.own != nil {
                    showBanner("Tailscale 已登录并在线")
                    return
                }
                if tailscaleStatus?.login.state == "failed",
                   let err = tailscaleStatus?.login.error,
                   !err.isEmpty {
                    let proxyHint = tailscaleSettings.dialerProxy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "\n\n提示：当前「前置拨号代理」为空（直连），若国内蜂窝网络直连 Tailscale 控制端受阻，建议将「前置拨号代理」设为 Proxy 后重试。"
                        : ""
                    errorMessage = "获取 Tailscale 授权链接失败：\(err)\(proxyHint)"
                    return
                }
            }

            if let err = tailscaleStatus?.login.error, !err.isEmpty {
                errorMessage = "获取 Tailscale 授权链接失败：\(err)"
            } else if tailscaleSettings.dialerProxy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errorMessage = "连接 Tailscale 控制端超时（当前为直连模式）。建议在上方「前置拨号代理」中选择 Proxy 走代理连接控制端后再点授权。"
            } else {
                errorMessage = "连接 Tailscale 控制端超时，请检查当前代理节点连通性后重试。"
            }
        } catch {
            errorMessage = "请求 Tailscale 登录失败：\(error.localizedDescription)"
        }
    }

    func applyTailscaleDialerProxy(_ proxyName: String) async {
        tailscaleSettings.dialerProxy = proxyName
        await hotReloadTunnelIfConnected()
        await refreshTailscaleStatus()
        if proxyName.isEmpty {
            showBanner("Tailscale 控制端已切换为直连")
        } else {
            showBanner("Tailscale 控制端已切换走「\(proxyName)」代理")
        }
    }

    func logoutTailscale() async {
        guard isConnected else { return }
        do {
            _ = try await callTunnelRPC(method: "mesh.logout", params: ["network": "tailscale"])
            await refreshTailscaleStatus()
            showBanner("已登出当前 Tailscale 节点")
        } catch {
            errorMessage = "Tailscale 登出失败：\(error.localizedDescription)"
        }
    }

    func pingTailscalePeer(address: String) async {
        guard isConnected else { return }
        do {
            let res: ConcordMeshPingResult = try await callTunnelDecoded(
                method: "mesh.ping",
                params: [
                    "network": "tailscale",
                    "addr": address,
                    "timeoutMs": 3000
                ]
            )
            peerPingResults[address] = res
            showBanner("Ping \(address): \(res.latencyMsString) (\(res.path.uppercased()))")
        } catch {
            errorMessage = "Tailscale Ping 失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Surge 6.11 AI Integration & MCP Exporters

    func generateRandomMcpApiKey() {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        mcpSettings.apiKey = "ck_\(token.prefix(28))"
        Task { await hotReloadTunnelIfConnected() }
    }

    var preferredMcpReachableHost: String {
        if mcpSettings.allowPeerAccess {
            if mcpSettings.exposeToTailnet,
               let tsIP = runtimeSnapshot?.tailscaleBrief?.ipv4 ?? tailscaleStatus?.own?.primaryIPv4,
               !tsIP.isEmpty {
                return tsIP
            }
            if let lanIP = Self.localWiFiIPv4Address() {
                return lanIP
            }
        }
        return "127.0.0.1"
    }

    var mcpEndpointURLString: String {
        "http://\(preferredMcpReachableHost):\(mcpSettings.port)/v1/mcp"
    }

    /// Matches Surge 6.11's "Claude Code Command" one-click exporter.
    func buildClaudeCodeMcpCommand() -> String {
        let trimmedKey = mcpSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedKey.isEmpty {
            return "claude mcp add --transport http concord \(mcpEndpointURLString)"
        }
        return "claude mcp add --transport http concord \(mcpEndpointURLString) --header \"Authorization: Bearer \(trimmedKey)\""
    }

    /// Matches Surge 6.11's "Codex Configuration" TOML one-click exporter.
    func buildCodexMcpToml() -> String {
        let trimmedKey = mcpSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = [
            "[mcp_servers.concord]",
            "url = \"\(mcpEndpointURLString)\""
        ]
        if !trimmedKey.isEmpty {
            lines.append("http_headers = { \"Authorization\" = \"Bearer \(trimmedKey)\" }")
        }
        return lines.joined(separator: "\n")
    }

    func buildMcpClientConfigJSON() -> String {
        var serverEntry: [String: Any] = [
            "type": "http",
            "url": mcpEndpointURLString
        ]
        let trimmedKey = mcpSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            serverEntry["headers"] = [
                "Authorization": "Bearer \(trimmedKey)",
                "X-Key": trimmedKey
            ]
        }
        let root: [String: Any] = [
            "mcpServers": [
                "concord": serverEntry
            ]
        ]
        if let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "{}"
    }

    static func localWiFiIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            if let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                if name == "en0" || name == "en1" {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(
                        addr,
                        socklen_t(addr.pointee.sa_len),
                        &hostname,
                        socklen_t(hostname.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    ) == 0 {
                        return String(cString: hostname)
                    }
                }
            }
            ptr = interface.ifa_next
        }
        return nil
    }

    // MARK: - Surge 6 Utilities: DNS Query, Rules, Core Stats, Outbound IP & Diagnostics

    func flushDNSCache() async {
        guard isConnected else { return }
        do {
            _ = try await callTunnelRPC(method: "dns.clearCache")
            _ = try await callTunnelRPC(method: "dns.flushFakeIp")
            showBanner("已清空 DNS 缓存与 Fake-IP 映射表")
        } catch {
            errorMessage = "清理 DNS 缓存失败：\(error.localizedDescription)"
        }
    }

    func queryDNS(domain: String, qtype: String) async throws -> ConcordDnsQueryResult {
        let clean = domain.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await callTunnelDecoded(
            method: "dns.query",
            params: [
                "name": clean,
                "qtype": qtype.uppercased()
            ]
        )
    }

    func refreshEffectiveRules() async {
        guard isConnected else {
            effectiveRules = []
            return
        }
        if let res: ConcordRuleList = try? await callTunnelDecoded(method: "rule.list") {
            effectiveRules = res.rules
        }
    }

    func refreshCoreStats() async {
        guard isConnected else {
            coreStatsBreakdown = nil
            return
        }
        if let raw = try? await callTunnelRPC(method: "core.stats", params: ["view": "detail"]) {
            coreStatsBreakdown = ConcordCoreStatsBreakdown.parse(from: raw)
        }
    }

    func releaseEngineMemory() async {
        guard isConnected else { return }
        _ = try? await callTunnelRPC(method: "core.releaseMemory")
        await pollRuntimeSnapshot()
        await refreshCoreStats()
        showBanner("已执行无损内存页回收")
    }

    func probeOutboundIP(proxyName: String? = nil) async {
        guard isConnected else { return }
        let targetProxy = (proxyName?.isEmpty == false ? proxyName! : nil)
            ?? primaryVisibleGroup?.name
            ?? "DIRECT"
        do {
            let raw: ConcordOutboundIpRaw = try await callTunnelDecoded(
                method: "probe.outboundIp",
                params: [
                    "proxy": targetProxy,
                    "urls": [
                        "https://api.ip.sb/geoip",
                        "https://ipinfo.io/json",
                        "https://1.1.1.1/cdn-cgi/trace"
                    ],
                    "timeout": 6000
                ]
            )
            let summary = ConcordOutboundIpSummary.parse(from: raw)
            outboundIpProbe = summary
            if let err = summary.error {
                errorMessage = "探测出口 IP 失败：\(err)"
            } else if proxyName != nil {
                showBanner("\(targetProxy) 出口: \(summary.ip) (\(summary.delayMs) ms)")
            }
        } catch {
            errorMessage = "探测出口 IP 失败：\(error.localizedDescription)"
        }
    }

    func runNetworkDiagnostics() async {
        guard isConnected else {
            errorMessage = "请先启动 Concord 隧道后再运行网络诊断"
            return
        }
        isRunningDiagnostics = true
        defer { isRunningDiagnostics = false }

        diagnosticSteps = [
            DiagnosticStepResult(id: "mem", title: "PacketTunnel 协议栈与内存预算", detail: "正在检查…", latencyText: nil, state: .running),
            DiagnosticStepResult(id: "dns", title: "Concord 内置加密 DNS 解析", detail: "正在查询 www.apple.com…", latencyText: nil, state: .running),
            DiagnosticStepResult(id: "proxy", title: "主策略组出站连通性测速", detail: "正在测试…", latencyText: nil, state: .running),
            DiagnosticStepResult(id: "ip", title: "代理公网出口 IP 与 ASN 探测", detail: "正在探测…", latencyText: nil, state: .running)
        ]
        if tailscaleSettings.enabled {
            diagnosticSteps.append(
                DiagnosticStepResult(id: "ts", title: "Tailscale 虚拟组网状态", detail: "正在读取 Mesh 状态…", latencyText: nil, state: .running)
            )
        }

        // Step 1: Memory & TUN health
        await pollRuntimeSnapshot()
        if let snap = runtimeSnapshot {
            let state: DiagnosticStepResult.State = snap.memoryFootprintMB < 38 ? .ok : .warning
            updateDiagStep(
                id: "mem",
                detail: "物理内存 \(String(format: "%.2f", snap.memoryFootprintMB)) / 50.0 MB · 活跃连接 \(snap.openConnectionCount) · \(networkOptions.congestionController.uppercased())",
                latencyText: ByteFormatter.formatUptime(snap.uptimeSeconds),
                state: state
            )
        } else {
            updateDiagStep(id: "mem", detail: "无法读取扩展运行快照", latencyText: nil, state: .failed)
        }

        // Step 2: Internal DNS benchmark
        let dnsStart = Date()
        do {
            let dnsRes = try await queryDNS(domain: "www.apple.com", qtype: "A")
            let elapsedMs = Int(Date().timeIntervalSince(dnsStart) * 1000)
            let ips = dnsRes.answers.map(\.data).prefix(3).joined(separator: ", ")
            if dnsRes.rcode == 0 && !dnsRes.answers.isEmpty {
                updateDiagStep(id: "dns", detail: "解析成功：\(ips)", latencyText: "\(elapsedMs) ms", state: .ok)
            } else {
                updateDiagStep(id: "dns", detail: "RCODE \(dnsRes.rcode)，无应答记录", latencyText: "\(elapsedMs) ms", state: .warning)
            }
        } catch {
            updateDiagStep(id: "dns", detail: error.localizedDescription, latencyText: nil, state: .failed)
        }

        // Step 3: Active policy latency
        let targetProxy = primaryVisibleGroup?.now ?? primaryVisibleGroup?.name ?? "DIRECT"
        if let delayRes: ConcordDelayResult = try? await callTunnelDecoded(
            method: "delay.test",
            params: [
                "proxy": targetProxy,
                "url": networkOptions.delayTestURL,
                "timeout": networkOptions.delayTestTimeoutMs
            ]
        ), delayRes.value > 0 {
            nodeDelays[targetProxy] = delayRes.value
            updateDiagStep(
                id: "proxy",
                detail: "策略「\(targetProxy)」HTTP 204 连通正常",
                latencyText: "\(delayRes.value) ms",
                state: delayRes.value < 450 ? .ok : .warning
            )
        } else {
            updateDiagStep(id: "proxy", detail: "策略「\(targetProxy)」探测超时或不可达", latencyText: "超时", state: .failed)
        }

        // Step 4: Outbound IP probe
        await probeOutboundIP(proxyName: targetProxy)
        if let ip = outboundIpProbe, ip.error == nil {
            let meta = [ip.country, ip.org].compactMap { $0 }.joined(separator: " · ")
            updateDiagStep(
                id: "ip",
                detail: meta.isEmpty ? "出口 IP: \(ip.ip)" : "\(ip.ip) (\(meta))",
                latencyText: "\(ip.delayMs) ms",
                state: .ok
            )
        } else {
            updateDiagStep(id: "ip", detail: outboundIpProbe?.error ?? "未能获取公网出口 IP", latencyText: nil, state: .warning)
        }

        // Step 5: Tailscale Mesh
        if tailscaleSettings.enabled {
            await refreshTailscaleStatus()
            if let ts = tailscaleStatus {
                let ipText = ts.own?.primaryIPv4 ?? "无 IPv4"
                let peersOnline = ts.peers.filter(\.online).count
                updateDiagStep(
                    id: "ts",
                    detail: "状态 \(ts.state.uppercased()) · 本机 \(ipText) · 在线设备 \(peersOnline)/\(ts.peers.count)",
                    latencyText: ts.state == "running" ? "ONLINE" : ts.state,
                    state: ts.state == "running" ? .ok : .warning
                )
            } else {
                updateDiagStep(id: "ts", detail: "无法读取 Tailscale 状态", latencyText: nil, state: .failed)
            }
        }
    }

    private func updateDiagStep(id: String, detail: String, latencyText: String?, state: DiagnosticStepResult.State) {
        if let idx = diagnosticSteps.firstIndex(where: { $0.id == id }) {
            diagnosticSteps[idx].detail = detail
            diagnosticSteps[idx].latencyText = latencyText
            diagnosticSteps[idx].state = state
        }
    }

    // MARK: - Surge 6 cURL & HAR 1.2 Exporters

    static func buildCurlCommand(
        summary: ConcordMitmExchangeSummary,
        detail: ConcordMitmExchangeDetail?,
        requestBody: ConcordMitmBody?
    ) -> String {
        func shellQuote(_ s: String) -> String {
            "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }

        var parts = ["curl"]
        let method = (detail?.method ?? summary.method).uppercased()
        if method != "GET" {
            parts.append("-X \(method)")
        }
        parts.append("--compressed")

        if let headers = detail?.requestHeader {
            for key in headers.keys.sorted() {
                let lower = key.lowercased()
                if lower == "content-length" || lower == "host" { continue }
                for val in headers[key] ?? [] {
                    parts.append("-H \(shellQuote("\(key): \(val)"))")
                }
            }
        }

        if let bodyData = requestBody?.decodedData, !bodyData.isEmpty,
           let bodyStr = String(data: bodyData, encoding: .utf8) {
            parts.append("--data-raw \(shellQuote(bodyStr))")
        }

        parts.append(shellQuote(detail?.url ?? summary.url))
        return parts.joined(separator: " \\\n  ")
    }

    func exportCapturesHARFileURL() async throws -> URL {
        guard isConnected else {
            throw NSError(domain: "ConcordHAR", code: 1, userInfo: [NSLocalizedDescriptionKey: "隧道未运行"])
        }
        await refreshMitmCaptures()
        let exchanges = mitmCaptureAnswer?.exchanges ?? []
        var entries: [[String: Any]] = []

        for ex in exchanges.prefix(40) {
            let (detail, reqBody, respBody) = await fetchMitmExchangeDetail(id: ex.id)
            var reqHeaders: [[String: String]] = []
            if let hdrs = detail?.requestHeader {
                for (k, vals) in hdrs {
                    for v in vals { reqHeaders.append(["name": k, "value": v]) }
                }
            }
            var respHeaders: [[String: String]] = []
            if let hdrs = detail?.responseHeader {
                for (k, vals) in hdrs {
                    for v in vals { respHeaders.append(["name": k, "value": v]) }
                }
            }

            var requestObj: [String: Any] = [
                "method": ex.method,
                "url": ex.url,
                "httpVersion": detail?.proto ?? "HTTP/1.1",
                "cookies": [[String: Any]](),
                "headers": reqHeaders,
                "queryString": [[String: Any]](),
                "headersSize": -1,
                "bodySize": ex.requestSize
            ]
            if let qb = reqBody?.decodedData, !qb.isEmpty {
                requestObj["postData"] = [
                    "mimeType": "application/octet-stream",
                    "text": String(data: qb, encoding: .utf8) ?? qb.base64EncodedString()
                ]
            }

            var contentObj: [String: Any] = [
                "size": ex.responseSize,
                "mimeType": ex.contentType ?? "application/octet-stream"
            ]
            if let pb = respBody {
                if let utf8 = pb.decodedData.flatMap({ String(data: $0, encoding: .utf8) }) {
                    contentObj["text"] = utf8
                } else {
                    contentObj["text"] = pb.data
                    contentObj["encoding"] = "base64"
                }
            }

            let entry: [String: Any] = [
                "startedDateTime": ex.start,
                "time": ex.duration,
                "request": requestObj,
                "response": [
                    "status": ex.status,
                    "statusText": "",
                    "httpVersion": detail?.proto ?? "HTTP/1.1",
                    "cookies": [[String: Any]](),
                    "headers": respHeaders,
                    "content": contentObj,
                    "redirectURL": "",
                    "headersSize": -1,
                    "bodySize": ex.responseSize
                ],
                "cache": [String: Any](),
                "timings": [
                    "send": 0,
                    "wait": detail?.ttfb ?? ex.duration,
                    "receive": max(0, ex.duration - (detail?.ttfb ?? 0))
                ]
            ]
            entries.append(entry)
        }

        let harRoot: [String: Any] = [
            "log": [
                "version": "1.2",
                "creator": [
                    "name": "Concord iOS",
                    "version": "1.2.0"
                ],
                "entries": entries
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: harRoot, options: [.prettyPrinted])
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent("Concord-Captures.har")
        try data.write(to: outURL, options: .atomic)
        return outURL
    }

    // MARK: - Profiles & Subscriptions

    func setActiveProfile(_ id: UUID) async {
        activeProfileId = id
        saveState()
        await hotReloadTunnelIfConnected()
    }

    func setRoutingMode(_ mode: String) async {
        guard networkOptions.routingMode != mode else { return }
        networkOptions.routingMode = mode
        saveState()
        if isConnected {
            _ = try? await callTunnelRPC(method: "config.patch", params: ["mode": mode])
            await hotReloadTunnelIfConnected()
        }
    }

    func importSubscription(name: String, urlString: String) async throws {
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw URLError(.badURL)
        }

        let (yamlText, quota, resolvedName) = try await fetchRemoteSubscription(url: url, preferredName: name)
        let issues = try await validateComposedYAML(baseYAML: yamlText)
        let fatalErrors = issues.filter { ($0.severity ?? "error") == "error" }
        if !fatalErrors.isEmpty, let first = fatalErrors.first {
            throw NSError(
                domain: "ConcordProfile",
                code: 422,
                userInfo: [NSLocalizedDescriptionKey: "配置校验未通过：\(first.message)"]
            )
        }

        let newProfile = ConcordProfileItem(
            name: resolvedName,
            subscriptionURL: trimmedURL,
            yamlText: yamlText,
            updatedAt: Date(),
            quota: quota
        )
        profiles.append(newProfile)
        activeProfileId = newProfile.id
        saveState()
        showBanner("订阅「\(resolvedName)」已导入")
        await hotReloadTunnelIfConnected()
    }

    func updateSubscriptionProfile(_ profileId: UUID) async {
        guard let idx = profiles.firstIndex(where: { $0.id == profileId }),
              let subURL = profiles[idx].subscriptionURL,
              let url = URL(string: subURL) else {
            return
        }
        isBusy = true
        defer { isBusy = false }

        do {
            let (yamlText, quota, _) = try await fetchRemoteSubscription(url: url, preferredName: profiles[idx].name)
            profiles[idx].yamlText = yamlText
            profiles[idx].updatedAt = Date()
            if let quota {
                profiles[idx].quota = quota
            }
            saveState()
            showBanner("已更新订阅「\(profiles[idx].name)」")
            if activeProfileId == profileId {
                await hotReloadTunnelIfConnected()
            }
        } catch {
            errorMessage = "更新订阅失败：\(error.localizedDescription)"
        }
    }

    func saveManualProfile(existingId: UUID?, name: String, subscriptionURL: String?, yamlText: String) async {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未命名配置" : name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSub = subscriptionURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSub = (cleanSub?.isEmpty == false) ? cleanSub : nil

        if let existingId, let idx = profiles.firstIndex(where: { $0.id == existingId }) {
            profiles[idx].name = cleanName
            profiles[idx].subscriptionURL = normalizedSub
            profiles[idx].yamlText = yamlText
            profiles[idx].updatedAt = Date()
            saveState()
            if activeProfileId == existingId {
                await hotReloadTunnelIfConnected()
            }
        } else {
            let item = ConcordProfileItem(
                name: cleanName,
                subscriptionURL: normalizedSub,
                yamlText: yamlText,
                updatedAt: Date()
            )
            profiles.append(item)
            activeProfileId = item.id
            saveState()
            await hotReloadTunnelIfConnected()
        }
    }

    func deleteProfiles(at offsets: IndexSet) async {
        profiles.remove(atOffsets: offsets)
        if profiles.isEmpty {
            profiles = [.builtInDefault]
        }
        if !profiles.contains(where: { $0.id == activeProfileId }) {
            activeProfileId = profiles.first?.id
            await hotReloadTunnelIfConnected()
        } else {
            saveState()
        }
    }

    func validateComposedYAML(baseYAML: String) async throws -> [ConcordValidateIssue] {
        try await ConcordCoreSession.shared.ensureInitialized(homeURL: localCoreHomeURL, workerThreads: 1)
        let composed = ProfileComposer.compose(
            baseYAML: baseYAML,
            routingMode: networkOptions.routingMode,
            enableIPv6: networkOptions.enableIPv6,
            mitm: mitmSettings,
            modules: modules,
            tailscale: tailscaleSettings,
            systemVersionString: ProcessInfo.processInfo.operatingSystemVersionString
        )
        return try await ConcordCoreSession.shared.validateProfileText(homeURL: localCoreHomeURL, yamlText: composed)
    }

    private func fetchRemoteSubscription(url: URL, preferredName: String) async throws -> (String, SubscriptionQuota?, String) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        req.setValue("ClashMetaForAndroid/2.11.5 mihomo/1.19.34 Concord/0.1.1", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(
                domain: "ConcordSubscription",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP 状态码 \(http.statusCode)"]
            )
        }
        guard var text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(
                domain: "ConcordSubscription",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "订阅返回内容为空或不是有效的 UTF-8 文本"]
            )
        }

        if !text.contains("proxies:") && !text.contains("proxy-providers:") && !text.contains("rules:") {
            try? await ConcordCoreSession.shared.ensureInitialized(homeURL: localCoreHomeURL, workerThreads: 1)
            if let convertedRaw = try? await ConcordCoreSession.shared.convertSubscriptionText(
                homeURL: localCoreHomeURL,
                rawText: text
            ),
               let obj = try? JSONSerialization.jsonObject(with: convertedRaw) as? [String: Any],
               let proxiesObj = obj["proxies"] as? [[String: Any]],
               !proxiesObj.isEmpty,
               let proxiesJSON = try? JSONSerialization.data(withJSONObject: proxiesObj),
               let proxiesJSONStr = String(data: proxiesJSON, encoding: .utf8) {
                let names = proxiesObj.compactMap { $0["name"] as? String }.map { ProfileComposer.jsonQuoted($0) }.joined(separator: ", ")
                text = """
                mode: rule
                proxies: \(proxiesJSONStr)
                proxy-groups:
                  - name: Proxy
                    type: select
                    proxies: [\(names), DIRECT]
                rules:
                  - GEOIP,LAN,DIRECT,no-resolve
                  - MATCH,Proxy
                """
            }
        }

        var quota: SubscriptionQuota?
        if let http = response as? HTTPURLResponse {
            for (k, v) in http.allHeaderFields {
                if String(describing: k).lowercased() == "subscription-userinfo" {
                    quota = SubscriptionQuota.parse(headerValue: String(describing: v))
                    break
                }
            }
        }

        let trimmedPreferred = preferredName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedPreferred.isEmpty ? (url.host ?? "远程订阅") : trimmedPreferred
        return (text, quota, finalName)
    }

    // MARK: - Surge / Loon / QX / Stash Modules, Script Resource Cache & Panels

    var activeModulePanels: [SurgeModulePanelDef] {
        modules
            .filter(\.enabled)
            .flatMap { ModuleResourceSupport.parsePanelsAndTaskScripts(for: $0).panels }
    }

    func inspectModuleText(_ rawText: String, arguments: [String: String] = [:]) async throws -> ConcordMitmModuleView {
        try await ConcordCoreSession.shared.ensureInitialized(homeURL: localCoreHomeURL, workerThreads: 1)
        ModuleResourceSupport.seedInspectorManagedResources(modules: modules, homeURL: localCoreHomeURL)
        let params: [String: Any] = [
            "text": rawText,
            "arguments": arguments,
            "language": "zh-Hans",
            "systemVersion": ProcessInfo.processInfo.operatingSystemVersionString
        ]
        return try await ConcordCoreSession.shared.call(method: "mitm.readModule", paramsObject: params)
    }

    /// Downloads any remote `script-path` / `jq-path` URLs referenced in `rawText` (with jsDelivr mirror fallback),
    /// merges them with `existingCache`, and seeds `localCoreHomeURL` before returning the updated map.
    private func prefetchModuleResources(
        rawText: String,
        existingCache: [String: String]?,
        forceRefresh: Bool
    ) async -> (cache: [String: String], failures: [String]) {
        let urls = ModuleResourceSupport.extractRemoteResourceURLs(from: rawText)
        var cache = existingCache ?? [:]
        cache = cache.filter { urls.contains($0.key) }
        var failures: [String] = []

        for url in urls {
            if !forceRefresh, let existing = cache[url], !existing.isEmpty {
                continue
            }
            do {
                let downloaded = try await ModuleResourceSupport.fetchUTF8WithMirrorFallback(urlString: url)
                cache[url] = downloaded
            } catch {
                failures.append("\(url): \(error.localizedDescription)")
            }
        }

        if !cache.isEmpty {
            let tempMod = InstalledSurgeModule(name: "staging", rawText: rawText, cachedScripts: cache)
            ModuleResourceSupport.seedInspectorManagedResources(
                modules: modules + [tempMod],
                homeURL: localCoreHomeURL
            )
        }
        return (cache, failures)
    }

    func autoHealMissingModuleScripts() async {
        var didUpdateAny = false
        for idx in modules.indices {
            let urls = ModuleResourceSupport.extractRemoteResourceURLs(from: modules[idx].rawText)
            guard !urls.isEmpty else { continue }
            let current = modules[idx].cachedScripts ?? [:]
            let missing = urls.contains { current[$0]?.isEmpty ?? true }
            guard missing else { continue }

            let (updatedCache, _) = await prefetchModuleResources(
                rawText: modules[idx].rawText,
                existingCache: current,
                forceRefresh: false
            )
            if updatedCache != current {
                modules[idx].cachedScripts = updatedCache
                if let view = try? await inspectModuleText(modules[idx].rawText, arguments: modules[idx].arguments) {
                    modules[idx].issueCount = view.issues.values.reduce(0) { $0 + $1.count }
                }
                didUpdateAny = true
            }
        }
        if didUpdateAny {
            saveState()
            await hotReloadTunnelIfConnected()
        }
    }

    func syncModuleScripts(moduleId: UUID, forceRefresh: Bool = true, silent: Bool = false) async {
        guard let idx = modules.firstIndex(where: { $0.id == moduleId }) else { return }
        guard !syncingModuleIds.contains(moduleId) else { return }
        syncingModuleIds.insert(moduleId)
        defer { syncingModuleIds.remove(moduleId) }

        let mod = modules[idx]
        let urls = ModuleResourceSupport.extractRemoteResourceURLs(from: mod.rawText)
        guard !urls.isEmpty else {
            if !silent {
                showBanner("该模块未引用外部脚本资源")
            }
            return
        }

        let (updatedCache, failures) = await prefetchModuleResources(
            rawText: mod.rawText,
            existingCache: mod.cachedScripts,
            forceRefresh: forceRefresh
        )

        if let currentIdx = modules.firstIndex(where: { $0.id == moduleId }) {
            modules[currentIdx].cachedScripts = updatedCache
            ModuleResourceSupport.seedInspectorManagedResources(modules: modules, homeURL: localCoreHomeURL)
            if let view = try? await inspectModuleText(modules[currentIdx].rawText, arguments: modules[currentIdx].arguments) {
                modules[currentIdx].issueCount = view.issues.values.reduce(0) { $0 + $1.count }
            }
            modules[currentIdx].updatedAt = Date()
            saveState()
            await hotReloadTunnelIfConnected()
        }

        if !silent {
            if failures.isEmpty {
                showBanner("已同步 \(updatedCache.count) 个远程脚本资源")
            } else {
                errorMessage = "部分脚本拉取失败：\n\(failures.joined(separator: "\n"))"
            }
        }
    }

    func importModuleFromURL(_ urlString: String) async throws {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw URLError(.badURL)
        }

        let text = try await ModuleResourceSupport.fetchUTF8WithMirrorFallback(urlString: trimmed)
        let fallbackName = url.deletingPathExtension().lastPathComponent
        try await saveOrUpdateModule(existingId: nil, fallbackName: fallbackName, sourceURL: trimmed, rawText: text, arguments: [:])
    }

    func saveOrUpdateModule(
        existingId: UUID?,
        fallbackName: String,
        sourceURL: String?,
        rawText: String,
        arguments: [String: String]
    ) async throws {
        let priorCache = existingId.flatMap { id in modules.first(where: { $0.id == id })?.cachedScripts }
        let (prefetchedScripts, _) = await prefetchModuleResources(
            rawText: rawText,
            existingCache: priorCache,
            forceRefresh: false
        )

        let view = try await inspectModuleText(rawText, arguments: arguments)

        var mergedArgs = arguments
        let validArgKeys = Set(view.arguments.map(\.name))
        mergedArgs = mergedArgs.filter { validArgKeys.contains($0.key) }
        for arg in view.arguments where mergedArgs[arg.name] == nil {
            mergedArgs[arg.name] = arg.defaultValue
        }

        let rewriteKeys = ["url-rewrite", "header-rewrite", "body-rewrite", "map-local", "request-body-mock"]
        let rewriteLines = rewriteKeys.reduce(0) { acc, key in
            acc + (view.views[key]?.count ?? 0)
        }
        let issueTotal = view.issues.values.reduce(0) { $0 + $1.count }
        let resolvedName = (view.meta.name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? (fallbackName.isEmpty ? "未命名模块" : fallbackName)

        if let existingId, let idx = modules.firstIndex(where: { $0.id == existingId }) {
            modules[idx].name = resolvedName
            modules[idx].subtitle = view.meta.desc ?? ""
            modules[idx].author = view.meta.author ?? ""
            modules[idx].category = view.meta.category ?? ""
            modules[idx].format = view.format
            modules[idx].sourceURL = sourceURL
            modules[idx].rawText = rawText
            modules[idx].arguments = mergedArgs
            modules[idx].declaredArguments = view.arguments
            modules[idx].ruleCount = view.rules.count + view.ruleSets.count
            modules[idx].scriptCount = view.declaredScripts.count
            modules[idx].rewriteCount = rewriteLines
            modules[idx].asksConsent = view.asksConsent
            modules[idx].issueCount = issueTotal
            modules[idx].cachedScripts = prefetchedScripts.isEmpty ? nil : prefetchedScripts
            modules[idx].updatedAt = Date()
        } else {
            let item = InstalledSurgeModule(
                name: resolvedName,
                subtitle: view.meta.desc ?? "",
                author: view.meta.author ?? "",
                category: view.meta.category ?? "",
                format: view.format,
                sourceURL: sourceURL,
                rawText: rawText,
                enabled: true,
                arguments: mergedArgs,
                declaredArguments: view.arguments,
                ruleCount: view.rules.count + view.ruleSets.count,
                scriptCount: view.declaredScripts.count,
                rewriteCount: rewriteLines,
                asksConsent: view.asksConsent,
                issueCount: issueTotal,
                updatedAt: Date(),
                cachedScripts: prefetchedScripts.isEmpty ? nil : prefetchedScripts
            )
            modules.append(item)
        }

        ModuleResourceSupport.seedInspectorManagedResources(modules: modules, homeURL: localCoreHomeURL)
        saveState()
        await hotReloadTunnelIfConnected()
    }

    func toggleModule(_ moduleId: UUID, enabled: Bool) async {
        guard let idx = modules.firstIndex(where: { $0.id == moduleId }) else { return }
        modules[idx].enabled = enabled
        await hotReloadTunnelIfConnected()
    }

    func updateAllRemoteModules() async {
        let remoteIds = modules.filter { ($0.sourceURL?.isEmpty == false) }.map(\.id)
        guard !remoteIds.isEmpty else { return }
        isBusy = true
        defer { isBusy = false }

        var updatedCount = 0
        for id in remoteIds {
            guard let mod = modules.first(where: { $0.id == id }),
                  let urlStr = mod.sourceURL else { continue }
            if let text = try? await ModuleResourceSupport.fetchUTF8WithMirrorFallback(urlString: urlStr),
               !text.isEmpty {
                let (refreshedScripts, _) = await prefetchModuleResources(
                    rawText: text,
                    existingCache: mod.cachedScripts,
                    forceRefresh: true
                )
                if let idx = modules.firstIndex(where: { $0.id == id }) {
                    modules[idx].cachedScripts = refreshedScripts.isEmpty ? nil : refreshedScripts
                }
                try? await saveOrUpdateModule(
                    existingId: mod.id,
                    fallbackName: mod.name,
                    sourceURL: mod.sourceURL,
                    rawText: text,
                    arguments: mod.arguments
                )
                updatedCount += 1
            }
        }
        if isConnected {
            _ = try? await callTunnelRPC(method: "mitm.fetchModule", params: [:])
            await refreshModuleStatuses()
        }
        showBanner("已更新 \(updatedCount) 个远程模块及脚本")
    }

    func deleteModules(at offsets: IndexSet) async {
        modules.remove(atOffsets: offsets)
        await hotReloadTunnelIfConnected()
    }

    func refreshModuleStatuses() async {
        guard isConnected else {
            moduleStatuses = [:]
            return
        }
        if let statusList: ConcordMitmModuleStatusList = try? await callTunnelDecoded(method: "mitm.moduleStatus") {
            var map: [String: ConcordMitmModuleStatus] = [:]
            for st in statusList.modules {
                map[st.name] = st
            }
            moduleStatuses = map
        }
    }

    func refetchModuleScripts(engineKey: String?) async {
        if let engineKey,
           let matched = modules.first(where: { $0.engineKey == engineKey }) {
            await syncModuleScripts(moduleId: matched.id, forceRefresh: true, silent: false)
        } else {
            for mod in modules {
                await syncModuleScripts(moduleId: mod.id, forceRefresh: true, silent: true)
            }
            showBanner("全部模块远程脚本资源已同步")
        }
        if isConnected {
            var params: [String: Any] = [:]
            if let engineKey {
                params["name"] = engineKey
            }
            _ = try? await callTunnelRPC(method: "mitm.fetchModule", params: params)
            await refreshModuleStatuses()
        }
    }

    @discardableResult
    func runModuleTaskScript(scriptName: String, panelId: String? = nil, fallbackTitle: String? = nil) async -> ConcordMitmScriptOutput? {
        guard isConnected else {
            errorMessage = "请先启动 VPN 隧道后再运行模块脚本"
            return nil
        }
        guard !runningScriptNames.contains(scriptName) else { return nil }
        runningScriptNames.insert(scriptName)
        defer { runningScriptNames.remove(scriptName) }

        do {
            let resp: ConcordMitmScriptRunResponse = try await callTunnelDecoded(
                method: "mitm.runScript",
                params: ["name": scriptName]
            )
            let out = resp.result
            if let panelId {
                var parsedTitle = fallbackTitle ?? scriptName
                var parsedContent = out.result
                var parsedStyle = out.error.isEmpty ? "info" : "error"

                if let data = out.result.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let t = obj["title"] as? String, !t.isEmpty {
                        parsedTitle = t
                    }
                    if let c = obj["content"] as? String, !c.isEmpty {
                        parsedContent = c
                    }
                    if let s = obj["style"] as? String, !s.isEmpty {
                        parsedStyle = s
                    }
                }
                if parsedContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    parsedContent = out.error.isEmpty
                        ? (out.logs.isEmpty ? "脚本执行完成" : out.logs.joined(separator: "\n"))
                        : out.error
                }

                panelStates[panelId] = SurgePanelRuntimeState(
                    title: parsedTitle,
                    content: parsedContent,
                    style: parsedStyle,
                    logs: out.logs,
                    error: out.error.isEmpty ? nil : out.error,
                    updatedAt: Date()
                )
            }

            if !out.error.isEmpty {
                errorMessage = "脚本「\(scriptName)」执行报错：\(out.error)"
            } else {
                showBanner("已执行「\(scriptName)」")
            }
            return out
        } catch {
            errorMessage = "运行脚本「\(scriptName)」失败：\(error.localizedDescription)"
            return nil
        }
    }

    // MARK: - MITM Live HTTP Capture Inspector

    func refreshMitmCaptures(searchText: String = "") async {
        guard isConnected else {
            mitmCaptureAnswer = nil
            return
        }
        var filter: [String: Any] = [:]
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            filter["text"] = trimmed
        }
        if let ans: ConcordMitmQueryAnswer = try? await callTunnelDecoded(
            method: "mitm.query",
            params: ["filter": filter, "limit": 64]
        ) {
            mitmCaptureAnswer = ans
        }
    }

    func fetchMitmExchangeDetail(id: Int64) async -> (ConcordMitmExchangeDetail?, ConcordMitmBody?, ConcordMitmBody?) {
        guard isConnected else { return (nil, nil, nil) }
        let detailRes: ConcordMitmExchangeResult? = try? await callTunnelDecoded(
            method: "mitm.exchange",
            params: ["id": id]
        )
        let reqBodyRes: ConcordMitmBodyResult? = try? await callTunnelDecoded(
            method: "mitm.body",
            params: ["id": id, "response": false]
        )
        let respBodyRes: ConcordMitmBodyResult? = try? await callTunnelDecoded(
            method: "mitm.body",
            params: ["id": id, "response": true]
        )
        return (detailRes?.result, reqBodyRes?.result, respBodyRes?.result)
    }

    // MARK: - Proxy Groups, Delay Tests & Providers

    func refreshProxyGroups() async {
        guard isConnected else { return }
        if let groups: ConcordProxyGroups = try? await callTunnelDecoded(method: "proxy.groups") {
            proxyGroups = groups
        }
        if let states: ConcordProxyStates = try? await callTunnelDecoded(method: "proxy.states") {
            var delays = nodeDelays
            for p in states.proxies {
                if let last = p.history.last, last.effectiveDelay > 0 {
                    delays[p.name] = last.effectiveDelay
                }
            }
            nodeDelays = delays
        }
    }

    func selectProxy(group: String, proxy: String) async {
        if proxy.isEmpty {
            proxySelections.removeValue(forKey: group)
        } else {
            proxySelections[group] = proxy
        }
        saveState()
        guard isConnected else { return }
        do {
            _ = try await callTunnelRPC(
                method: "proxy.select",
                params: ["group": group, "proxy": proxy]
            )
            await refreshProxyGroups()
        } catch {
            errorMessage = "切换节点失败：\(error.localizedDescription)"
        }
    }

    func testSingleProxyDelay(proxyName: String, testURL: String?) async {
        guard isConnected else { return }
        let url = (testURL?.isEmpty == false ? testURL! : networkOptions.delayTestURL)
        if let res: ConcordDelayResult = try? await callTunnelDecoded(
            method: "delay.test",
            params: [
                "proxy": proxyName,
                "url": url,
                "timeout": networkOptions.delayTestTimeoutMs
            ]
        ) {
            nodeDelays[proxyName] = res.value
        }
    }

    func testGroupDelays(group: ConcordGroupInfo) async {
        guard isConnected, let members = group.all, !members.isEmpty else { return }
        testingGroupNames.insert(group.name)
        defer { testingGroupNames.remove(group.name) }

        let testURL = group.testUrl.isEmpty ? networkOptions.delayTestURL : group.testUrl
        let timeoutMs = networkOptions.delayTestTimeoutMs
        await withTaskGroup(of: (String, Int?).self) { taskGroup in
            for member in members {
                taskGroup.addTask { [weak self] in
                    guard let self else { return (member, nil) }
                    let res: ConcordDelayResult? = try? await self.callTunnelDecoded(
                        method: "delay.test",
                        params: [
                            "proxy": member,
                            "url": testURL,
                            "timeout": timeoutMs
                        ]
                    )
                    return (member, res?.value)
                }
            }
            for await (member, val) in taskGroup {
                if let val {
                    nodeDelays[member] = val
                }
            }
        }
        await refreshProxyGroups()
    }

    func testAllVisibleGroups() async {
        guard isConnected, let pg = proxyGroups else { return }
        isTestingAllGroups = true
        defer { isTestingAllGroups = false }

        var uniqueTargets: [(String, String)] = []
        var seen = Set<String>()
        for g in pg.groups where !g.hidden {
            let url = g.testUrl.isEmpty ? networkOptions.delayTestURL : g.testUrl
            for m in g.all ?? [] where !seen.contains(m) {
                seen.insert(m)
                uniqueTargets.append((m, url))
            }
        }

        let timeoutMs = networkOptions.delayTestTimeoutMs
        await withTaskGroup(of: (String, Int?).self) { taskGroup in
            for (member, url) in uniqueTargets {
                taskGroup.addTask { [weak self] in
                    guard let self else { return (member, nil) }
                    let res: ConcordDelayResult? = try? await self.callTunnelDecoded(
                        method: "delay.test",
                        params: ["proxy": member, "url": url, "timeout": timeoutMs]
                    )
                    return (member, res?.value)
                }
            }
            for await (member, val) in taskGroup {
                if let val {
                    nodeDelays[member] = val
                }
            }
        }
        await refreshProxyGroups()
        showBanner("已完成 \(uniqueTargets.count) 个策略节点的延迟测试")
    }

    func refreshProviders() async {
        guard isConnected else { return }
        if let list: ConcordProviderList = try? await callTunnelDecoded(method: "provider.list") {
            providers = list.providers
        }
    }

    func updateProvider(name: String) async {
        guard isConnected else { return }
        do {
            _ = try await callTunnelRPC(method: "provider.update", params: ["name": name])
            await refreshProviders()
            await refreshProxyGroups()
            showBanner("已更新外部资源「\(name)」")
        } catch {
            errorMessage = "更新外部资源失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Connections & Logs

    func closeConnection(id: UInt64) async {
        guard isConnected else { return }
        _ = try? await callTunnelRPC(method: "connection.close", params: ["ids": [id]])
        await pollRuntimeSnapshot()
    }

    func closeAllConnections() async {
        guard isConnected else { return }
        _ = try? await callTunnelRPC(method: "connection.close", params: ["all": true])
        await pollRuntimeSnapshot()
        showBanner("已断开全部活跃连接")
    }

    func clearTunnelLogs() async {
        guard isConnected else { return }
        _ = try? await sendExtensionRequest(.clearLogs)
        await pollRuntimeSnapshot()
    }

    // MARK: - Extension IPC Transport

    func pollRuntimeSnapshot() async {
        guard let resp = try? await sendExtensionRequest(.snapshot),
              resp.ok,
              let data = resp.payload,
              let snap = try? JSONDecoder().decode(TunnelIPC.RuntimeSnapshot.self, from: data) else {
            return
        }
        runtimeSnapshot = snap
        peakDownRate = max(peakDownRate, snap.traffic.down)
        peakUpRate = max(peakUpRate, snap.traffic.up)

        var nextDown = downRateHistory
        nextDown.append(snap.traffic.down)
        if nextDown.count > 48 { nextDown.removeFirst(nextDown.count - 48) }
        downRateHistory = nextDown

        var nextUp = upRateHistory
        nextUp.append(snap.traffic.up)
        if nextUp.count > 48 { nextUp.removeFirst(nextUp.count - 48) }
        upRateHistory = nextUp
    }

    private func callTunnelDecoded<T: Decodable>(method: String, params: [String: Any] = [:]) async throws -> T {
        let raw = try await callTunnelRPC(method: method, params: params)
        return try JSONDecoder().decode(T.self, from: raw)
    }

    @discardableResult
    private func callTunnelRPC(method: String, params: [String: Any] = [:]) async throws -> Data {
        let paramsData = try JSONSerialization.data(withJSONObject: params)
        let resp = try await sendExtensionRequest(.rpc(method: method, paramsJSON: paramsData))
        if !resp.ok {
            throw NSError(
                domain: "ConcordTunnelIPC",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: resp.error ?? "扩展请求失败"]
            )
        }
        return resp.payload ?? Data("{}".utf8)
    }

    private func sendExtensionRequest(_ request: TunnelIPC.AppRequest) async throws -> TunnelIPC.AppResponse {
        guard let session = tunnelManager?.connection as? NETunnelProviderSession else {
            throw NSError(
                domain: "ConcordTunnelIPC",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "VPN 隧道会话尚未就绪"]
            )
        }
        let reqData = try JSONEncoder().encode(request)
        let replyData: Data? = try await withCheckedThrowingContinuation { continuation in
            do {
                try session.sendProviderMessage(reqData) { responseData in
                    continuation.resume(returning: responseData)
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }
        guard let replyData,
              let decoded = try? JSONDecoder().decode(TunnelIPC.AppResponse.self, from: replyData) else {
            throw NSError(
                domain: "ConcordTunnelIPC",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "隧道扩展未返回响应"]
            )
        }
        return decoded
    }

    func showBanner(_ text: String) {
        bannerMessage = text
        Task {
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if bannerMessage == text {
                bannerMessage = nil
            }
        }
    }
}
