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
    guard let context else { return false }
    let box = Unmanaged<CallbackBox>.fromOpaque(context).takeUnretainedValue()
    guard let owner = box.owner else { return false }
    if let data, len > 0 {
        let payload = Data(bytes: data, count: len)
        owner.handleIncomingMessage(payload)
    }
    return true
}

private func concordReleaseTrampoline(context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    Unmanaged<CallbackBox>.fromOpaque(context).release()
}

final class ConcordCoreSession {
    static let shared = ConcordCoreSession()

    struct StreamSubscription {
        let requestId: Int64
        let subId: UInt64
        let snapshotData: Data?
    }

    private let lock = NSLock()
    private var sessionId: UInt64 = 0
    private var initializedHome: String?
    private var nextRequestId: Int64 = 1
    private var pendingWaiters: [Int64: (Result<Data, Error>) -> Void] = [:]
    private var streamHandlers: [UInt64: ([Data]) -> Void] = [:]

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
        Self.configureTailscaleEnvironmentOnce()
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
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

        var needsHello = false
        lock.lock()
        if sessionId == 0 {
            let box = CallbackBox(owner: self)
            let opaque = Unmanaged.passRetained(box).toOpaque()
            let sid = concord_open_callback(concordDeliverTrampoline, opaque, concordReleaseTrampoline)
            if sid == 0 {
                lock.unlock()
                throw ConcordCoreError.sessionOpenFailed
            }
            sessionId = sid
            needsHello = true
        }
        let targetHome = homeURL.path
        let needsInit = (initializedHome != targetHome) || needsHello
        lock.unlock()

        if needsHello {
            let helloParams: [String: Any] = [
                "protocol": ["min": 1, "max": 1],
                "client": ["name": "Concord-iOS", "version": "1.2.2"]
            ]
            _ = try await callRaw(method: "core.hello", paramsObject: helloParams)
        }

        if needsInit {
            let initParams: [String: Any] = [
                "home": targetHome
            ]
            _ = try await callRaw(method: "core.init", paramsObject: initParams)
            lock.lock()
            initializedHome = targetHome
            lock.unlock()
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
        let (sid, reqId) = try allocateRequest()
        let envelope: [String: Any] = [
            "jsonrpc": "2.0",
            "id": reqId,
            "method": method,
            "params": paramsObject
        ]
        let payload = try JSONSerialization.data(withJSONObject: envelope)

        return try await withCheckedThrowingContinuation { continuation in
            let lockRef = self.lock
            lockRef.lock()
            self.pendingWaiters[reqId] = { result in
                continuation.resume(with: result)
            }
            lockRef.unlock()

            let sent = payload.withUnsafeBytes { rawBuf -> Int32 in
                let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress
                return concord_send(sid, ptr, payload.count)
            }

            if sent == 0 {
                lockRef.lock()
                let waiter = self.pendingWaiters.removeValue(forKey: reqId)
                lockRef.unlock()
                waiter?(.failure(ConcordCoreError.sendFailed(method: method)))
                return
            }

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let timedOutWaiter = self.pendingWaiters.removeValue(forKey: reqId)
                self.lock.unlock()
                if let timedOutWaiter {
                    self.sendNotification(method: "$/cancel", params: ["id": reqId])
                    timedOutWaiter(.failure(ConcordCoreError.timeout(method: method)))
                }
            }
        }
    }

    // MARK: - Stream Subscriptions (`*.watch`)

    func subscribeStream(
        method: String,
        paramsObject: [String: Any] = [:],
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

        let rawReply: Data = try await withCheckedThrowingContinuation { continuation in
            self.lock.lock()
            self.pendingWaiters[reqId] = { continuation.resume(with: $0) }
            self.lock.unlock()

            let sent = payload.withUnsafeBytes { rawBuf -> Int32 in
                let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress
                return concord_send(sid, ptr, payload.count)
            }
            if sent == 0 {
                self.lock.lock()
                let waiter = self.pendingWaiters.removeValue(forKey: reqId)
                self.lock.unlock()
                waiter?(.failure(ConcordCoreError.sendFailed(method: method)))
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

        lock.lock()
        streamHandlers[subId] = onBatch
        lock.unlock()

        return StreamSubscription(requestId: reqId, subId: subId, snapshotData: snapshotData)
    }

    func unsubscribeStream(_ sub: StreamSubscription) {
        lock.lock()
        streamHandlers.removeValue(forKey: sub.subId)
        lock.unlock()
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

    // MARK: - Incoming Dispatch

    fileprivate func handleIncomingMessage(_ data: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        if let method = root["method"] as? String, method == "$/event",
           let params = root["params"] as? [String: Any],
           let subNum = params["sub"] as? NSNumber {
            let subId = subNum.uint64Value
            lock.lock()
            let handler = streamHandlers[subId]
            lock.unlock()

            guard let handler else { return }
            var encodedEvents: [Data] = []
            if let eventsArray = params["data"] as? [Any] {
                for item in eventsArray {
                    if let itemData = try? JSONSerialization.data(withJSONObject: item) {
                        encodedEvents.append(itemData)
                    }
                }
            }
            sendNotification(method: "$/credit", params: ["sub": subId, "n": 1])
            if !encodedEvents.isEmpty {
                handler(encodedEvents)
            }
            return
        }

        guard let idNum = root["id"] as? NSNumber else { return }
        let reqId = idNum.int64Value

        lock.lock()
        let waiter = pendingWaiters.removeValue(forKey: reqId)
        lock.unlock()
        guard let waiter else { return }

        if let errObj = root["error"] as? [String: Any] {
            let code = (errObj["code"] as? NSNumber)?.intValue ?? -1
            let msg = (errObj["message"] as? String) ?? "未知内核错误"
            waiter(.failure(ConcordCoreError.rpcError(code: code, message: msg)))
            return
        }

        if let resultObj = root["result"] {
            if resultObj is NSNull {
                waiter(.success(Data("null".utf8)))
            } else if let resultData = try? JSONSerialization.data(withJSONObject: resultObj) {
                waiter(.success(resultData))
            } else {
                waiter(.failure(ConcordCoreError.invalidResponse(method: "id=\(reqId)")))
            }
        } else {
            waiter(.success(Data("{}".utf8)))
        }
    }

    private func allocateRequest() throws -> (UInt64, Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard sessionId != 0 else {
            throw ConcordCoreError.sessionOpenFailed
        }
        let reqId = nextRequestId
        nextRequestId += 1
        return (sessionId, reqId)
    }

    private func sendNotification(method: String, params: [String: Any]) {
        lock.lock()
        let sid = sessionId
        lock.unlock()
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
