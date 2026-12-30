import ConcordCore
import Darwin
import Foundation
import Network
import NetworkExtension

private actor TunnelLifecycleGate {
    func run<T>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        try await operation()
    }
}

final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    /// Lightweight in-memory metadata (~1 KB) replacing multi-MB `composedYAML` + `attachedScripts`
    /// in permanent Swift heap to stay well below iOS's 50 MB PacketTunnel Jetsam limit.
    private struct ActiveConfigMeta {
        var profileName: String
        var selections: [String: String]
        var networkOptions: TunnelNetworkOptions
        var appliedMTU: Int
        var appliedCongestionController: String
        var appliedEnableIPv6: Bool
        var mitmCapture: Bool
        var caFingerprint: String?
        var tailscaleEnabled: Bool
        var tailscaleInboundTCPPorts: [Int]
        var mcpSettings: ManagedMcpSettings
        var nonJSScriptNames: Set<String>
        var hasAttachedScripts: Bool
    }

    private let lifecycleGate = TunnelLifecycleGate()
    private let stateLock = NSLock()

    private var sessionGeneration: UInt64 = 0
    private var isStopping = false
    private var bootTask: Task<Void, Never>?
    private var debouncedPathTask: Task<Void, Never>?

    private var startedAt = Date()
    private var latestTraffic = ConcordTrafficSample()
    private var openConnections: [UInt64: ConcordConnectionItem] = [:]
    private var recentLogs: [ConcordLogEntry] = []
    private var latestWarnings: [ConcordWarning] = []
    private var latestTailscaleBrief: TailscaleRuntimeBrief?
    private var isTailscaleConfigured = false
    private var lastRuntimeError: String?
    private var activeMeta: ActiveConfigMeta?
    private var lastPhysicalSnapshot: PhysicalNetworkSnapshot?

    private var trafficSub: ConcordCoreSession.StreamSubscription?
    private var connectionSub: ConcordCoreSession.StreamSubscription?
    private var logSub: ConcordCoreSession.StreamSubscription?
    private var meshSub: ConcordCoreSession.StreamSubscription?

    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var pathMonitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "app.concord.ios.tunnel.monitor")

    private let maxBufferedLogs = 250
    private let maxTrackedConnections = 512

    private lazy var mcpServer: TunnelMcpServer = {
        TunnelMcpServer(
            hostContext: .init(
                snapshotProvider: { [weak self] in
                    self?.buildRuntimeSnapshot() ?? TunnelIPC.RuntimeSnapshot(
                        pid: 0,
                        uptimeSeconds: 0,
                        memoryFootprintMB: 0,
                        memoryLimitMB: 50,
                        traffic: ConcordTrafficSample(),
                        openConnectionCount: 0,
                        activeConnections: [],
                        recentLogs: [],
                        warnings: [],
                        tailscaleBrief: nil,
                        mcpListeningEndpoint: nil,
                        mcpCallCount: 0,
                        lastError: nil
                    )
                },
                allConnectionsProvider: { [weak self] in
                    guard let self else { return [] }
                    let values = self.stateLock.withLock { Array(self.openConnections.values) }
                    return values.sorted { $0.id > $1.id }
                },
                activeRoutingModeProvider: { [weak self] in
                    self?.stateLock.withLock { self?.activeMeta?.networkOptions.routingMode ?? "rule" } ?? "rule"
                },
                didChangeRoutingMode: { [weak self] newMode in
                    self?.stateLock.withLock {
                        self?.activeMeta?.networkOptions.routingMode = newMode
                    }
                },
                didSelectProxy: { [weak self] group, proxy in
                    self?.stateLock.withLock {
                        if proxy.isEmpty {
                            self?.activeMeta?.selections.removeValue(forKey: group)
                        } else {
                            self?.activeMeta?.selections[group] = proxy
                        }
                    }
                },
                clearLogs: { [weak self] in
                    self?.stateLock.withLock {
                        self?.recentLogs.removeAll(keepingCapacity: false)
                    }
                }
            )
        )
    }()

    private var homeDirectoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("concord-tunnel", isDirectory: true)
    }

    private var baseComposedYAMLFileURL: URL {
        homeDirectoryURL.appendingPathComponent("base-composed.yaml")
    }

    private var rawScriptsDirURL: URL {
        homeDirectoryURL
            .appendingPathComponent("mitm", isDirectory: true)
            .appendingPathComponent("resources-raw", isDirectory: true)
    }

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let gen: UInt64 = stateLock.withLock {
            sessionGeneration &+= 1
            isStopping = false
            bootTask?.cancel()
            bootTask = nil
            debouncedPathTask?.cancel()
            debouncedPathTask = nil
            startedAt = Date()
            latestTraffic = ConcordTrafficSample()
            openConnections.removeAll(keepingCapacity: false)
            recentLogs.removeAll(keepingCapacity: false)
            latestWarnings.removeAll(keepingCapacity: false)
            latestTailscaleBrief = nil
            isTailscaleConfigured = false
            lastRuntimeError = nil
            activeMeta = nil
            lastPhysicalSnapshot = nil
            return sessionGeneration
        }

        let physicalResolvers = Self.readSystemDNSResolvers()

        guard let launchConfig = loadLaunchConfiguration(options: options) else {
            let msg = "未找到有效的 Concord 隧道配置，请先在主应用中启用配置"
            _ = SharedKeychain.saveLastTunnelError("[阶段: 读取启动配置] \(msg)")
            let err = NSError(
                domain: "app.concord.ios.tunnel",
                code: 1001,
                userInfo: [NSLocalizedDescriptionKey: msg]
            )
            completionHandler(err)
            return
        }

        let netSettings = buildTunnelNetworkSettings(from: launchConfig.networkOptions)
        setTunnelNetworkSettings(netSettings) { [weak self] setError in
            guard let self else { return }
            if let setError {
                _ = SharedKeychain.saveLastTunnelError("[阶段: 配置虚拟网卡路由] \(setError.localizedDescription)")
                completionHandler(setError)
                return
            }

            let task = Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.lifecycleGate.run {
                        try Task.checkCancellation()
                        let aborted = self.stateLock.withLock {
                            self.isStopping || self.sessionGeneration != gen
                        }
                        if aborted {
                            throw CancellationError()
                        }
                        try await self.bootConcordEngine(
                            launchConfig: launchConfig,
                            physicalResolvers: physicalResolvers,
                            generation: gen
                        )
                        self.mcpServer.apply(settings: launchConfig.mcpSettings)
                        self.installMemoryPressureObserver()
                        self.installNetworkPathObserver(generation: gen)
                    }
                    SharedKeychain.clearLastTunnelError()
                    completionHandler(nil)
                } catch {
                    self.recordError(error.localizedDescription)
                    _ = SharedKeychain.saveLastTunnelError(error.localizedDescription)
                    completionHandler(error)
                }
            }
            self.stateLock.withLock {
                self.bootTask = task
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        let inFlightBoot: Task<Void, Never>? = stateLock.withLock {
            isStopping = true
            sessionGeneration &+= 1
            debouncedPathTask?.cancel()
            debouncedPathTask = nil
            let bt = bootTask
            bootTask = nil
            return bt
        }
        inFlightBoot?.cancel()
        teardownObserversAndStreams()

        Task {
            await mcpServer.stopAndWait()
            await lifecycleGate.run {
                try? await ConcordCoreSession.shared.callVoid(method: "tun.stop", timeoutSeconds: 2)
                try? await ConcordCoreSession.shared.callVoid(method: "engine.stop", timeoutSeconds: 2)
            }
            self.stateLock.withLock {
                self.openConnections.removeAll(keepingCapacity: false)
                self.recentLogs.removeAll(keepingCapacity: false)
                self.latestWarnings.removeAll(keepingCapacity: false)
                self.activeMeta = nil
                self.latestTailscaleBrief = nil
                self.lastPhysicalSnapshot = nil
            }
            completionHandler()
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard let completionHandler else { return }
        guard let request = try? JSONDecoder().decode(TunnelIPC.AppRequest.self, from: messageData) else {
            let resp = try? JSONEncoder().encode(TunnelIPC.AppResponse.failure("无法解析 IPC 请求"))
            completionHandler(resp)
            return
        }

        Task {
            let response = await self.dispatchAppRequest(request)
            let encoded = try? JSONEncoder().encode(response)
            completionHandler(encoded)
        }
    }

    // MARK: - Boot & Serialized Hot-Reload

    private func bootConcordEngine(
        launchConfig: TunnelIPC.LaunchConfiguration,
        physicalResolvers: [String],
        generation: UInt64
    ) async throws {
        var stage = "初始化运行目录"
        var startedCoreServices = false
        do {
            let homeURL = homeDirectoryURL
            try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
            _ = SharedKeychain.restoreMitmCAFromKeychain(toHome: homeURL)

            stage = "启动 Concord 内核"
            try await ConcordCoreSession.shared.ensureInitialized(
                homeURL: homeURL,
                workerThreads: 2,
                memoryLimitBytes: 44 * 1024 * 1024,
                memorySafetyMarginBytes: 8 * 1024 * 1024
            )
            try checkGenerationActive(generation)

            if let certResp: ConcordMitmCertificateResponse = try? await ConcordCoreSession.shared.call(method: "mitm.certificate") {
                if certResp.certificate == nil {
                    let _: ConcordMitmCertificateResponse? = try? await ConcordCoreSession.shared.call(method: "mitm.generateCertificate")
                }
                _ = SharedKeychain.exportMitmCAToKeychain(fromHome: homeURL)
            }

            if !physicalResolvers.isEmpty {
                try? await ConcordCoreSession.shared.callVoid(
                    method: "network.update",
                    paramsObject: [
                        "dnsServers": physicalResolvers,
                        "interfaceChanged": false
                    ]
                )
            }

            stage = "应用分流配置"
            let nonJSSet = Set(launchConfig.nonJSScriptNames ?? [])
            persistRawConfigArtifactsToDisk(launchConfig: launchConfig)
            let physSnap = ModuleResourceSupport.writeTunnelAttachedScripts(
                launchConfig.attachedScripts ?? [:],
                nonJSScriptNames: nonJSSet,
                toHome: homeURL,
                path: nil,
                dnsServers: physicalResolvers
            )

            let clampedMTU = max(1280, min(9000, launchConfig.networkOptions.mtu))
            let yamlWithEnv = launchConfig.composedYAML + "\n\(physSnap.digestComment)\n"
            startedCoreServices = true

            let applyResult = try await ConcordCoreSession.shared.applyWholeProfile(
                homeURL: homeURL,
                yamlText: yamlWithEnv,
                selections: launchConfig.selections,
                mitmCapture: launchConfig.mitmCapture,
                mitmTrustedCaFingerprint: launchConfig.caFingerprint,
                testURL: launchConfig.networkOptions.delayTestURL,
                delayTestTimeoutMs: launchConfig.networkOptions.delayTestTimeoutMs,
                tailscaleInboundTCPPorts: launchConfig.tailscaleInboundTCPPorts
            )
            try checkGenerationActive(generation)

            stateLock.withLock {
                activeMeta = ActiveConfigMeta(
                    profileName: launchConfig.profileName,
                    selections: launchConfig.selections,
                    networkOptions: launchConfig.networkOptions,
                    appliedMTU: clampedMTU,
                    appliedCongestionController: launchConfig.networkOptions.congestionController,
                    appliedEnableIPv6: launchConfig.networkOptions.enableIPv6,
                    mitmCapture: launchConfig.mitmCapture,
                    caFingerprint: launchConfig.caFingerprint,
                    tailscaleEnabled: launchConfig.tailscaleEnabled,
                    tailscaleInboundTCPPorts: launchConfig.tailscaleInboundTCPPorts,
                    mcpSettings: launchConfig.mcpSettings,
                    nonJSScriptNames: nonJSSet,
                    hasAttachedScripts: !(launchConfig.attachedScripts?.isEmpty ?? true)
                )
                lastPhysicalSnapshot = physSnap
                latestWarnings = applyResult.warnings
                isTailscaleConfigured = launchConfig.tailscaleEnabled
            }

            stage = "启动监听服务"
            try await ConcordCoreSession.shared.callVoid(method: "engine.start", paramsObject: [:])
            try checkGenerationActive(generation)

            stage = "定位系统 utun 描述符"
            guard let utunFd = await locateUtunFileDescriptor() else {
                throw NSError(
                    domain: "app.concord.ios.tunnel",
                    code: 1002,
                    userInfo: [NSLocalizedDescriptionKey: "无法定位系统分配的 utun 文件描述符"]
                )
            }

            stage = "接管 utun 描述符"
            let handle = try ConcordCoreSession.shared.adoptDuplicatedTunDescriptor(utunFd)
            var addresses = ["198.18.0.1/30"]
            var dnsHijackServers = ["198.18.0.2"]
            if launchConfig.networkOptions.enableIPv6 {
                addresses.append("fdfe:dcba:9876::1/126")
                dnsHijackServers.append("fdfe:dcba:9876::2")
            }

            stage = "启动协议栈 (tun.start)"
            let tunStartParams: [String: Any] = [
                "source": [
                    "kind": "inherited",
                    "handle": handle
                ],
                "mtu": clampedMTU,
                "address": addresses,
                "dns": dnsHijackServers,
                "congestionController": launchConfig.networkOptions.congestionController
            ]
            try await ConcordCoreSession.shared.callVoid(
                method: "tun.start",
                paramsObject: tunStartParams,
                timeoutSeconds: 15
            )
            try checkGenerationActive(generation)

            await startTelemetryStreams(watchTailscale: launchConfig.tailscaleEnabled, generation: generation)

            // Fire initial `network-changed` event once MITM task runner & utun are both live
            // (triggers network-aware event scripts on connect).
            try? await ConcordCoreSession.shared.callVoid(
                method: "network.update",
                paramsObject: ["interfaceChanged": false],
                timeoutSeconds: 8
            )
        } catch {
            if startedCoreServices {
                try? await ConcordCoreSession.shared.callVoid(method: "tun.stop", timeoutSeconds: 2)
                try? await ConcordCoreSession.shared.callVoid(method: "engine.stop", timeoutSeconds: 2)
            }
            throw NSError(
                domain: "app.concord.ios.tunnel",
                code: 1099,
                userInfo: [NSLocalizedDescriptionKey: "[阶段: \(stage)] \(error.localizedDescription)"]
            )
        }
    }

    private func checkGenerationActive(_ generation: UInt64) throws {
        try Task.checkCancellation()
        let invalid = stateLock.withLock {
            isStopping || sessionGeneration != generation
        }
        if invalid {
            throw CancellationError()
        }
    }

    private func persistRawConfigArtifactsToDisk(launchConfig: TunnelIPC.LaunchConfiguration) {
        let fm = FileManager.default
        try? Data(launchConfig.composedYAML.utf8).write(to: baseComposedYAMLFileURL, options: .atomic)
        try? fm.removeItem(at: rawScriptsDirURL)
        if let attached = launchConfig.attachedScripts, !attached.isEmpty {
            try? fm.createDirectory(at: rawScriptsDirURL, withIntermediateDirectories: true)
            for (name, body) in attached where !name.contains("/") && !name.contains("..") {
                try? Data(body.utf8).write(to: rawScriptsDirURL.appendingPathComponent(name), options: .atomic)
            }
        }
    }

    private func loadRawAttachedScriptsFromDisk() -> [String: String] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: rawScriptsDirURL, includingPropertiesForKeys: nil) else {
            return [:]
        }
        var dict: [String: String] = [:]
        for u in urls {
            if let text = try? String(contentsOf: u, encoding: .utf8) {
                dict[u.lastPathComponent] = text
            }
        }
        return dict
    }

    private func dispatchAppRequest(_ request: TunnelIPC.AppRequest) async -> TunnelIPC.AppResponse {
        switch request {
        case .snapshot:
            if let warnList: [String: [ConcordWarning]] = try? await ConcordCoreSession.shared.call(method: "core.lastWarnings"),
               let warns = warnList["warnings"] {
                stateLock.withLock {
                    latestWarnings = warns
                }
            }
            let tsActive = stateLock.withLock { isTailscaleConfigured }
            if tsActive {
                await refreshTailscaleBriefOnce()
            }
            let snap = buildRuntimeSnapshot()
            guard let data = try? JSONEncoder().encode(snap) else {
                return .failure("编码运行快照失败")
            }
            return .success(data)

        case .reloadConfigFromKeychain:
            guard let rawData = SharedKeychain.loadLaunchConfigData(),
                  let config = try? TunnelIPC.decodeLaunchConfig(from: rawData) else {
                return .failure("无法从共享钥匙串读取热重载配置")
            }
            return await performSerializedHotReload(config)

        case .reloadConfig(let config):
            return await performSerializedHotReload(config)

        case .rpc(let method, let paramsJSON):
            do {
                let paramsObj = (try? JSONSerialization.jsonObject(with: paramsJSON)) ?? [String: Any]()
                let raw = try await ConcordCoreSession.shared.callRaw(
                    method: method,
                    paramsObject: paramsObj,
                    timeoutSeconds: 25
                )
                if method == "mitm.generateCertificate" {
                    _ = SharedKeychain.exportMitmCAToKeychain(fromHome: homeDirectoryURL)
                } else if method == "config.patch",
                          let dict = paramsObj as? [String: Any],
                          let newMode = dict["mode"] as? String {
                    stateLock.withLock {
                        activeMeta?.networkOptions.routingMode = newMode
                    }
                } else if method == "proxy.select",
                          let dict = paramsObj as? [String: Any],
                          let g = dict["group"] as? String,
                          let p = dict["proxy"] as? String {
                    stateLock.withLock {
                        if p.isEmpty {
                            activeMeta?.selections.removeValue(forKey: g)
                        } else {
                            activeMeta?.selections[g] = p
                        }
                    }
                }
                return .success(raw)
            } catch {
                return .failure(error.localizedDescription)
            }

        case .reloadMitmCA:
            let homeURL = homeDirectoryURL
            _ = SharedKeychain.restoreMitmCAFromKeychain(toHome: homeURL)
            do {
                let raw = try await ConcordCoreSession.shared.callRaw(method: "mitm.certificate", paramsObject: [:])
                return .success(raw)
            } catch {
                return .failure(error.localizedDescription)
            }

        case .clearLogs:
            stateLock.withLock {
                recentLogs.removeAll(keepingCapacity: false)
            }
            return .success()
        }
    }

    private func performSerializedHotReload(_ config: TunnelIPC.LaunchConfiguration) async -> TunnelIPC.AppResponse {
        await lifecycleGate.run {
            let (stopping, gen, oldMeta, curPath): (Bool, UInt64, ActiveConfigMeta?, Network.NWPath?) = stateLock.withLock {
                (isStopping, sessionGeneration, activeMeta, pathMonitor?.currentPath)
            }
            guard !stopping else {
                return .failure("隧道正在停止中")
            }

            do {
                let homeURL = homeDirectoryURL
                _ = SharedKeychain.restoreMitmCAFromKeychain(toHome: homeURL)
                let nonJSSet = Set(config.nonJSScriptNames ?? [])
                persistRawConfigArtifactsToDisk(launchConfig: config)
                let resolvers = Self.readSystemDNSResolvers()
                let physSnap = ModuleResourceSupport.writeTunnelAttachedScripts(
                    config.attachedScripts ?? [:],
                    nonJSScriptNames: nonJSSet,
                    toHome: homeURL,
                    path: curPath,
                    dnsServers: resolvers
                )
                mcpServer.apply(settings: config.mcpSettings)

                let yamlWithEnv = config.composedYAML + "\n\(physSnap.digestComment)\n"
                let res = try await ConcordCoreSession.shared.applyWholeProfile(
                    homeURL: homeURL,
                    yamlText: yamlWithEnv,
                    selections: config.selections,
                    mitmCapture: config.mitmCapture,
                    mitmTrustedCaFingerprint: config.caFingerprint,
                    testURL: config.networkOptions.delayTestURL,
                    delayTestTimeoutMs: config.networkOptions.delayTestTimeoutMs,
                    tailscaleInboundTCPPorts: config.tailscaleInboundTCPPorts
                )

                // If TUN stack options (IPv6 / MTU / Congestion Controller) changed, dynamically rebuild the TUN stack!
                let newClampedMTU = max(1280, min(9000, config.networkOptions.mtu))
                var appliedMTU = oldMeta?.appliedMTU ?? newClampedMTU
                var appliedCC = oldMeta?.appliedCongestionController ?? config.networkOptions.congestionController
                var appliedIPv6 = oldMeta?.appliedEnableIPv6 ?? config.networkOptions.enableIPv6

                let needsTunRebuild = (oldMeta != nil) && (
                    oldMeta!.appliedEnableIPv6 != config.networkOptions.enableIPv6
                    || oldMeta!.appliedMTU != newClampedMTU
                    || oldMeta!.appliedCongestionController != config.networkOptions.congestionController
                )

                if needsTunRebuild {
                    try? await ConcordCoreSession.shared.callVoid(method: "tun.stop", timeoutSeconds: 4)
                    let updatedSettings = buildTunnelNetworkSettings(from: config.networkOptions)
                    try await applyNetworkSettingsAsync(updatedSettings)
                    if let utunFd = await locateUtunFileDescriptor() {
                        let handle = try ConcordCoreSession.shared.adoptDuplicatedTunDescriptor(utunFd)
                        var addresses = ["198.18.0.1/30"]
                        var dnsHijackServers = ["198.18.0.2"]
                        if config.networkOptions.enableIPv6 {
                            addresses.append("fdfe:dcba:9876::1/126")
                            dnsHijackServers.append("fdfe:dcba:9876::2")
                        }
                        try await ConcordCoreSession.shared.callVoid(
                            method: "tun.start",
                            paramsObject: [
                                "source": ["kind": "inherited", "handle": handle],
                                "mtu": newClampedMTU,
                                "address": addresses,
                                "dns": dnsHijackServers,
                                "congestionController": config.networkOptions.congestionController
                            ],
                            timeoutSeconds: 12
                        )
                        appliedMTU = newClampedMTU
                        appliedCC = config.networkOptions.congestionController
                        appliedIPv6 = config.networkOptions.enableIPv6
                    }
                }

                stateLock.withLock {
                    activeMeta = ActiveConfigMeta(
                        profileName: config.profileName,
                        selections: config.selections,
                        networkOptions: config.networkOptions,
                        appliedMTU: appliedMTU,
                        appliedCongestionController: appliedCC,
                        appliedEnableIPv6: appliedIPv6,
                        mitmCapture: config.mitmCapture,
                        caFingerprint: config.caFingerprint,
                        tailscaleEnabled: config.tailscaleEnabled,
                        tailscaleInboundTCPPorts: config.tailscaleInboundTCPPorts,
                        mcpSettings: config.mcpSettings,
                        nonJSScriptNames: nonJSSet,
                        hasAttachedScripts: !(config.attachedScripts?.isEmpty ?? true)
                    )
                    lastPhysicalSnapshot = physSnap
                    latestWarnings = res.warnings
                    isTailscaleConfigured = config.tailscaleEnabled
                    if !config.tailscaleEnabled {
                        latestTailscaleBrief = nil
                    }
                    lastRuntimeError = nil
                }

                if config.tailscaleEnabled {
                    await ensureTailscaleWatchActive(generation: gen)
                    await refreshTailscaleBriefOnce()
                } else {
                    let oldMeshSub = stateLock.withLock { () -> ConcordCoreSession.StreamSubscription? in
                        let sub = meshSub
                        meshSub = nil
                        return sub
                    }
                    if let oldMeshSub {
                        ConcordCoreSession.shared.unsubscribeStream(oldMeshSub)
                    }
                }

                // Trigger `network-changed` event scripts whenever module arguments or profile settings hot-reload.
                try? await ConcordCoreSession.shared.callVoid(
                    method: "network.update",
                    paramsObject: ["interfaceChanged": false],
                    timeoutSeconds: 8
                )

                let encoded = try? JSONEncoder().encode(res)
                return .success(encoded)
            } catch {
                recordError(error.localizedDescription)
                return .failure(error.localizedDescription)
            }
        }
    }

    private func applyNetworkSettingsAsync(_ settings: NEPacketTunnelNetworkSettings) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.setTunnelNetworkSettings(settings) { err in
                if let err {
                    continuation.resume(throwing: err)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    // MARK: - Live Telemetry Streams

    private func startTelemetryStreams(watchTailscale: Bool, generation: UInt64) async {
        stopStreamsOnly()
        stateLock.withLock {
            openConnections.removeAll(keepingCapacity: false)
        }

        if let tSub = try? await ConcordCoreSession.shared.subscribeStream(
            method: "traffic.watch",
            paramsObject: ["intervalMs": 1000],
            onSnapshot: { [weak self] snap in
                guard let self,
                      let sample = try? JSONDecoder().decode(ConcordTrafficSample.self, from: snap) else { return }
                self.stateLock.withLock {
                    self.latestTraffic = sample
                }
            },
            onBatch: { [weak self] batch in
                guard let self, let last = batch.last,
                      let sample = try? JSONDecoder().decode(ConcordTrafficSample.self, from: last) else { return }
                self.stateLock.withLock {
                    self.latestTraffic = sample
                }
            }
        ) {
            installSubscriptionSlot(tSub, generation: generation, keyPath: \.trafficSub)
        }

        await subscribeConnectionStream(generation: generation)

        if let lSub = try? await ConcordCoreSession.shared.subscribeStream(
            method: "log.watch",
            paramsObject: ["level": "info", "maxBatchMs": 300],
            onBatch: { [weak self] batch in
                guard let self else { return }
                var parsed: [ConcordLogEntry] = []
                parsed.reserveCapacity(batch.count)
                for data in batch {
                    if let entry = try? JSONDecoder().decode(ConcordLogEntry.self, from: data) {
                        parsed.append(entry)
                    }
                }
                guard !parsed.isEmpty else { return }
                self.stateLock.withLock {
                    self.recentLogs.append(contentsOf: parsed)
                    if self.recentLogs.count > self.maxBufferedLogs {
                        self.recentLogs.removeFirst(self.recentLogs.count - self.maxBufferedLogs)
                    }
                }
            }
        ) {
            installSubscriptionSlot(lSub, generation: generation, keyPath: \.logSub)
        }

        if watchTailscale {
            await ensureTailscaleWatchActive(generation: generation)
        }
    }

    private func subscribeConnectionStream(generation: UInt64) async {
        let oldSub = stateLock.withLock { () -> ConcordCoreSession.StreamSubscription? in
            let sub = connectionSub
            connectionSub = nil
            return sub
        }
        if let oldSub {
            ConcordCoreSession.shared.unsubscribeStream(oldSub)
        }

        if let cSub = try? await ConcordCoreSession.shared.subscribeStream(
            method: "connection.watch",
            paramsObject: ["counters": true, "maxBatchMs": 400],
            onSnapshot: { [weak self] snap in
                guard let self,
                      let initial = try? JSONDecoder().decode(ConcordConnectionSnapshot.self, from: snap) else { return }
                self.replaceConnectionsFromSnapshot(initial.connections)
            },
            onResync: { [weak self] in
                guard let self else { return }
                Task { [weak self] in
                    guard let self else { return }
                    let valid = self.stateLock.withLock {
                        !self.isStopping && self.sessionGeneration == generation
                    }
                    guard valid else { return }
                    await self.subscribeConnectionStream(generation: generation)
                }
            },
            onBatch: { [weak self] batch in
                guard let self else { return }
                for data in batch {
                    if let delta = try? JSONDecoder().decode(ConcordConnectionDelta.self, from: data) {
                        self.applyConnectionDelta(delta)
                    }
                }
            }
        ) {
            installSubscriptionSlot(cSub, generation: generation, keyPath: \.connectionSub)
        }
    }

    private func ensureTailscaleWatchActive(generation: UInt64) async {
        let alreadyActive = stateLock.withLock { meshSub != nil || isStopping || sessionGeneration != generation }
        guard !alreadyActive else { return }

        if let mSub = try? await ConcordCoreSession.shared.subscribeStream(
            method: "mesh.watch",
            paramsObject: ["network": "tailscale", "maxBatchMs": 500],
            onSnapshot: { [weak self] snap in
                guard let self,
                      let st = try? JSONDecoder().decode(ConcordMeshStatus.self, from: snap) else { return }
                self.updateTailscaleBrief(from: st)
            },
            onBatch: { [weak self] batch in
                guard let self, let last = batch.last,
                      let st = try? JSONDecoder().decode(ConcordMeshStatus.self, from: last) else { return }
                self.updateTailscaleBrief(from: st)
            }
        ) {
            installSubscriptionSlot(mSub, generation: generation, keyPath: \.meshSub)
        }
    }

    private func installSubscriptionSlot(
        _ sub: ConcordCoreSession.StreamSubscription,
        generation: UInt64,
        keyPath: ReferenceWritableKeyPath<PacketTunnelProvider, ConcordCoreSession.StreamSubscription?>
    ) {
        let orphaned: ConcordCoreSession.StreamSubscription? = stateLock.withLock {
            if isStopping || sessionGeneration != generation {
                return sub
            }
            if let existing = self[keyPath: keyPath] {
                self[keyPath: keyPath] = sub
                return existing
            }
            self[keyPath: keyPath] = sub
            return nil
        }
        if let orphaned {
            ConcordCoreSession.shared.unsubscribeStream(orphaned)
        }
    }

    private func refreshTailscaleBriefOnce() async {
        if let st: ConcordMeshStatus = try? await ConcordCoreSession.shared.call(
            method: "mesh.status",
            paramsObject: ["network": "tailscale"],
            timeoutSeconds: 8
        ) {
            updateTailscaleBrief(from: st)
        }
    }

    private func updateTailscaleBrief(from status: ConcordMeshStatus) {
        let onlineCount = status.peers.filter(\.online).count
        let brief = TailscaleRuntimeBrief(
            state: status.state,
            tailnetName: status.name,
            ipv4: status.own?.primaryIPv4 ?? status.own?.primaryAddress,
            onlinePeers: onlineCount,
            totalPeers: status.peers.count,
            loginURL: status.login.url,
            error: status.error
        )
        stateLock.withLock {
            latestTailscaleBrief = brief
        }
    }

    private func replaceConnectionsFromSnapshot(_ connections: [ConcordConnectionItem]) {
        stateLock.withLock {
            openConnections.removeAll(keepingCapacity: true)
            let capped = connections.sorted { $0.id > $1.id }.prefix(maxTrackedConnections)
            for item in capped {
                openConnections[item.id] = item
            }
        }
    }

    private func applyConnectionDelta(_ delta: ConcordConnectionDelta) {
        stateLock.withLock {
            if let closed = delta.closed {
                for id in closed {
                    openConnections.removeValue(forKey: id)
                }
            }
            if let opened = delta.opened {
                for item in opened {
                    openConnections[item.id] = item
                }
            }
            if let counters = delta.counters {
                for ctr in counters {
                    if var existing = openConnections[ctr.id] {
                        existing.upload = ctr.upload
                        existing.download = ctr.download
                        openConnections[ctr.id] = existing
                    }
                }
            }
            if openConnections.count > maxTrackedConnections {
                let overflow = openConnections.count - maxTrackedConnections
                let oldestKeys = openConnections.keys.sorted().prefix(overflow)
                for k in oldestKeys {
                    openConnections.removeValue(forKey: k)
                }
            }
        }
    }

    private func buildRuntimeSnapshot() -> TunnelIPC.RuntimeSnapshot {
        let mcpInfo = mcpServer.statusSummary

        let (uptime, traffic, rawConns, logs, warns, tsBrief, err, mode, mtu, cc) = stateLock.withLock {
            (
                max(0, Int(Date().timeIntervalSince(startedAt))),
                latestTraffic,
                Array(openConnections.values),
                recentLogs,
                latestWarnings,
                latestTailscaleBrief,
                lastRuntimeError,
                activeMeta?.networkOptions.routingMode,
                activeMeta?.appliedMTU,
                activeMeta?.appliedCongestionController
            )
        }

        let sortedConns = rawConns.sorted { $0.id > $1.id }
        let cappedConns = Array(sortedConns.prefix(80))

        return TunnelIPC.RuntimeSnapshot(
            pid: ProcessInfo.processInfo.processIdentifier,
            uptimeSeconds: uptime,
            memoryFootprintMB: Self.currentPhysicalFootprintMB(),
            memoryLimitMB: 50.0,
            traffic: traffic,
            openConnectionCount: sortedConns.count,
            activeConnections: cappedConns,
            recentLogs: logs,
            warnings: warns,
            tailscaleBrief: tsBrief,
            mcpListeningEndpoint: mcpInfo.endpoint,
            mcpCallCount: mcpInfo.callCount,
            lastError: err,
            activeRoutingMode: mode,
            activeMTU: mtu,
            activeCongestionController: cc
        )
    }

    // MARK: - Network Settings, utun FD & Observers

    private func buildTunnelNetworkSettings(from opts: TunnelNetworkOptions) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "198.51.100.1")
        let clampedMTU = max(1280, min(9000, opts.mtu))
        settings.mtu = NSNumber(value: clampedMTU)

        // Upstream Concord reserves `198.18.0.0/30` (`.1` link, `.2` DNS hijack) and starts `FakeIpPool` at `network + 4` (`.4`).
        let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.255.252"])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        var excludedV4: [NEIPv4Route] = [
            NEIPv4Route(destinationAddress: "127.0.0.0", subnetMask: "255.0.0.0"),
            NEIPv4Route(destinationAddress: "169.254.0.0", subnetMask: "255.255.0.0"),
            NEIPv4Route(destinationAddress: "224.0.0.0", subnetMask: "240.0.0.0"),
            NEIPv4Route(destinationAddress: "255.255.255.255", subnetMask: "255.255.255.255")
        ]
        // Exclude active Wi-Fi `en0` direct subnet so LAN devices can reach MCP (`allowPeerAccess`) & local services directly
        // without stealing `100.64.0.0/10` (Tailscale) or `198.18.0.0/15` (Fake-IP).
        if let lanRoute = Self.detectDirectWiFiSubnetRoute() {
            excludedV4.append(lanRoute)
        }
        ipv4.excludedRoutes = excludedV4
        settings.ipv4Settings = ipv4

        var dnsServers = ["198.18.0.2"]
        if opts.enableIPv6 {
            let ipv6 = NEIPv6Settings(addresses: ["fdfe:dcba:9876::1"], networkPrefixLengths: [126])
            ipv6.includedRoutes = [NEIPv6Route.default()]
            ipv6.excludedRoutes = [
                NEIPv6Route(destinationAddress: "::1", networkPrefixLength: 128),
                NEIPv6Route(destinationAddress: "fe80::", networkPrefixLength: 10)
            ]
            settings.ipv6Settings = ipv6
            dnsServers.append("fdfe:dcba:9876::2")
        }

        let dns = NEDNSSettings(servers: dnsServers)
        dns.matchDomains = [""]
        settings.dnsSettings = dns

        return settings
    }

    private static func detectDirectWiFiSubnetRoute() -> NEIPv4Route? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let node = cur {
            let ifa = node.pointee
            let flags = Int32(ifa.ifa_flags)
            if (flags & IFF_UP) != 0,
               String(cString: ifa.ifa_name) == "en0",
               let addrPtr = ifa.ifa_addr,
               let maskPtr = ifa.ifa_netmask,
               addrPtr.pointee.sa_family == sa_family_t(AF_INET),
               maskPtr.pointee.sa_family == sa_family_t(AF_INET) {
                let sinAddr = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                let sinMask = maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                let hostOrderAddr = UInt32(bigEndian: sinAddr)
                let hostOrderMask = UInt32(bigEndian: sinMask)
                // Require at least `/16` specificity and never exclude `198.18.0.0/15`, `100.64.0.0/10`, or `169.254.0.0/16`
                if hostOrderMask >= 0xFFFF_0000 && hostOrderMask < 0xFFFF_FFFF {
                    let netHostOrder = hostOrderAddr & hostOrderMask
                    let firstOctet = (netHostOrder >> 24) & 0xFF
                    let secondOctet = (netHostOrder >> 16) & 0xFF
                    let isFakeIpSpace = (firstOctet == 198 && (secondOctet == 18 || secondOctet == 19))
                    let isCgnatTailscale = (firstOctet == 100 && (64...127).contains(secondOctet))
                    let isLinkLocal = (firstOctet == 169 && secondOctet == 254)
                    if !isFakeIpSpace && !isCgnatTailscale && !isLinkLocal {
                        var netIn = in_addr(s_addr: netHostOrder.bigEndian)
                        var maskIn = in_addr(s_addr: sinMask)
                        var netBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        var maskBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        if inet_ntop(AF_INET, &netIn, &netBuf, socklen_t(netBuf.count)) != nil,
                           inet_ntop(AF_INET, &maskIn, &maskBuf, socklen_t(maskBuf.count)) != nil {
                            return NEIPv4Route(
                                destinationAddress: String(cString: netBuf),
                                subnetMask: String(cString: maskBuf)
                            )
                        }
                    }
                }
            }
            cur = ifa.ifa_next
        }
        return nil
    }

    private func loadLaunchConfiguration(options: [String: NSObject]?) -> TunnelIPC.LaunchConfiguration? {
        if let rawData = options?[TunnelIPC.providerConfigPayloadKey] as? Data,
           let decoded = try? TunnelIPC.decodeLaunchConfig(from: rawData) {
            return decoded
        }
        if let keychainData = SharedKeychain.loadLaunchConfigData(),
           let decoded = try? TunnelIPC.decodeLaunchConfig(from: keychainData) {
            return decoded
        }
        if let proto = protocolConfiguration as? NETunnelProviderProtocol,
           let rawData = proto.providerConfiguration?[TunnelIPC.providerConfigPayloadKey] as? Data,
           let decoded = try? TunnelIPC.decodeLaunchConfig(from: rawData) {
            return decoded
        }
        return nil
    }

    /// Locates the active `utun` file descriptor assigned to this tunnel session (`198.18.0.1`),
    /// avoiding picking up stale descriptors if iOS `neagent` reuses the extension process across reconnects.
    private func locateUtunFileDescriptor() async -> Int32? {
        for attempt in 0..<12 {
            if let verified = Self.findActiveSessionUtunFD() {
                return verified
            }
            let fallback = concord_find_utun_fd()
            if fallback >= 0 && attempt >= 3 {
                return fallback
            }
            if attempt < 11 {
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
        }
        let lastTry = concord_find_utun_fd()
        return lastTry >= 0 ? lastTry : nil
    }

    private static func findActiveSessionUtunFD() -> Int32? {
        var activeUtunNames = Set<String>()
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            defer { freeifaddrs(ifaddr) }
            var cur: UnsafeMutablePointer<ifaddrs>? = first
            while let node = cur {
                let ifa = node.pointee
                let flags = Int32(ifa.ifa_flags)
                if (flags & IFF_UP) != 0,
                   let addr = ifa.ifa_addr,
                   addr.pointee.sa_family == sa_family_t(AF_INET) {
                    let name = String(cString: ifa.ifa_name)
                    if name.hasPrefix("utun") {
                        var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                        if getnameinfo(
                            addr,
                            socklen_t(addr.pointee.sa_len),
                            &hostBuf,
                            socklen_t(hostBuf.count),
                            nil,
                            0,
                            NI_NUMERICHOST
                        ) == 0, String(cString: hostBuf) == "198.18.0.1" {
                            activeUtunNames.insert(name)
                        }
                    }
                }
                cur = ifa.ifa_next
            }
        }
        guard !activeUtunNames.isEmpty else { return nil }

        let maxFD = min(max(Int(getdtablesize()), 1024), 4096)
        let afSystem: UInt8 = 32       // AF_SYSTEM
        let sysprotoControl: Int32 = 2 // SYSPROTO_CONTROL
        let utunOptIfname: Int32 = 2   // UTUN_OPT_IFNAME

        for rawFd in 0..<maxFD {
            let fd = Int32(rawFd)
            var ctlAddr = concord_sockaddr_ctl()
            var ctlLen = socklen_t(MemoryLayout<concord_sockaddr_ctl>.size)
            let peerRC = withUnsafeMutablePointer(to: &ctlAddr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    getpeername(fd, saPtr, &ctlLen)
                }
            }
            guard peerRC == 0, ctlAddr.sc_family == afSystem else {
                continue
            }

            var ifnameBuf = [CChar](repeating: 0, count: 32)
            var ifnameLen = socklen_t(ifnameBuf.count)
            if getsockopt(fd, sysprotoControl, utunOptIfname, &ifnameBuf, &ifnameLen) == 0 {
                let ifname = String(cString: ifnameBuf)
                if activeUtunNames.contains(ifname) {
                    return fd
                }
            } else if ctlAddr.sc_unit > 0 {
                let derivedName = "utun\(ctlAddr.sc_unit - 1)"
                if activeUtunNames.contains(derivedName) {
                    return fd
                }
            }
        }
        return nil
    }

    private func installMemoryPressureObserver() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: monitorQueue
        )
        source.setEventHandler { [weak self, weak source] in
            guard let flags = source?.data else { return }
            if flags.contains(.critical) {
                self?.trimSwiftMemoryCaches(aggressive: true)
                ConcordCoreSession.shared.reportMemoryPressure(level: 3)
            } else if flags.contains(.warning) {
                self?.trimSwiftMemoryCaches(aggressive: false)
                ConcordCoreSession.shared.reportMemoryPressure(level: 2)
            } else {
                ConcordCoreSession.shared.reportMemoryPressure(level: 0)
            }
        }
        source.resume()
        let oldSource = stateLock.withLock { () -> DispatchSourceMemoryPressure? in
            let prev = memoryPressureSource
            memoryPressureSource = source
            return prev
        }
        oldSource?.cancel()
    }

    private func trimSwiftMemoryCaches(aggressive: Bool) {
        stateLock.withLock {
            recentLogs.removeAll(keepingCapacity: false)
            if aggressive && openConnections.count > 120 {
                let keepIds = Set(openConnections.keys.sorted().suffix(120))
                openConnections = openConnections.filter { keepIds.contains($0.key) }
            }
        }
    }

    private func installNetworkPathObserver(generation: UInt64) {
        let monitor = NWPathMonitor()
        var isFirstUpdate = true
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, path.status == .satisfied else { return }
            let first = isFirstUpdate
            isFirstUpdate = false
            self.scheduleDebouncedPhysicalPathUpdate(path, isInitialCorrection: first, generation: generation)
        }
        monitor.start(queue: monitorQueue)
        let oldMonitor = stateLock.withLock { () -> NWPathMonitor? in
            let prev = pathMonitor
            pathMonitor = monitor
            return prev
        }
        oldMonitor?.cancel()
    }

    private func scheduleDebouncedPhysicalPathUpdate(
        _ path: Network.NWPath,
        isInitialCorrection: Bool,
        generation: UInt64
    ) {
        let task = Task { [weak self] in
            if !isInitialCorrection {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard let self, !Task.isCancelled else { return }
            await self.handlePhysicalPathChanged(path, isInitialCorrection: isInitialCorrection, generation: generation)
        }
        let previous = stateLock.withLock { () -> Task<Void, Never>? in
            let prev = debouncedPathTask
            debouncedPathTask = task
            return prev
        }
        previous?.cancel()
    }

    private func handlePhysicalPathChanged(
        _ path: Network.NWPath,
        isInitialCorrection: Bool,
        generation: UInt64
    ) async {
        await lifecycleGate.run {
            let (valid, meta, prevSnap) = stateLock.withLock {
                (!isStopping && sessionGeneration == generation, activeMeta, lastPhysicalSnapshot)
            }
            guard valid, let meta else { return }

            let resolvers = Self.readSystemDNSResolvers()
            let homeURL = homeDirectoryURL
            let newSnap = ModuleResourceSupport.detectPhysicalNetworkSnapshot(path: path)

            // On the very first NWPathMonitor callback right after boot, do nothing if our initial `path: nil`
            // snapshot already detected the exact same interface!
            if isInitialCorrection && newSnap == prevSnap {
                return
            }

            if meta.hasAttachedScripts && newSnap != prevSnap {
                let attached = loadRawAttachedScriptsFromDisk()
                if !attached.isEmpty,
                   let baseYAML = try? String(contentsOf: baseComposedYAMLFileURL, encoding: .utf8) {
                    _ = ModuleResourceSupport.writeTunnelAttachedScripts(
                        attached,
                        nonJSScriptNames: meta.nonJSScriptNames,
                        toHome: homeURL,
                        path: path,
                        dnsServers: resolvers
                    )
                    stateLock.withLock {
                        lastPhysicalSnapshot = newSnap
                    }
                    let yamlWithEnv = baseYAML + "\n\(newSnap.digestComment)\n"
                    _ = try? await ConcordCoreSession.shared.applyWholeProfile(
                        homeURL: homeURL,
                        yamlText: yamlWithEnv,
                        selections: meta.selections,
                        mitmCapture: meta.mitmCapture,
                        mitmTrustedCaFingerprint: meta.caFingerprint,
                        testURL: meta.networkOptions.delayTestURL,
                        delayTestTimeoutMs: meta.networkOptions.delayTestTimeoutMs,
                        tailscaleInboundTCPPorts: meta.tailscaleInboundTCPPorts
                    )
                }
            } else {
                stateLock.withLock {
                    lastPhysicalSnapshot = newSnap
                }
            }

            var updateParams: [String: Any] = ["interfaceChanged": !isInitialCorrection]
            if !resolvers.isEmpty {
                updateParams["dnsServers"] = resolvers
            }
            try? await ConcordCoreSession.shared.callVoid(
                method: "network.update",
                paramsObject: updateParams,
                timeoutSeconds: 8
            )
        }
    }

    private func stopStreamsOnly() {
        let (t, c, l, m) = stateLock.withLock { () -> (
            ConcordCoreSession.StreamSubscription?,
            ConcordCoreSession.StreamSubscription?,
            ConcordCoreSession.StreamSubscription?,
            ConcordCoreSession.StreamSubscription?
        ) in
            let subs = (trafficSub, connectionSub, logSub, meshSub)
            trafficSub = nil
            connectionSub = nil
            logSub = nil
            meshSub = nil
            return subs
        }
        if let t { ConcordCoreSession.shared.unsubscribeStream(t) }
        if let c { ConcordCoreSession.shared.unsubscribeStream(c) }
        if let l { ConcordCoreSession.shared.unsubscribeStream(l) }
        if let m { ConcordCoreSession.shared.unsubscribeStream(m) }
    }

    private func teardownObserversAndStreams() {
        stopStreamsOnly()
        let (memSource, netMonitor) = stateLock.withLock { () -> (DispatchSourceMemoryPressure?, NWPathMonitor?) in
            let pair = (memoryPressureSource, pathMonitor)
            memoryPressureSource = nil
            pathMonitor = nil
            return pair
        }
        memSource?.cancel()
        netMonitor?.cancel()
    }

    private func recordError(_ message: String) {
        stateLock.withLock {
            lastRuntimeError = message
        }
    }

    private static func currentPhysicalFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0.0 }
        return (Double(info.phys_footprint) / (1024.0 * 1024.0) * 100.0).rounded() / 100.0
    }

    private static func readSystemDNSResolvers() -> [String] {
        var servers: [String] = []
        if let content = try? String(contentsOfFile: "/etc/resolv.conf", encoding: .utf8) {
            for rawLine in content.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard line.lowercased().hasPrefix("nameserver ") else { continue }
                let ip = line.dropFirst("nameserver ".count).trimmingCharacters(in: .whitespaces)
                guard !ip.isEmpty,
                      ip != "198.18.0.2",
                      ip.lowercased() != "fdfe:dcba:9876::2",
                      !ip.hasPrefix("127."),
                      ip != "::1" else { continue }
                let formatted = ip.contains(":") ? "[\(ip)]:53" : "\(ip):53"
                if !servers.contains(formatted) {
                    servers.append(formatted)
                }
            }
        }
        if servers.isEmpty {
            return ["223.5.5.5:53", "119.29.29.29:53", "1.1.1.1:53"]
        }
        return servers
    }
}
