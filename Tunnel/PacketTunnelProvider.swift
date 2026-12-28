import ConcordCore
import Darwin
import Foundation
import Network
import NetworkExtension

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let stateLock = NSLock()
    private var startedAt = Date()
    private var latestTraffic = ConcordTrafficSample()
    private var openConnections: [UInt64: ConcordConnectionItem] = [:]
    private var recentLogs: [ConcordLogEntry] = []
    private var latestWarnings: [ConcordWarning] = []
    private var latestTailscaleBrief: TailscaleRuntimeBrief?
    private var isTailscaleConfigured = false
    private var lastRuntimeError: String?
    private var activeLaunchConfig: TunnelIPC.LaunchConfiguration?
    private var lastPhysicalSnapshot: PhysicalNetworkSnapshot?

    private var trafficSub: ConcordCoreSession.StreamSubscription?
    private var connectionSub: ConcordCoreSession.StreamSubscription?
    private var logSub: ConcordCoreSession.StreamSubscription?
    private var meshSub: ConcordCoreSession.StreamSubscription?

    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var pathMonitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "app.concord.ios.tunnel.monitor")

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
                clearLogs: { [weak self] in
                    guard let self else { return }
                    self.stateLock.lock()
                    self.recentLogs.removeAll()
                    self.stateLock.unlock()
                }
            )
        )
    }()

    private let maxBufferedLogs = 300

    private var homeDirectoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("concord-tunnel", isDirectory: true)
    }

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        stateLock.lock()
        startedAt = Date()
        latestTraffic = ConcordTrafficSample()
        openConnections.removeAll()
        recentLogs.removeAll()
        latestWarnings.removeAll()
        latestTailscaleBrief = nil
        isTailscaleConfigured = false
        lastRuntimeError = nil
        activeLaunchConfig = nil
        lastPhysicalSnapshot = nil
        stateLock.unlock()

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

            Task {
                do {
                    try await self.bootConcordEngine(
                        launchConfig: launchConfig,
                        physicalResolvers: physicalResolvers
                    )
                    self.mcpServer.apply(settings: launchConfig.mcpSettings)
                    self.installMemoryPressureObserver()
                    self.installNetworkPathObserver()
                    SharedKeychain.clearLastTunnelError()
                    completionHandler(nil)
                } catch {
                    self.recordError(error.localizedDescription)
                    _ = SharedKeychain.saveLastTunnelError(error.localizedDescription)
                    completionHandler(error)
                }
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        mcpServer.stop()
        teardownObserversAndStreams()
        Task {
            try? await ConcordCoreSession.shared.callVoid(method: "tun.stop", timeoutSeconds: 5)
            try? await ConcordCoreSession.shared.callVoid(method: "engine.stop", timeoutSeconds: 5)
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

    // MARK: - Boot & Hot-Reload

    private func bootConcordEngine(
        launchConfig: TunnelIPC.LaunchConfiguration,
        physicalResolvers: [String]
    ) async throws {
        var stage = "初始化运行目录"
        do {
            let homeURL = homeDirectoryURL
            try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
            _ = SharedKeychain.restoreMitmCAFromKeychain(toHome: homeURL)

            stage = "启动 Concord 内核"
            try await ConcordCoreSession.shared.ensureInitialized(homeURL: homeURL)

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
            let physSnap = ModuleResourceSupport.writeTunnelAttachedScripts(
                launchConfig.attachedScripts ?? [:],
                toHome: homeURL,
                path: nil
            )
            stateLock.lock()
            activeLaunchConfig = launchConfig
            lastPhysicalSnapshot = physSnap
            stateLock.unlock()

            let applyResult = try await ConcordCoreSession.shared.applyWholeProfile(
                homeURL: homeURL,
                yamlText: launchConfig.composedYAML,
                selections: launchConfig.selections,
                mitmCapture: launchConfig.mitmCapture,
                mitmTrustedCaFingerprint: launchConfig.caFingerprint,
                testURL: launchConfig.networkOptions.delayTestURL,
                delayTestTimeoutMs: launchConfig.networkOptions.delayTestTimeoutMs,
                tailscaleInboundTCPPorts: launchConfig.tailscaleInboundTCPPorts
            )

            stateLock.lock()
            latestWarnings = applyResult.warnings
            isTailscaleConfigured = launchConfig.tailscaleEnabled
            stateLock.unlock()

            stage = "启动监听服务"
            try await ConcordCoreSession.shared.callVoid(method: "engine.start", paramsObject: [:])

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
                "mtu": launchConfig.networkOptions.mtu,
                "address": addresses,
                "dns": dnsHijackServers,
                "congestionController": launchConfig.networkOptions.congestionController
            ]
            try await ConcordCoreSession.shared.callVoid(
                method: "tun.start",
                paramsObject: tunStartParams,
                timeoutSeconds: 15
            )

            await startTelemetryStreams(watchTailscale: launchConfig.tailscaleEnabled)

            // Fire initial `network-changed` event once MITM task runner & utun are both live
            // (triggers event scripts such as `po0w.sgmodule` firewall whitelist sync on connect).
            try? await ConcordCoreSession.shared.callVoid(
                method: "network.update",
                paramsObject: ["interfaceChanged": false],
                timeoutSeconds: 8
            )
        } catch {
            throw NSError(
                domain: "app.concord.ios.tunnel",
                code: 1099,
                userInfo: [NSLocalizedDescriptionKey: "[阶段: \(stage)] \(error.localizedDescription)"]
            )
        }
    }

    private func dispatchAppRequest(_ request: TunnelIPC.AppRequest) async -> TunnelIPC.AppResponse {
        switch request {
        case .snapshot:
            if let warnList: [String: [ConcordWarning]] = try? await ConcordCoreSession.shared.call(method: "core.lastWarnings"),
               let warns = warnList["warnings"] {
                stateLock.lock()
                latestWarnings = warns
                stateLock.unlock()
            }
            stateLock.lock()
            let tsActive = isTailscaleConfigured
            stateLock.unlock()
            if tsActive {
                await refreshTailscaleBriefOnce()
            }
            let snap = buildRuntimeSnapshot()
            guard let data = try? JSONEncoder().encode(snap) else {
                return .failure("编码运行快照失败")
            }
            return .success(data)

        case .reloadConfig(let config):
            do {
                let homeURL = homeDirectoryURL
                _ = SharedKeychain.restoreMitmCAFromKeychain(toHome: homeURL)
                let physSnap = ModuleResourceSupport.writeTunnelAttachedScripts(
                    config.attachedScripts ?? [:],
                    toHome: homeURL,
                    path: pathMonitor?.currentPath
                )
                mcpServer.apply(settings: config.mcpSettings)

                let res = try await ConcordCoreSession.shared.applyWholeProfile(
                    homeURL: homeURL,
                    yamlText: config.composedYAML,
                    selections: config.selections,
                    mitmCapture: config.mitmCapture,
                    mitmTrustedCaFingerprint: config.caFingerprint,
                    testURL: config.networkOptions.delayTestURL,
                    delayTestTimeoutMs: config.networkOptions.delayTestTimeoutMs,
                    tailscaleInboundTCPPorts: config.tailscaleInboundTCPPorts
                )
                stateLock.lock()
                activeLaunchConfig = config
                lastPhysicalSnapshot = physSnap
                latestWarnings = res.warnings
                isTailscaleConfigured = config.tailscaleEnabled
                if !config.tailscaleEnabled {
                    latestTailscaleBrief = nil
                }
                lastRuntimeError = nil
                stateLock.unlock()

                if config.tailscaleEnabled {
                    await ensureTailscaleWatchActive()
                    await refreshTailscaleBriefOnce()
                } else if let mSub = meshSub {
                    ConcordCoreSession.shared.unsubscribeStream(mSub)
                    meshSub = nil
                }

                // Trigger `network-changed` event scripts (such as `po0w.sgmodule`) whenever
                // module arguments or profile settings are hot-reloaded while connected.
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
            stateLock.lock()
            recentLogs.removeAll()
            stateLock.unlock()
            return .success()
        }
    }

    // MARK: - Live Telemetry Streams

    private func startTelemetryStreams(watchTailscale: Bool) async {
        stopStreamsOnly()

        if let tSub = try? await ConcordCoreSession.shared.subscribeStream(
            method: "traffic.watch",
            paramsObject: ["intervalMs": 1000]
        , onBatch: { [weak self] batch in
            guard let self, let last = batch.last,
                  let sample = try? JSONDecoder().decode(ConcordTrafficSample.self, from: last) else { return }
            self.stateLock.lock()
            self.latestTraffic = sample
            self.stateLock.unlock()
        }) {
            if let snap = tSub.snapshotData,
               let sample = try? JSONDecoder().decode(ConcordTrafficSample.self, from: snap) {
                stateLock.lock()
                latestTraffic = sample
                stateLock.unlock()
            }
            trafficSub = tSub
        }

        if let cSub = try? await ConcordCoreSession.shared.subscribeStream(
            method: "connection.watch",
            paramsObject: ["counters": true, "maxBatchMs": 400]
        , onBatch: { [weak self] batch in
            guard let self else { return }
            for data in batch {
                if let delta = try? JSONDecoder().decode(ConcordConnectionDelta.self, from: data) {
                    self.applyConnectionDelta(delta)
                }
            }
        }) {
            if let snap = cSub.snapshotData,
               let delta = try? JSONDecoder().decode(ConcordConnectionDelta.self, from: snap) {
                applyConnectionDelta(delta)
            }
            connectionSub = cSub
        }

        if let lSub = try? await ConcordCoreSession.shared.subscribeStream(
            method: "log.watch",
            paramsObject: ["level": "info", "ignoreLogLevel": true, "maxBatchMs": 300]
        , onBatch: { [weak self] batch in
            guard let self else { return }
            var parsed: [ConcordLogEntry] = []
            for data in batch {
                if let entry = try? JSONDecoder().decode(ConcordLogEntry.self, from: data) {
                    parsed.append(entry)
                }
            }
            guard !parsed.isEmpty else { return }
            self.stateLock.lock()
            self.recentLogs.append(contentsOf: parsed)
            if self.recentLogs.count > self.maxBufferedLogs {
                self.recentLogs.removeFirst(self.recentLogs.count - self.maxBufferedLogs)
            }
            self.stateLock.unlock()
        }) {
            logSub = lSub
        }

        if watchTailscale {
            await ensureTailscaleWatchActive()
        }
    }

    private func ensureTailscaleWatchActive() async {
        guard meshSub == nil else { return }
        if let mSub = try? await ConcordCoreSession.shared.subscribeStream(
            method: "mesh.watch",
            paramsObject: ["network": "tailscale", "maxBatchMs": 500]
        , onBatch: { [weak self] batch in
            guard let self, let last = batch.last,
                  let st = try? JSONDecoder().decode(ConcordMeshStatus.self, from: last) else { return }
            self.updateTailscaleBrief(from: st)
        }) {
            if let snap = mSub.snapshotData,
               let st = try? JSONDecoder().decode(ConcordMeshStatus.self, from: snap) {
                updateTailscaleBrief(from: st)
            }
            meshSub = mSub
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
            ipv4: status.own?.primaryIPv4,
            onlinePeers: onlineCount,
            totalPeers: status.peers.count,
            loginURL: status.login.url,
            error: status.error
        )
        stateLock.lock()
        latestTailscaleBrief = brief
        stateLock.unlock()
    }

    private func applyConnectionDelta(_ delta: ConcordConnectionDelta) {
        stateLock.lock()
        defer { stateLock.unlock() }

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
        if let closed = delta.closed {
            for id in closed {
                openConnections.removeValue(forKey: id)
            }
        }
    }

    private func buildRuntimeSnapshot() -> TunnelIPC.RuntimeSnapshot {
        let mcpInfo = mcpServer.statusSummary

        stateLock.lock()
        let uptime = max(0, Int(Date().timeIntervalSince(startedAt)))
        let traffic = latestTraffic
        let conns = openConnections.values.sorted { $0.id > $1.id }
        let totalOpen = conns.count
        let cappedConns = Array(conns.prefix(80))
        let logs = recentLogs
        let warns = latestWarnings
        let tsBrief = latestTailscaleBrief
        let err = lastRuntimeError
        stateLock.unlock()

        return TunnelIPC.RuntimeSnapshot(
            pid: ProcessInfo.processInfo.processIdentifier,
            uptimeSeconds: uptime,
            memoryFootprintMB: Self.currentPhysicalFootprintMB(),
            memoryLimitMB: 50.0,
            traffic: traffic,
            openConnectionCount: totalOpen,
            activeConnections: cappedConns,
            recentLogs: logs,
            warnings: warns,
            tailscaleBrief: tsBrief,
            mcpListeningEndpoint: mcpInfo.endpoint,
            mcpCallCount: mcpInfo.callCount,
            lastError: err
        )
    }

    // MARK: - Network Settings, utun FD & Observers

    private func buildTunnelNetworkSettings(from opts: TunnelNetworkOptions) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "198.51.100.1")
        settings.mtu = NSNumber(value: max(1280, min(9000, opts.mtu)))

        let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.255.252"])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        ipv4.excludedRoutes = [
            NEIPv4Route(destinationAddress: "127.0.0.0", subnetMask: "255.0.0.0")
        ]
        settings.ipv4Settings = ipv4

        var dnsServers = ["198.18.0.2"]
        if opts.enableIPv6 {
            let ipv6 = NEIPv6Settings(addresses: ["fdfe:dcba:9876::1"], networkPrefixLengths: [126])
            ipv6.includedRoutes = [NEIPv6Route.default()]
            settings.ipv6Settings = ipv6
            dnsServers.append("fdfe:dcba:9876::2")
        }

        let dns = NEDNSSettings(servers: dnsServers)
        dns.matchDomains = [""]
        settings.dnsSettings = dns

        return settings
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

    /// Scans open `AF_SYSTEM` kernel control sockets for `com.apple.net.utun_control` via C `ioctl(CTLIOCGINFO)`.
    /// Never uses KVC on `packetFlow` (`socket.fileDescriptor`), which throws an uncaught Objective-C
    /// `NSUnknownKeyException` (`SIGABRT`) on modern iOS releases.
    private func locateUtunFileDescriptor() async -> Int32? {
        for attempt in 0..<10 {
            let found = concord_find_utun_fd()
            if found >= 0 {
                return found
            }
            if attempt < 9 {
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
        }
        return nil
    }

    private func installMemoryPressureObserver() {
        memoryPressureSource?.cancel()
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: monitorQueue
        )
        source.setEventHandler { [weak source] in
            guard let flags = source?.data else { return }
            if flags.contains(.critical) {
                ConcordCoreSession.shared.reportMemoryPressure(level: 3)
            } else if flags.contains(.warning) {
                ConcordCoreSession.shared.reportMemoryPressure(level: 2)
            } else {
                ConcordCoreSession.shared.reportMemoryPressure(level: 0)
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    private func installNetworkPathObserver() {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        var isFirstUpdate = true
        monitor.pathUpdateHandler = { [weak self] path in
            if isFirstUpdate {
                isFirstUpdate = false
                return
            }
            guard let self, path.status == .satisfied else { return }
            Task {
                await self.handlePhysicalPathChanged(path)
            }
        }
        monitor.start(queue: monitorQueue)
        pathMonitor = monitor
    }

    private func handlePhysicalPathChanged(_ path: Network.NWPath) async {
        stateLock.lock()
        let cfg = activeLaunchConfig
        let prevSnap = lastPhysicalSnapshot
        stateLock.unlock()

        if let cfg, let attached = cfg.attachedScripts, !attached.isEmpty {
            let homeURL = homeDirectoryURL
            let newSnap = ModuleResourceSupport.writeTunnelAttachedScripts(attached, toHome: homeURL, path: path)
            if newSnap != prevSnap {
                stateLock.lock()
                lastPhysicalSnapshot = newSnap
                stateLock.unlock()
                _ = try? await ConcordCoreSession.shared.applyWholeProfile(
                    homeURL: homeURL,
                    yamlText: cfg.composedYAML,
                    selections: cfg.selections,
                    mitmCapture: cfg.mitmCapture,
                    mitmTrustedCaFingerprint: cfg.caFingerprint,
                    testURL: cfg.networkOptions.delayTestURL,
                    delayTestTimeoutMs: cfg.networkOptions.delayTestTimeoutMs,
                    tailscaleInboundTCPPorts: cfg.tailscaleInboundTCPPorts
                )
            }
        }

        try? await ConcordCoreSession.shared.callVoid(
            method: "network.update",
            paramsObject: ["interfaceChanged": true]
        )
    }

    private func stopStreamsOnly() {
        if let t = trafficSub {
            ConcordCoreSession.shared.unsubscribeStream(t)
            trafficSub = nil
        }
        if let c = connectionSub {
            ConcordCoreSession.shared.unsubscribeStream(c)
            connectionSub = nil
        }
        if let l = logSub {
            ConcordCoreSession.shared.unsubscribeStream(l)
            logSub = nil
        }
        if let m = meshSub {
            ConcordCoreSession.shared.unsubscribeStream(m)
            meshSub = nil
        }
    }

    private func teardownObserversAndStreams() {
        stopStreamsOnly()
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func recordError(_ message: String) {
        stateLock.lock()
        lastRuntimeError = message
        stateLock.unlock()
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
        return ["223.5.5.5:53", "119.29.29.29:53", "1.1.1.1:53"]
    }
}
