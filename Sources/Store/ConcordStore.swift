import Combine
import Darwin
import Foundation
import NetworkExtension
import Security
import UIKit

enum ConcordTab: Int, Hashable {
    case home = 0
    case policy = 1
    case requests = 2
    case more = 3
}

enum RequestsSubTab: String, CaseIterable {
    case connections = "活跃连接"
    case captures = "HTTP 抓包"
    case logs = "内核日志"
}

enum MoreRoute: Hashable {
    case profiles
    case modules
    case mitm
    case tailscale
    case mcp
    case networkStack
}

@MainActor
final class ConcordStore: ObservableObject {
    // MARK: - Navigation State

    @Published var selectedTab: ConcordTab = .home
    @Published var requestsSubTab: RequestsSubTab = .connections
    @Published var moreNavigationPath: [MoreRoute] = []

    // MARK: - Published Runtime State

    @Published var vpnStatus: NEVPNStatus = .invalid
    @Published var isBusy: Bool = false
    @Published var bannerMessage: String?
    @Published var errorMessage: String?

    @Published var profiles: [ConcordProfileItem] = []
    @Published var activeProfileId: UUID?
    @Published var proxySelections: [String: String] = [:]
    @Published var networkOptions = TunnelNetworkOptions()

    @Published var mitmSettings = ManagedMitmSettings()
    @Published var modules: [InstalledSurgeModule] = []
    @Published var caCertificate: ConcordMitmCertificateInfo?
    @Published var moduleStatuses: [String: ConcordMitmModuleStatus] = [:]
    @Published var mitmCaptureAnswer: ConcordMitmQueryAnswer?

    @Published var tailscaleSettings = ManagedTailscaleSettings()
    @Published var tailscaleStatus: ConcordMeshStatus?
    @Published var peerPingResults: [String: ConcordMeshPingResult] = [:]

    @Published var mcpSettings = ManagedMcpSettings()

    @Published var proxyGroups: ConcordProxyGroups?
    @Published var nodeDelays: [String: Int] = [:]
    @Published var testingGroupNames: Set<String> = []
    @Published var providers: [ConcordProviderInfo] = []
    @Published var outboundIpProbe: ConcordOutboundIpResult?

    @Published var runtimeSnapshot: TunnelIPC.RuntimeSnapshot?
    @Published var downRateHistory: [Int64] = Array(repeating: 0, count: 36)
    @Published var upRateHistory: [Int64] = Array(repeating: 0, count: 36)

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
        case .invalid: return "未初始化"
        case .disconnected: return "已停止"
        case .connecting: return "启动中…"
        case .connected: return "运行中"
        case .reasserting: return "重连中…"
        case .disconnecting: return "停止中…"
        @unknown default: return "未知"
        }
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
            mcpSettings: mcpSettings
        )
        if let data = try? JSONEncoder().encode(bundle) {
            try? data.write(to: stateFileURL, options: .atomic)
        }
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
                    showBanner("已生成新的 MITM CA 根证书，请重新安装并信任描述文件")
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
            errorMessage = "当前尚无可用的 MITM CA 根证书"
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
            let launchConfig = makeLaunchConfiguration()
            let encodedPayload = try TunnelIPC.encodeLaunchConfig(launchConfig)

            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            let manager = managers.first { mgr in
                (mgr.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.tunnelBundleIdentifier
            } ?? NETunnelProviderManager()

            let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
            proto.providerBundleIdentifier = Self.tunnelBundleIdentifier
            proto.serverAddress = "Concord (\(launchConfig.profileName))"
            proto.providerConfiguration = [
                TunnelIPC.providerConfigPayloadKey: encodedPayload
            ]

            manager.protocolConfiguration = proto
            manager.localizedDescription = "Concord"
            manager.isEnabled = true

            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            tunnelManager = manager
            handleVPNStatusChange(manager.connection.status)

            try manager.connection.startVPNTunnel(options: [
                TunnelIPC.providerConfigPayloadKey: encodedPayload as NSData
            ])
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

        if let manager = tunnelManager,
           let proto = manager.protocolConfiguration as? NETunnelProviderProtocol,
           let encoded = try? TunnelIPC.encodeLaunchConfig(launchConfig) {
            proto.serverAddress = "Concord (\(launchConfig.profileName))"
            proto.providerConfiguration = [TunnelIPC.providerConfigPayloadKey: encoded]
            manager.protocolConfiguration = proto
            try? await manager.saveToPreferences()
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
        return TunnelIPC.LaunchConfiguration(
            profileName: activeProfile.name,
            composedYAML: composed,
            selections: proxySelections,
            networkOptions: networkOptions,
            mitmCapture: mitmSettings.enableCapture,
            caFingerprint: mitmSettings.caFingerprint.isEmpty ? nil : mitmSettings.caFingerprint,
            tailscaleEnabled: tailscaleSettings.overrideProfileMesh && tailscaleSettings.enabled,
            tailscaleInboundTCPPorts: inboundPorts,
            mcpSettings: mcpSettings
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
            downRateHistory = Array(repeating: 0, count: 36)
            upRateHistory = Array(repeating: 0, count: 36)
        }
    }

    private func startPollingLoop() {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.isConnected {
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

    func startTailscaleInteractiveLogin() async {
        guard isConnected else {
            errorMessage = "请先启动 Concord 隧道后再执行 Tailscale 交互式登录"
            return
        }
        do {
            _ = try await callTunnelRPC(method: "mesh.login", params: ["network": "tailscale"])
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 600_000_000)
                await refreshTailscaleStatus()
                if let urlStr = tailscaleStatus?.login.url,
                   !urlStr.isEmpty,
                   let url = URL(string: urlStr) {
                    await UIApplication.shared.open(url)
                    return
                }
                if tailscaleStatus?.state == "running" {
                    showBanner("Tailscale 已登录并在线")
                    return
                }
            }
            if let err = tailscaleStatus?.login.error, !err.isEmpty {
                errorMessage = "获取登录链接失败：\(err)"
            } else {
                showBanner("正在向控制服务器申请登录链接，请稍后点刷新打开")
            }
        } catch {
            errorMessage = "请求 Tailscale 登录失败：\(error.localizedDescription)"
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

    // MARK: - MCP Configuration Helpers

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

    func buildMcpClientConfigJSON() -> String {
        let url = "http://\(preferredMcpReachableHost):\(mcpSettings.port)/v1/mcp"
        var serverEntry: [String: Any] = [
            "type": "http",
            "url": url
        ]
        let trimmedKey = mcpSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            serverEntry["headers"] = [
                "Authorization": "Bearer \(trimmedKey)"
            ]
        }
        let root: [String: Any] = [
            "mcpServers": [
                "concord-ios": serverEntry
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

    // MARK: - Network Diagnostics Utilities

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

    func releaseEngineMemory() async {
        guard isConnected else { return }
        _ = try? await callTunnelRPC(method: "core.releaseMemory")
        await pollRuntimeSnapshot()
        showBanner("已执行无损内存页回收")
    }

    func probeOutboundIP() async {
        guard isConnected else { return }
        do {
            let res: ConcordOutboundIpResult = try await callTunnelDecoded(method: "probe.outboundIp")
            outboundIpProbe = res
        } catch {
            errorMessage = "探测出口 IP 失败：\(error.localizedDescription)"
        }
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
            if let convertedRaw = try? await ConcordCoreSession.shared.callRaw(
                method: "convert.subscription",
                paramsObject: ["content": text]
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

    // MARK: - Surge / Loon / QX / Stash Modules & MITM

    func inspectModuleText(_ rawText: String, arguments: [String: String] = [:]) async throws -> ConcordMitmModuleView {
        try await ConcordCoreSession.shared.ensureInitialized(homeURL: localCoreHomeURL, workerThreads: 1)
        let params: [String: Any] = [
            "text": rawText,
            "arguments": arguments,
            "language": "zh-Hans",
            "systemVersion": ProcessInfo.processInfo.operatingSystemVersionString
        ]
        return try await ConcordCoreSession.shared.call(method: "mitm.readModule", paramsObject: params)
    }

    func importModuleFromURL(_ urlString: String) async throws {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw URLError(.badURL)
        }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        req.setValue("Surge iOS/3370 Concord/0.1.1", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(
                domain: "ConcordModule",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "下载模块失败 (HTTP \(http.statusCode))"]
            )
        }
        guard let text = String(data: data, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(
                domain: "ConcordModule",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "模块内容为空"]
            )
        }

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
                updatedAt: Date()
            )
            modules.append(item)
        }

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
                  let urlStr = mod.sourceURL,
                  let url = URL(string: urlStr) else { continue }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            req.setValue("Surge iOS/3370 Concord/0.1.1", forHTTPHeaderField: "User-Agent")
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
               let text = String(data: data, encoding: .utf8),
               !text.isEmpty {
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
        showBanner("已更新 \(updatedCount) 个远程模块")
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
        guard isConnected else { return }
        var params: [String: Any] = [:]
        if let engineKey {
            params["name"] = engineKey
        }
        do {
            _ = try await callTunnelRPC(method: "mitm.fetchModule", params: params)
            await refreshModuleStatuses()
            showBanner("远程脚本资源已同步")
        } catch {
            errorMessage = "拉取模块脚本失败：\(error.localizedDescription)"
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
            params: ["filter": filter, "limit": 50]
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
        proxySelections[group] = proxy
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
            showBanner("已更新节点集「\(name)」")
        } catch {
            errorMessage = "更新节点集失败：\(error.localizedDescription)"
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
    }

    func clearTunnelLogs() async {
        guard isConnected else { return }
        _ = try? await sendExtensionRequest(.clearLogs)
        await pollRuntimeSnapshot()
    }

    // MARK: - Extension IPC Transport

    private func pollRuntimeSnapshot() async {
        guard let resp = try? await sendExtensionRequest(.snapshot),
              resp.ok,
              let data = resp.payload,
              let snap = try? JSONDecoder().decode(TunnelIPC.RuntimeSnapshot.self, from: data) else {
            return
        }
        runtimeSnapshot = snap

        var nextDown = downRateHistory
        nextDown.append(snap.traffic.down)
        if nextDown.count > 36 { nextDown.removeFirst(nextDown.count - 36) }
        downRateHistory = nextDown

        var nextUp = upRateHistory
        nextUp.append(snap.traffic.up)
        if nextUp.count > 36 { nextUp.removeFirst(nextUp.count - 36) }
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
