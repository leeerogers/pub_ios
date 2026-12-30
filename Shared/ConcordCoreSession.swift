import ConcordCore
import CryptoKit
import Darwin
import Foundation

enum ConcordCoreError: LocalizedError {
    case startFailed
    case sessionOpenFailed
    case sendFailed(method: String)
    case adoptFdFailed
    case rpcError(code: Int, message: String)
    case invalidResponse(method: String)
    case timeout(method: String)

    var errorDescription: String? {
        switch self {
        case .startFailed:
            return "Concord 内核启动失败"
        case .sessionOpenFailed:
            return "打开 Concord JSON-RPC 会话失败"
        case .sendFailed(let method):
            return "发送 RPC 请求失败 (\(method))"
        case .adoptFdFailed:
            return "接管虚拟网卡 utun 描述符失败"
        case .rpcError(let code, let message):
            return "内核错误 (\(code)): \(message)"
        case .invalidResponse(let method):
            return "无效的内核响应 (\(method))"
        case .timeout(let method):
            return "内核请求超时 (\(method))"
        }
    }
}

private final class CallbackBox {
    weak var owner: ConcordCoreSession?
    init(owner: ConcordCoreSession) {
        self.owner = owner
    }
}

private func concordDeliverTrampoline(
    context: UnsafeMutableRawPointer?,
    data: UnsafePointer<UInt8>?,
    len: Int
) -> Bool {
    autoreleasepool {
        guard let context else { return false }
        let box = Unmanaged<CallbackBox>.fromOpaque(context).takeUnretainedValue()
        guard let owner = box.owner else { return false }
        if let data, len > 0 {
            let payload = Data(bytes: data, count: len)
            owner.enqueueIncomingMessage(payload)
        }
        return true
    }
}

private func concordReleaseTrampoline(context: UnsafeMutableRawPointer?) {
    autoreleasepool {
        guard let context else { return }
        Unmanaged<CallbackBox>.fromOpaque(context).release()
    }
}

private actor CoreInitializationGate {
    func run<T>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await operation()
    }
}

final class ConcordCoreSession: @unchecked Sendable {
    static let shared = ConcordCoreSession()

    struct StreamSubscription {
        let requestId: Int64
        let subId: UInt64
        let snapshotData: Data?
    }

    private struct PendingWaiter {
        let complete: (Result<Data, Error>) -> Void
        let timeoutWorkItem: DispatchWorkItem
    }

    private let lock = NSLock()
    private let initGate = CoreInitializationGate()
    /// Dedicated serial dispatch queue so Rust's 2 Tokio worker threads never block on Foundation
    /// `JSONSerialization`, never leak ObjC TLS autorelease pools on persistent pthreads, and never
    /// re-entrantly invoke `concord_send` inside `deliver`.
    private let receiveQueue = DispatchQueue(label: "app.concord.ios.core.receive", qos: .utility)

    private var sessionId: UInt64 = 0
    private var initializedHome: String?
    private var nextRequestId: Int64 = 1
    private var pendingWaiters: [Int64: PendingWaiter] = [:]
    private var streamHandlers: [UInt64: ([Data]) -> Void] = [:]
    private var streamResyncHandlers: [UInt64: () -> Void] = [:]
    private var earlyEventBuffer: [UInt64: (timestamp: Date, batches: [[Data]], resynced: Bool)] = [:]

    private init() {}

    /// Configures on-demand loading for the signed `ConcordTsnet.framework` embedded inside the main app bundle,
    /// along with strict Go runtime memory caps (`GOGC=25`, `GOMEMLIMIT=14MiB`) for iOS's 50 MB PacketTunnel ceiling.
    private static func configureTailscaleEnvironmentOnce() {
        struct Holder {
            static let configured: Bool = {
                setenv("GOGC", "25", 1)
                setenv("GOMEMLIMIT", "14MiB", 1)

                let bundleURL = Bundle.main.bundleURL
                let candidates: [URL] = [
                    // From PacketTunnel.appex (`Concord.app/PlugIns/PacketTunnel.appex` -> `Concord.app/Frameworks/...`)
                    bundleURL
                        .deletingLastPathComponent()
                        .deletingLastPathComponent()
                        .appendingPathComponent("Frameworks/ConcordTsnet.framework/ConcordTsnet"),
                    // From main app (`Concord.app/Frameworks/...`)
                    bundleURL
                        .appendingPathComponent("Frameworks/ConcordTsnet.framework/ConcordTsnet")
                ]
                for url in candidates where FileManager.default.fileExists(atPath: url.path) {
                    setenv("CONCORD_TSNET_LIB", url.path, 1)
                    break
                }
                return true
            }()
        }
        _ = Holder.configured
    }

    func ensureInitialized(
        homeURL: URL,
        workerThreads: UInt32 = 2,
        memoryLimitBytes: UInt64 = 0,
        memorySafetyMarginBytes: UInt64 = 0
    ) async throws {
        try await initGate.run {
            try await self.performEnsureInitialized(
                homeURL: homeURL,
                workerThreads: workerThreads,
                memoryLimitBytes: memoryLimitBytes,
                memorySafetyMarginBytes: memorySafetyMarginBytes
            )
        }
    }

    private func performEnsureInitialized(
        homeURL: URL,
        workerThreads: UInt32,
        memoryLimitBytes: UInt64,
        memorySafetyMarginBytes: UInt64
    ) async throws {
        Self.configureTailscaleEnvironmentOnce()
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
        Self.cleanupStaleStagingFiles(inHome: homeURL)
        Self.seedBundledGeoDatabaseIfNeeded(toHome: homeURL)

        var options = ConcordIosOptions(
            worker_threads: workerThreads,
            memory_limit: memoryLimitBytes,
            memory_safety_margin: memorySafetyMarginBytes
        )
        let rc = withUnsafePointer(to: &options) { ptr in
            concord_start(ptr)
        }
        guard rc == 0 else {
            throw ConcordCoreError.startFailed
        }

        let targetHome = homeURL.path
        let (openedFreshSid, needsHello, needsInit): (UInt64?, Bool, Bool) = try lock.withLock {
            var freshSid: UInt64?
            var doHello = false
            if sessionId == 0 {
                let box = CallbackBox(owner: self)
                let opaque = Unmanaged.passRetained(box).toOpaque()
                // Note: per upstream `crates/ffi/src/abi.rs`, if `concord_open_callback` returns 0,
                // `Callback::drop` has ALREADY called `concordReleaseTrampoline(opaque)`.
                let sid = concord_open_callback(concordDeliverTrampoline, opaque, concordReleaseTrampoline)
                if sid == 0 {
                    throw ConcordCoreError.sessionOpenFailed
                }
                sessionId = sid
                freshSid = sid
                doHello = true
            }
            let doInit = (initializedHome != targetHome) || doHello
            return (freshSid, doHello, doInit)
        }

        do {
            if needsHello {
                let helloParams: [String: Any] = [
                    "protocol": ["min": 1, "max": 1],
                    "client": ["name": "Concord-iOS", "version": ConcordAppInfo.version]
                ]
                _ = try await callRaw(method: "core.hello", paramsObject: helloParams, timeoutSeconds: 10)
            }

            if needsInit {
                let initParams: [String: Any] = [
                    "home": targetHome
                ]
                _ = try await callRaw(method: "core.init", paramsObject: initParams, timeoutSeconds: 15)
                lock.withLock {
                    initializedHome = targetHome
                }
            }
        } catch {
            if let freshSid = openedFreshSid {
                concord_close(freshSid)
                lock.withLock {
                    if sessionId == freshSid {
                        sessionId = 0
                        initializedHome = nil
                    }
                }
            }
            throw error
        }
    }

    private static func cleanupStaleStagingFiles(inHome homeURL: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: homeURL, includingPropertiesForKeys: nil) else { return }
        for item in items {
            let name = item.lastPathComponent
            if name.hasPrefix("validate-staging-") || name.hasPrefix("convert-staging-") {
                try? fm.removeItem(at: item)
            }
        }
    }

    /// Copies the bundled compact `geoip.metadb` (~409 KB, `Meta-geoip0`) into `homeURL` on first boot
    /// when no MMDB file exists yet, so `GEOIP` rules compile offline in <1 ms without hitting blocked
    /// remote URLs or inflating the 50 MB PacketTunnel memory ceiling with a multi-megabyte download.
    static func seedBundledGeoDatabaseIfNeeded(toHome homeURL: URL) {
        let fm = FileManager.default
        let recognizedNames = ["Country.mmdb", "country.mmdb", "geoip.db", "geoip.metadb", "GEOIP.metadb"]
        for name in recognizedNames {
            let candidate = homeURL.appendingPathComponent(name)
            if let attrs = try? fm.attributesOfItem(atPath: candidate.path),
               let size = attrs[.size] as? NSNumber,
               size.int64Value > 1024 {
                return
            }
        }

        let bundleURL = Bundle.main.bundleURL
        let bundledCandidates: [URL] = [
            // From PacketTunnel.appex (`Concord.app/PlugIns/PacketTunnel.appex` -> `Concord.app/geoip.metadb`)
            bundleURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("geoip.metadb"),
            // From main app (`Concord.app/geoip.metadb`)
            bundleURL
                .appendingPathComponent("geoip.metadb")
        ]

        for sourceURL in bundledCandidates where fm.fileExists(atPath: sourceURL.path) {
            let destURL = homeURL.appendingPathComponent("geoip.metadb")
            try? fm.removeItem(at: destURL)
            if (try? fm.copyItem(at: sourceURL, to: destURL)) != nil {
                break
            }
        }
    }

    func reportMemoryPressure(level: Int32) {
        concord_memory_pressure(level)
    }

    func adoptDuplicatedTunDescriptor(_ utunFd: Int32) throws -> UInt64 {
        let duplicated = Darwin.dup(utunFd)
        guard duplicated >= 0 else {
            throw ConcordCoreError.adoptFdFailed
        }
        // Per upstream `crates/ffi/src/abi.rs`, `concord_adopt_fd` wraps `duplicated` in `OwnedFd`
        // and closes it even when returning 0; do NOT call `Darwin.close(duplicated)` here.
        let handle = concord_adopt_fd(duplicated)
        guard handle > 0 else {
            throw ConcordCoreError.adoptFdFailed
        }
        return handle
    }

    // MARK: - Typed RPC Helpers

    func call<ResultType: Decodable>(
        method: String,
        paramsObject: [String: Any] = [:],
        timeoutSeconds: TimeInterval = 20
    ) async throws -> ResultType {
        let resultData = try await callRaw(
            method: method,
            paramsObject: paramsObject,
            timeoutSeconds: timeoutSeconds
        )
        do {
            return try JSONDecoder().decode(ResultType.self, from: resultData)
        } catch {
            throw ConcordCoreError.invalidResponse(method: "\(method): \(error.localizedDescription)")
        }
    }

    func callVoid(
        method: String,
        paramsObject: [String: Any] = [:],
        timeoutSeconds: TimeInterval = 20
    ) async throws {
        _ = try await callRaw(method: method, paramsObject: paramsObject, timeoutSeconds: timeoutSeconds)
    }

    func callRaw(
        method: String,
        paramsObject: Any = [String: Any](),
        timeoutSeconds: TimeInterval = 20
    ) async throws -> Data {
        try Task.checkCancellation()
        let (sid, reqId) = try allocateRequest()
        let envelope: [String: Any] = [
            "jsonrpc": "2.0",
            "id": reqId,
            "method": method,
            "params": paramsObject
        ]
        let payload = try JSONSerialization.data(withJSONObject: envelope)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    let timedOut = self.lock.withLock {
                        self.pendingWaiters.removeValue(forKey: reqId)
                    }
                    if let timedOut {
                        self.sendNotification(method: "$/cancel", params: ["id": reqId])
                        timedOut.complete(.failure(ConcordCoreError.timeout(method: method)))
                    }
                }

                self.lock.withLock {
                    self.pendingWaiters[reqId] = PendingWaiter(
                        complete: { result in
                            continuation.resume(with: result)
                        },
                        timeoutWorkItem: workItem
                    )
                }

                let sent = payload.withUnsafeBytes { rawBuf -> Int32 in
                    let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress
                    return concord_send(sid, ptr, payload.count)
                }

                if sent == 0 {
                    let failed = self.lock.withLock {
                        self.pendingWaiters.removeValue(forKey: reqId)
                    }
                    failed?.timeoutWorkItem.cancel()
                    failed?.complete(.failure(ConcordCoreError.sendFailed(method: method)))
                    return
                }

                if Task.isCancelled {
                    let cancelled = self.lock.withLock {
                        self.pendingWaiters.removeValue(forKey: reqId)
                    }
                    if let cancelled {
                        cancelled.timeoutWorkItem.cancel()
                        self.sendNotification(method: "$/cancel", params: ["id": reqId])
                        cancelled.complete(.failure(CancellationError()))
                        return
                    }
                }

                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + max(0.5, timeoutSeconds),
                    execute: workItem
                )
            }
        } onCancel: { [weak self] in
            guard let self else { return }
            let cancelled = self.lock.withLock {
                self.pendingWaiters.removeValue(forKey: reqId)
            }
            if let cancelled {
                cancelled.timeoutWorkItem.cancel()
                self.sendNotification(method: "$/cancel", params: ["id": reqId])
                cancelled.complete(.failure(CancellationError()))
            }
        }
    }

    // MARK: - Stream Subscriptions (`*.watch`)

    func subscribeStream(
        method: String,
        paramsObject: [String: Any] = [:],
        timeoutSeconds: TimeInterval = 12,
        onSnapshot: ((Data) -> Void)? = nil,
        onResync: (() -> Void)? = nil,
        onBatch: @escaping ([Data]) -> Void
    ) async throws -> StreamSubscription {
        var mergedParams = paramsObject
        if mergedParams["credit"] == nil {
            mergedParams["credit"] = 8
        }
        if mergedParams["maxBatchMs"] == nil {
            mergedParams["maxBatchMs"] = 250
        }

        let (sid, reqId) = try allocateRequest()
        let envelope: [String: Any] = [
            "jsonrpc": "2.0",
            "id": reqId,
            "method": method,
            "params": mergedParams
        ]
        let payload = try JSONSerialization.data(withJSONObject: envelope)

        let rawReply: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    let timedOut = self.lock.withLock {
                        self.pendingWaiters.removeValue(forKey: reqId)
                    }
                    if let timedOut {
                        self.sendNotification(method: "$/cancel", params: ["id": reqId])
                        timedOut.complete(.failure(ConcordCoreError.timeout(method: method)))
                    }
                }

                self.lock.withLock {
                    self.pendingWaiters[reqId] = PendingWaiter(
                        complete: { continuation.resume(with: $0) },
                        timeoutWorkItem: workItem
                    )
                }

                let sent = payload.withUnsafeBytes { rawBuf -> Int32 in
                    let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress
                    return concord_send(sid, ptr, payload.count)
                }
                if sent == 0 {
                    let failed = self.lock.withLock {
                        self.pendingWaiters.removeValue(forKey: reqId)
                    }
                    failed?.timeoutWorkItem.cancel()
                    failed?.complete(.failure(ConcordCoreError.sendFailed(method: method)))
                    return
                }

                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + max(1.0, timeoutSeconds),
                    execute: workItem
                )
            }
        } onCancel: { [weak self] in
            guard let self else { return }
            let cancelled = self.lock.withLock {
                self.pendingWaiters.removeValue(forKey: reqId)
            }
            if let cancelled {
                cancelled.timeoutWorkItem.cancel()
                self.sendNotification(method: "$/cancel", params: ["id": reqId])
                cancelled.complete(.failure(CancellationError()))
            }
        }

        guard let obj = try? JSONSerialization.jsonObject(with: rawReply) as? [String: Any],
              let subNumber = obj["sub"] as? NSNumber else {
            throw ConcordCoreError.invalidResponse(method: method)
        }
        let subId = subNumber.uint64Value
        var snapshotData: Data?
        if let snapObj = obj["snapshot"], !(snapObj is NSNull) {
            snapshotData = try? JSONSerialization.data(withJSONObject: snapObj)
        }

        // Apply initial snapshot BEFORE replaying any early deltas or activating live batches!
        if let snapshotData {
            onSnapshot?(snapshotData)
        }

        let drainedEarly: (batches: [[Data]], resynced: Bool)? = lock.withLock {
            let early = earlyEventBuffer.removeValue(forKey: subId)
            if early?.resynced != true {
                streamHandlers[subId] = onBatch
                if let onResync {
                    streamResyncHandlers[subId] = onResync
                }
            }
            return early.map { ($0.batches, $0.resynced) }
        }

        if let drainedEarly {
            for batch in drainedEarly.batches {
                if !batch.isEmpty {
                    onBatch(batch)
                }
                if !drainedEarly.resynced {
                    sendNotification(method: "$/credit", params: ["sub": subId, "n": 1])
                }
            }
            if drainedEarly.resynced {
                onResync?()
            }
        }

        return StreamSubscription(requestId: reqId, subId: subId, snapshotData: snapshotData)
    }

    func unsubscribeStream(_ sub: StreamSubscription) {
        lock.withLock {
            _ = streamHandlers.removeValue(forKey: sub.subId)
            _ = streamResyncHandlers.removeValue(forKey: sub.subId)
            _ = earlyEventBuffer.removeValue(forKey: sub.subId)
        }
        sendNotification(method: "$/cancel", params: ["id": sub.requestId])
    }

    // MARK: - High-Level Profile & MITM Helpers

    func applyWholeProfile(
        homeURL: URL,
        yamlText: String,
        selections: [String: String],
        mitmCapture: Bool,
        mitmTrustedCaFingerprint: String?,
        testURL: String,
        delayTestTimeoutMs: Int,
        tailscaleInboundTCPPorts: [Int] = []
    ) async throws -> ConcordConfigApplyResult {
        let fileURL = homeURL.appendingPathComponent("active-profile.yaml")
        let utf8 = Data(yamlText.utf8)
        try utf8.write(to: fileURL, options: .atomic)
        let digest = SHA256.hash(data: utf8).map { String(format: "%02x", $0) }.joined()

        var options: [String: Any] = [
            "testUrl": testURL,
            "skipCertVerify": false,
            "delayTestTimeout": delayTestTimeoutMs,
            "mitmCapture": mitmCapture
        ]
        if let fp = mitmTrustedCaFingerprint, !fp.isEmpty {
            options["mitmTrustedCa"] = fp
        }

        var whole: [String: Any] = [
            "path": fileURL.path,
            "sha256": digest,
            "selection": selections,
            "options": options
        ]
        if !tailscaleInboundTCPPorts.isEmpty {
            whole["tailscaleInbound"] = [
                "tcp": tailscaleInboundTCPPorts,
                "udp": [Int]()
            ]
        }

        let params: [String: Any] = [
            "source": [
                "whole": whole
            ]
        ]
        return try await call(method: "config.apply", paramsObject: params, timeoutSeconds: 45)
    }

    func validateProfileText(homeURL: URL, yamlText: String) async throws -> [ConcordValidateIssue] {
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
        let tempURL = homeURL.appendingPathComponent("validate-staging-\(UUID().uuidString).yaml")
        try Data(yamlText.utf8).write(to: tempURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let res: ConcordConfigValidateResult = try await call(
            method: "config.validate",
            paramsObject: ["profile": ["path": tempURL.path]]
        )
        return res.issues
    }

    func convertSubscriptionText(homeURL: URL, rawText: String) async throws -> Data {
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
        let tempURL = homeURL.appendingPathComponent("convert-staging-\(UUID().uuidString).txt")
        try Data(rawText.utf8).write(to: tempURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        return try await callRaw(
            method: "convert.subscription",
            paramsObject: ["profile": ["path": tempURL.path]]
        )
    }

    // MARK: - Incoming Dispatch (on Dedicated Serial `receiveQueue` with `autoreleasepool`)

    fileprivate func enqueueIncomingMessage(_ data: Data) {
        receiveQueue.async { [weak self] in
            autoreleasepool {
                self?.handleIncomingMessage(data)
            }
        }
    }

    private func handleIncomingMessage(_ data: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        if let method = root["method"] as? String, method == "$/event",
           let params = root["params"] as? [String: Any],
           let subNum = params["sub"] as? NSNumber {
            let subId = subNum.uint64Value
            let isResync = (params["resync"] as? Bool) == true

            var encodedEvents: [Data] = []
            if let eventsArray = params["data"] as? [Any] {
                encodedEvents.reserveCapacity(eventsArray.count)
                for item in eventsArray {
                    if let itemData = try? JSONSerialization.data(withJSONObject: item) {
                        encodedEvents.append(itemData)
                    }
                }
            }

            let (handler, resyncHandler): (([Data]) -> Void, (() -> Void)?)? = lock.withLock {
                if isResync {
                    let h = streamHandlers.removeValue(forKey: subId)
                    let rh = streamResyncHandlers.removeValue(forKey: subId)
                    if let h {
                        return (h, rh)
                    }
                    // arrived before subscribeStream registered subId
                    var entry = earlyEventBuffer[subId] ?? (Date(), [], false)
                    entry.resynced = true
                    earlyEventBuffer[subId] = entry
                    return nil
                }

                if let h = streamHandlers[subId] {
                    return (h, nil)
                }

                // Buffer early events arriving in the micro-window before `subscribeStream` registers `subId`.
                let now = Date()
                earlyEventBuffer = earlyEventBuffer.filter { now.timeIntervalSince($0.value.timestamp) < 10.0 }
                var entry = earlyEventBuffer[subId] ?? (now, [], false)
                if entry.batches.count < 16 {
                    entry.batches.append(encodedEvents)
                }
                earlyEventBuffer[subId] = entry
                return nil
            }

            guard let matchedHandler = handler else { return }
            let (activeHandler, activeResync) = matchedHandler
            if !encodedEvents.isEmpty {
                activeHandler(encodedEvents)
            }
            if isResync {
                activeResync?()
            } else {
                // Send flow-control credit AFTER batch processing finishes to preserve backpressure.
                sendNotification(method: "$/credit", params: ["sub": subId, "n": 1])
            }
            return
        }

        guard let idNum = root["id"] as? NSNumber else { return }
        let reqId = idNum.int64Value

        let waiter = lock.withLock {
            pendingWaiters.removeValue(forKey: reqId)
        }
        guard let waiter else { return }
        waiter.timeoutWorkItem.cancel()

        if let errObj = root["error"] as? [String: Any] {
            let code = (errObj["code"] as? NSNumber)?.intValue ?? -1
            let msg = (errObj["message"] as? String) ?? "未知内核错误"
            waiter.complete(.failure(ConcordCoreError.rpcError(code: code, message: msg)))
            return
        }

        if let resultObj = root["result"] {
            if resultObj is NSNull {
                waiter.complete(.success(Data("null".utf8)))
            } else if let resultData = try? JSONSerialization.data(withJSONObject: resultObj) {
                waiter.complete(.success(resultData))
            } else {
                waiter.complete(.failure(ConcordCoreError.invalidResponse(method: "id=\(reqId)")))
            }
        } else {
            waiter.complete(.success(Data("{}".utf8)))
        }
    }

    private func allocateRequest() throws -> (UInt64, Int64) {
        try lock.withLock {
            guard sessionId != 0 else {
                throw ConcordCoreError.sessionOpenFailed
            }
            let reqId = nextRequestId
            nextRequestId += 1
            return (sessionId, reqId)
        }
    }

    private func sendNotification(method: String, params: [String: Any]) {
        let sid = lock.withLock { sessionId }
        guard sid != 0 else { return }
        let envelope: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
            "params": params
        ]
        guard let payload = try? JSONSerialization.data(withJSONObject: envelope) else { return }
        _ = payload.withUnsafeBytes { rawBuf in
            let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress
            return concord_send(sid, ptr, payload.count)
        }
    }
}
