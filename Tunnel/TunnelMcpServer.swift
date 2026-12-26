import Foundation
import Network

/// Lightweight, stateless MCP (Model Context Protocol, Streamable HTTP `2025-03-26` / `2024-11-05`)
/// server running inside `PacketTunnelProvider` (`127.0.0.1:6171/v1/mcp`, or `0.0.0.0:6171/v1/mcp` +
/// Tailscale `tailscaleInbound` when `allowPeerAccess` is enabled).
final class TunnelMcpServer {
    struct HostContext {
        var snapshotProvider: () -> TunnelIPC.RuntimeSnapshot
        var clearLogs: () -> Void
    }

    private let queue = DispatchQueue(label: "app.concord.ios.tunnel.mcp")
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var currentSettings = ManagedMcpSettings(enabled: false)
    private var activeEndpoint: String?
    private var handledCallCount: Int = 0
    private let hostContext: HostContext

    private let maxRequestBytes = 512 * 1024

    init(hostContext: HostContext) {
        self.hostContext = hostContext
    }

    var statusSummary: (endpoint: String?, callCount: Int) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (activeEndpoint, handledCallCount)
    }

    func apply(settings: ManagedMcpSettings) {
        queue.async {
            if self.listener != nil, self.currentSettings == settings {
                return
            }
            self.stopOnQueue()
            self.currentSettings = settings
            guard settings.enabled, settings.port > 1,
                  let nwPort = NWEndpoint.Port(rawValue: settings.port) else {
                return
            }

            do {
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                params.acceptLocalOnly = !settings.allowPeerAccess

                let newListener = try NWListener(using: params, on: nwPort)
                let bindHost = settings.allowPeerAccess ? "0.0.0.0" : "127.0.0.1"
                let endpointText = "http://\(bindHost):\(settings.port)/v1/mcp"

                newListener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.stateLock.lock()
                        self.activeEndpoint = endpointText
                        self.stateLock.unlock()
                    case .failed, .cancelled:
                        self.stateLock.lock()
                        if self.activeEndpoint == endpointText {
                            self.activeEndpoint = nil
                        }
                        self.stateLock.unlock()
                    default:
                        break
                    }
                }

                newListener.newConnectionHandler = { [weak self] conn in
                    self?.handleConnection(conn, settings: settings)
                }

                self.listener = newListener
                newListener.start(queue: self.queue)
            } catch {
                self.stateLock.lock()
                self.activeEndpoint = nil
                self.stateLock.unlock()
            }
        }
    }

    func stop() {
        queue.async {
            self.stopOnQueue()
        }
    }

    private func stopOnQueue() {
        listener?.cancel()
        listener = nil
        stateLock.lock()
        activeEndpoint = nil
        stateLock.unlock()
    }

    // MARK: - HTTP Connection Framing

    private func handleConnection(_ connection: NWConnection, settings: ManagedMcpSettings) {
        connection.start(queue: queue)
        receiveHTTPRequest(on: connection, buffer: Data(), settings: settings)
    }

    private func receiveHTTPRequest(
        on connection: NWConnection,
        buffer: Data,
        settings: ManagedMcpSettings
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let chunk {
                accumulated.append(chunk)
            }

            if accumulated.count > self.maxRequestBytes {
                self.sendHTTP(on: connection, status: "413 Payload Too Large", contentType: "application/json", body: Data("{\"error\":\"payload_too_large\"}".utf8))
                return
            }

            let separator = Data("\r\n\r\n".utf8)
            if let headerRange = accumulated.range(of: separator) {
                let headerData = accumulated.subdata(in: 0..<headerRange.lowerBound)
                let bodyStart = headerRange.upperBound
                let headerText = String(data: headerData, encoding: .utf8) ?? ""
                let parsed = Self.parseHTTPHead(headerText)
                let expectedBodyLen = Int(parsed.headers["content-length"] ?? "0") ?? 0
                let currentBodyLen = accumulated.count - bodyStart

                if currentBodyLen < expectedBodyLen && !isComplete {
                    self.receiveHTTPRequest(on: connection, buffer: accumulated, settings: settings)
                    return
                }

                let endIdx = min(accumulated.count, bodyStart + max(0, expectedBodyLen))
                let bodyData = (expectedBodyLen > 0 && endIdx >= bodyStart)
                    ? accumulated.subdata(in: bodyStart..<endIdx)
                    : accumulated.subdata(in: bodyStart..<accumulated.count)

                Task {
                    await self.dispatchHTTPRequest(
                        on: connection,
                        method: parsed.method,
                        path: parsed.path,
                        headers: parsed.headers,
                        body: bodyData,
                        settings: settings
                    )
                }
            } else if isComplete {
                connection.cancel()
            } else {
                self.receiveHTTPRequest(on: connection, buffer: accumulated, settings: settings)
            }
        }
    }

    private static func parseHTTPHead(_ raw: String) -> (method: String, path: String, headers: [String: String]) {
        let lines = raw.components(separatedBy: "\r\n")
        let reqParts = (lines.first ?? "").split(separator: " ")
        let method = reqParts.first.map(String.init)?.uppercased() ?? "GET"
        let fullPath = reqParts.count > 1 ? String(reqParts[1]) : "/"
        let cleanPath = fullPath.split(separator: "?").first.map(String.init) ?? "/"

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        return (method, cleanPath, headers)
    }

    private func dispatchHTTPRequest(
        on connection: NWConnection,
        method: String,
        path: String,
        headers: [String: String],
        body: Data,
        settings: ManagedMcpSettings
    ) async {
        if method == "OPTIONS" {
            sendHTTP(on: connection, status: "204 No Content", contentType: "text/plain", body: Data())
            return
        }

        if !verifyAuthorization(headers: headers, expectedKey: settings.apiKey) {
            let unauthorized = Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32001,\"message\":\"Unauthorized: invalid or missing Bearer / X-Key token\"}}".utf8)
            sendHTTP(on: connection, status: "401 Unauthorized", contentType: "application/json", body: unauthorized)
            return
        }

        if method == "GET" && path == "/health" {
            let snap = hostContext.snapshotProvider()
            let healthObj: [String: Any] = [
                "ok": true,
                "server": "concord-ios-mcp",
                "uptimeSeconds": snap.uptimeSeconds,
                "memoryFootprintMB": snap.memoryFootprintMB,
                "toolsCount": Self.toolDefinitions.count
            ]
            let data = (try? JSONSerialization.data(withJSONObject: healthObj)) ?? Data("{\"ok\":true}".utf8)
            sendHTTP(on: connection, status: "200 OK", contentType: "application/json", body: data)
            return
        }

        guard path == "/v1/mcp" || path == "/mcp" else {
            sendHTTP(on: connection, status: "404 Not Found", contentType: "application/json", body: Data("{\"error\":\"not_found\",\"endpoint\":\"/v1/mcp\"}".utf8))
            return
        }

        if method == "GET" {
            let accept = headers["accept"]?.lowercased() ?? ""
            if accept.contains("text/event-stream") {
                // Per MCP 2025-03-26 Streamable HTTP specification, stateless servers return 405 on GET SSE probes.
                sendHTTP(on: connection, status: "405 Method Not Allowed", contentType: "text/plain", body: Data())
            } else {
                let info: [String: Any] = [
                    "name": "concord-ios-mcp",
                    "version": "1.1.0",
                    "protocol": "mcp-streamable-http",
                    "tools": Self.toolDefinitions.count
                ]
                let data = (try? JSONSerialization.data(withJSONObject: info)) ?? Data("{}".utf8)
                sendHTTP(on: connection, status: "200 OK", contentType: "application/json", body: data)
            }
            return
        }

        guard method == "POST" else {
            sendHTTP(on: connection, status: "405 Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }

        guard let parsedJSON = try? JSONSerialization.jsonObject(with: body) else {
            let parseErr = Self.rpcErrorObject(id: NSNull(), code: -32700, message: "Parse error")
            let data = (try? JSONSerialization.data(withJSONObject: parseErr)) ?? Data()
            sendHTTP(on: connection, status: "200 OK", contentType: "application/json", body: data)
            return
        }

        if let single = parsedJSON as? [String: Any] {
            if let reply = await handleJSONRPCMessage(single) {
                let data = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data()
                sendHTTP(on: connection, status: "200 OK", contentType: "application/json", body: data)
            } else {
                sendHTTP(on: connection, status: "202 Accepted", contentType: "text/plain", body: Data())
            }
        } else if let batch = parsedJSON as? [[String: Any]] {
            var replies: [[String: Any]] = []
            for item in batch {
                if let reply = await handleJSONRPCMessage(item) {
                    replies.append(reply)
                }
            }
            if replies.isEmpty {
                sendHTTP(on: connection, status: "202 Accepted", contentType: "text/plain", body: Data())
            } else {
                let data = (try? JSONSerialization.data(withJSONObject: replies)) ?? Data()
                sendHTTP(on: connection, status: "200 OK", contentType: "application/json", body: data)
            }
        } else {
            let inv = Self.rpcErrorObject(id: NSNull(), code: -32600, message: "Invalid Request")
            let data = (try? JSONSerialization.data(withJSONObject: inv)) ?? Data()
            sendHTTP(on: connection, status: "200 OK", contentType: "application/json", body: data)
        }
    }

    private func verifyAuthorization(headers: [String: String], expectedKey: String) -> Bool {
        let trimmed = expectedKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        var provided: String?
        if let auth = headers["authorization"] {
            if auth.lowercased().hasPrefix("bearer ") {
                provided = String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            } else {
                provided = auth.trimmingCharacters(in: .whitespaces)
            }
        } else if let xKey = headers["x-key"] {
            provided = xKey.trimmingCharacters(in: .whitespaces)
        } else if let apiKey = headers["x-api-key"] {
            provided = apiKey.trimmingCharacters(in: .whitespaces)
        }

        guard let candidate = provided else { return false }
        let lhs = Array(trimmed.utf8)
        let rhs = Array(candidate.utf8)
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<lhs.count {
            diff |= (lhs[i] ^ rhs[i])
        }
        return diff == 0
    }

    private func sendHTTP(
        on connection: NWConnection,
        status: String,
        contentType: String,
        body: Data
    ) {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        head += "Access-Control-Allow-Headers: Content-Type, Authorization, X-Key, X-API-Key, Mcp-Session-Id\r\n"
        head += "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
        head += "Connection: close\r\n\r\n"

        var wire = Data(head.utf8)
        wire.append(body)
        connection.send(content: wire, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - MCP JSON-RPC 2.0 Dispatcher

    private func handleJSONRPCMessage(_ msg: [String: Any]) async -> [String: Any]? {
        let hasId = msg.keys.contains("id") && !(msg["id"] is NSNull)
        let rpcId: Any = msg["id"] ?? NSNull()
        guard let method = msg["method"] as? String else {
            return hasId ? Self.rpcErrorObject(id: rpcId, code: -32600, message: "Missing method") : nil
        }

        // Notifications require no JSON-RPC response body.
        if !hasId || method.hasPrefix("notifications/") {
            return nil
        }

        let params = (msg["params"] as? [String: Any]) ?? [:]

        switch method {
        case "initialize":
            let clientVersion = (params["protocolVersion"] as? String) ?? "2025-03-26"
            let supported = ["2025-03-26", "2024-11-05"]
            let negotiated = supported.contains(clientVersion) ? clientVersion : "2025-03-26"
            return Self.rpcResultObject(id: rpcId, result: [
                "protocolVersion": negotiated,
                "capabilities": [
                    "tools": ["listChanged": false]
                ],
                "serverInfo": [
                    "name": "concord-ios-mcp",
                    "version": "1.1.0"
                ],
                "instructions": "Concord iOS PacketTunnel MCP server controlling Rust proxy routing, proxy groups, MITM captures, Surge modules, DNS, and Tailscale mesh."
            ])

        case "ping":
            return Self.rpcResultObject(id: rpcId, result: [String: Any]())

        case "tools/list":
            return Self.rpcResultObject(id: rpcId, result: [
                "tools": Self.toolDefinitions
            ])

        case "tools/call":
            guard let toolName = params["name"] as? String else {
                return Self.rpcErrorObject(id: rpcId, code: -32602, message: "Missing tool name")
            }
            let args = (params["arguments"] as? [String: Any]) ?? [:]
            stateLock.lock()
            handledCallCount += 1
            stateLock.unlock()

            let (text, isError) = await executeTool(name: toolName, args: args)
            return Self.rpcResultObject(id: rpcId, result: [
                "content": [
                    ["type": "text", "text": text]
                ],
                "isError": isError
            ])

        default:
            return Self.rpcErrorObject(id: rpcId, code: -32601, message: "Method not found: \(method)")
        }
    }

    private static func rpcResultObject(id: Any, result: Any) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func rpcErrorObject(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    // MARK: - 25 Concord MCP Tools Implementation

    private func executeTool(name: String, args: [String: Any]) async -> (String, Bool) {
        do {
            switch name {
            case "concord_get_status":
                let snap = hostContext.snapshotProvider()
                let generalRaw = try? await ConcordCoreSession.shared.callRaw(method: "config.general")
                let generalObj = generalRaw.flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [String: Any]()
                let payload: [String: Any] = [
                    "pid": snap.pid,
                    "uptimeSeconds": snap.uptimeSeconds,
                    "memoryFootprintMB": snap.memoryFootprintMB,
                    "memoryLimitMB": snap.memoryLimitMB,
                    "traffic": [
                        "upBytesPerSec": snap.traffic.up,
                        "downBytesPerSec": snap.traffic.down,
                        "totalUpBytes": snap.traffic.totalUp,
                        "totalDownBytes": snap.traffic.totalDown
                    ],
                    "openConnections": snap.openConnectionCount,
                    "tailscale": [
                        "state": snap.tailscaleBrief?.state ?? "disabled",
                        "ipv4": snap.tailscaleBrief?.ipv4 as Any,
                        "onlinePeers": snap.tailscaleBrief?.onlinePeers ?? 0
                    ],
                    "mcpEndpoint": snap.mcpListeningEndpoint as Any,
                    "mcpCallCount": snap.mcpCallCount,
                    "general": generalObj
                ]
                return (Self.prettyJSON(payload), false)

            case "concord_get_core_stats":
                let view = (args["view"] as? String) ?? "detail"
                let raw = try await ConcordCoreSession.shared.callRaw(method: "core.stats", paramsObject: ["view": view])
                return (Self.prettyData(raw), false)

            case "concord_release_memory":
                try await ConcordCoreSession.shared.callVoid(method: "core.releaseMemory")
                let snap = hostContext.snapshotProvider()
                return (Self.prettyJSON(["released": true, "memoryFootprintMB": snap.memoryFootprintMB]), false)

            case "concord_get_warnings":
                let raw = try await ConcordCoreSession.shared.callRaw(method: "core.lastWarnings")
                return (Self.prettyData(raw), false)

            case "concord_get_outbound_mode":
                let raw = try await ConcordCoreSession.shared.callRaw(method: "config.general")
                return (Self.prettyData(raw), false)

            case "concord_set_outbound_mode":
                guard let mode = args["mode"] as? String, ["rule", "global", "direct"].contains(mode) else {
                    return ("Invalid mode: expected 'rule', 'global', or 'direct'", true)
                }
                let raw = try await ConcordCoreSession.shared.callRaw(method: "config.patch", paramsObject: ["mode": mode])
                return (Self.prettyData(raw), false)

            case "concord_list_proxy_groups":
                let groupsRaw = try await ConcordCoreSession.shared.callRaw(method: "proxy.groups")
                let includeStates = (args["includeStates"] as? Bool) ?? true
                if includeStates,
                   let statesRaw = try? await ConcordCoreSession.shared.callRaw(method: "proxy.states"),
                   let gObj = try? JSONSerialization.jsonObject(with: groupsRaw),
                   let sObj = try? JSONSerialization.jsonObject(with: statesRaw) {
                    return (Self.prettyJSON(["groups": gObj, "states": sObj]), false)
                }
                return (Self.prettyData(groupsRaw), false)

            case "concord_select_proxy":
                guard let group = args["group"] as? String, let proxy = args["proxy"] as? String else {
                    return ("Missing required 'group' or 'proxy'", true)
                }
                let raw = try await ConcordCoreSession.shared.callRaw(
                    method: "proxy.select",
                    paramsObject: ["group": group, "proxy": proxy]
                )
                return (Self.prettyData(raw), false)

            case "concord_test_proxy_delay":
                guard let proxy = args["proxy"] as? String else {
                    return ("Missing required 'proxy'", true)
                }
                var params: [String: Any] = [
                    "proxy": proxy,
                    "timeout": (args["timeoutMs"] as? Int) ?? 5000
                ]
                if let url = args["url"] as? String, !url.isEmpty {
                    params["url"] = url
                } else {
                    params["url"] = "https://www.gstatic.com/generate_204"
                }
                let raw = try await ConcordCoreSession.shared.callRaw(method: "delay.test", paramsObject: params)
                return (Self.prettyData(raw), false)

            case "concord_list_providers":
                let raw = try await ConcordCoreSession.shared.callRaw(method: "provider.list")
                return (Self.prettyData(raw), false)

            case "concord_update_provider":
                guard let providerName = args["name"] as? String else {
                    return ("Missing required 'name'", true)
                }
                try await ConcordCoreSession.shared.callVoid(method: "provider.update", paramsObject: ["name": providerName])
                return (Self.prettyJSON(["updated": providerName]), false)

            case "concord_get_traffic":
                if (args["reset"] as? Bool) == true {
                    try await ConcordCoreSession.shared.callVoid(method: "traffic.reset")
                }
                let snap = hostContext.snapshotProvider()
                return (Self.prettyJSON([
                    "upBytesPerSec": snap.traffic.up,
                    "downBytesPerSec": snap.traffic.down,
                    "totalUpBytes": snap.traffic.totalUp,
                    "totalDownBytes": snap.traffic.totalDown
                ]), false)

            case "concord_list_connections":
                let snap = hostContext.snapshotProvider()
                let filter = ((args["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let limit = max(1, min(200, (args["limit"] as? Int) ?? 50))
                let matched = snap.activeConnections.filter { item in
                    guard !filter.isEmpty else { return true }
                    return item.displayTarget.localizedCaseInsensitiveContains(filter)
                        || item.rule.localizedCaseInsensitiveContains(filter)
                        || item.network.localizedCaseInsensitiveContains(filter)
                        || item.chains.joined(separator: " ").localizedCaseInsensitiveContains(filter)
                }
                let encoded = try JSONEncoder().encode(Array(matched.prefix(limit)))
                return (Self.prettyData(encoded), false)

            case "concord_close_connections":
                let closeAll = (args["all"] as? Bool) ?? false
                var params: [String: Any] = ["all": closeAll]
                if let ids = args["ids"] as? [NSNumber] {
                    params["ids"] = ids.map(\.uint64Value)
                }
                try await ConcordCoreSession.shared.callVoid(method: "connection.close", paramsObject: params)
                return (Self.prettyJSON(["closed": true, "all": closeAll]), false)

            case "concord_list_rules":
                let raw = try await ConcordCoreSession.shared.callRaw(method: "rule.list")
                let query = ((args["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let limit = max(1, min(500, (args["limit"] as? Int) ?? 100))
                if let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                   let rules = obj["rules"] as? [[String: Any]] {
                    let filtered = rules.filter { r in
                        guard !query.isEmpty else { return true }
                        let line = "\(r["type"] ?? "") \(r["payload"] ?? "") \(r["proxy"] ?? "")"
                        return line.localizedCaseInsensitiveContains(query)
                    }
                    return (Self.prettyJSON([
                        "total": rules.count,
                        "matched": filtered.count,
                        "rules": Array(filtered.prefix(limit))
                    ]), false)
                }
                return (Self.prettyData(raw), false)

            case "concord_dns_query":
                guard let domain = args["name"] as? String, !domain.isEmpty else {
                    return ("Missing required 'name' (domain)", true)
                }
                let recordType = (args["type"] as? String) ?? "A"
                let raw = try await ConcordCoreSession.shared.callRaw(
                    method: "dns.query",
                    paramsObject: ["name": domain, "type": recordType]
                )
                return (Self.prettyData(raw), false)

            case "concord_flush_dns":
                try await ConcordCoreSession.shared.callVoid(method: "dns.clearCache")
                if (args["flushFakeIp"] as? Bool) ?? true {
                    try await ConcordCoreSession.shared.callVoid(method: "dns.flushFakeIp")
                }
                return (Self.prettyJSON(["clearedDnsCache": true]), false)

            case "concord_probe_outbound_ip":
                var params: [String: Any] = [:]
                if let proxy = args["proxy"] as? String, !proxy.isEmpty {
                    params["proxy"] = proxy
                }
                let raw = try await ConcordCoreSession.shared.callRaw(method: "probe.outboundIp", paramsObject: params)
                return (Self.prettyData(raw), false)

            case "concord_get_logs":
                if (args["clear"] as? Bool) == true {
                    hostContext.clearLogs()
                    return (Self.prettyJSON(["cleared": true]), false)
                }
                let snap = hostContext.snapshotProvider()
                let level = ((args["level"] as? String) ?? "").lowercased()
                let query = ((args["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let limit = max(1, min(300, (args["limit"] as? Int) ?? 80))
                let logs = snap.recentLogs.filter { item in
                    let okLevel = level.isEmpty || item.level.lowercased() == level
                    let okQuery = query.isEmpty || item.text.localizedCaseInsensitiveContains(query)
                    return okLevel && okQuery
                }
                let encoded = try JSONEncoder().encode(Array(logs.suffix(limit)))
                return (Self.prettyData(encoded), false)

            case "concord_mitm_status":
                let certRaw = try await ConcordCoreSession.shared.callRaw(method: "mitm.certificate")
                let modRaw = try await ConcordCoreSession.shared.callRaw(method: "mitm.moduleStatus")
                let certObj = (try? JSONSerialization.jsonObject(with: certRaw)) ?? [String: Any]()
                let modObj = (try? JSONSerialization.jsonObject(with: modRaw)) ?? [String: Any]()
                return (Self.prettyJSON(["certificate": certObj, "modules": modObj]), false)

            case "concord_mitm_fetch_modules":
                var params: [String: Any] = [:]
                if let modName = args["name"] as? String, !modName.isEmpty {
                    params["name"] = modName
                }
                try await ConcordCoreSession.shared.callVoid(method: "mitm.fetchModule", paramsObject: params)
                return (Self.prettyJSON(["fetched": true]), false)

            case "concord_mitm_query_captures":
                let limit = max(1, min(64, (args["limit"] as? Int) ?? 30))
                var filter: [String: Any] = [:]
                if let text = args["query"] as? String, !text.isEmpty {
                    filter["text"] = text
                }
                let raw = try await ConcordCoreSession.shared.callRaw(
                    method: "mitm.query",
                    paramsObject: ["filter": filter, "limit": limit]
                )
                return (Self.prettyData(raw), false)

            case "concord_mitm_get_exchange":
                guard let idNum = args["id"] as? NSNumber else {
                    return ("Missing required integer 'id'", true)
                }
                let exId = idNum.int64Value
                let detailRaw = try await ConcordCoreSession.shared.callRaw(method: "mitm.exchange", paramsObject: ["id": exId])
                let reqBody: ConcordMitmBodyResult? = try? await ConcordCoreSession.shared.call(method: "mitm.body", paramsObject: ["id": exId, "response": false])
                let respBody: ConcordMitmBodyResult? = try? await ConcordCoreSession.shared.call(method: "mitm.body", paramsObject: ["id": exId, "response": true])
                let detailObj = (try? JSONSerialization.jsonObject(with: detailRaw)) ?? [String: Any]()
                return (Self.prettyJSON([
                    "exchange": detailObj,
                    "requestBodyPreview": reqBody?.result?.previewText as Any,
                    "responseBodyPreview": respBody?.result?.previewText as Any
                ]), false)

            case "concord_tailscale_status":
                let raw = try await ConcordCoreSession.shared.callRaw(
                    method: "mesh.status",
                    paramsObject: ["network": "tailscale"]
                )
                return (Self.prettyData(raw), false)

            case "concord_tailscale_ping":
                guard let addr = args["addr"] as? String, !addr.isEmpty else {
                    return ("Missing required 'addr' (Tailnet peer IP)", true)
                }
                let timeoutMs = max(200, min(10000, (args["timeoutMs"] as? Int) ?? 3000))
                let raw = try await ConcordCoreSession.shared.callRaw(
                    method: "mesh.ping",
                    paramsObject: ["network": "tailscale", "addr": addr, "timeoutMs": timeoutMs]
                )
                return (Self.prettyData(raw), false)

            default:
                return ("Unknown tool: \(name)", true)
            }
        } catch {
            return ("Error executing \(name): \(error.localizedDescription)", true)
        }
    }

    private static func prettyJSON(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    private static func prettyData(_ data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data),
           JSONSerialization.isValidJSONObject(obj),
           let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: pretty, encoding: .utf8) {
            return str
        }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    // MARK: - Tool Schema Definitions

    static let toolDefinitions: [[String: Any]] = [
        tool("concord_get_status", "Get overall tunnel status, physical memory footprint (against iOS 50 MB limit), traffic rates, active connection count, outbound mode, Tailscale IP, and MCP server info."),
        tool("concord_get_core_stats", "Get Concord engine internal memory breakdown (rules, DNS cache, Fake-IP, connections, MITM leaf cache, Tailscale Go heap).", props: [
            "view": ["type": "string", "enum": ["summary", "detail"], "description": "Memory stats detail level (default: detail)"]
        ]),
        tool("concord_release_memory", "Trigger lossless buffer pool and allocator page release inside the PacketTunnel extension."),
        tool("concord_get_warnings", "List structured configuration warnings reported by Concord for the active profile."),
        tool("concord_get_outbound_mode", "Read current general routing settings including outbound mode (rule / global / direct) and group selections."),
        tool("concord_set_outbound_mode", "Switch Concord outbound routing mode without restarting the tunnel.", props: [
            "mode": ["type": "string", "enum": ["rule", "global", "direct"], "description": "Target outbound routing mode"]
        ], required: ["mode"]),
        tool("concord_list_proxy_groups", "List all Clash/Mihomo proxy groups, their active selection, candidate nodes, and latency history.", props: [
            "includeStates": ["type": "boolean", "description": "Include node delay history and alive flags (default: true)"]
        ]),
        tool("concord_select_proxy", "Select an outbound node in a `select` or `smart` proxy group.", props: [
            "group": ["type": "string", "description": "Proxy group name"],
            "proxy": ["type": "string", "description": "Selected node name (empty string clears manual pin on smart group)"]
        ], required: ["group", "proxy"]),
        tool("concord_test_proxy_delay", "Run a live URL latency test on a specific proxy node or group.", props: [
            "proxy": ["type": "string", "description": "Proxy node or group name"],
            "url": ["type": "string", "description": "Optional probe URL"],
            "timeoutMs": ["type": "integer", "description": "Timeout in milliseconds (default: 5000)"]
        ], required: ["proxy"]),
        tool("concord_list_providers", "List external proxy-providers configured in the active profile."),
        tool("concord_update_provider", "Fetch and reload an external proxy-provider by name.", props: [
            "name": ["type": "string", "description": "Proxy provider name"]
        ], required: ["name"]),
        tool("concord_get_traffic", "Read current upload/download rates and cumulative byte counters, optionally resetting totals.", props: [
            "reset": ["type": "boolean", "description": "Reset cumulative traffic counters"]
        ]),
        tool("concord_list_connections", "List active TCP/UDP connections passing through the tunnel with matched rule and proxy chains.", props: [
            "query": ["type": "string", "description": "Optional substring filter on host, IP, rule, or chain"],
            "limit": ["type": "integer", "description": "Max items to return (1..200, default: 50)"]
        ]),
        tool("concord_close_connections", "Close specific active connections by ID or close all connections.", props: [
            "ids": ["type": "array", "items": ["type": "integer"], "description": "Connection IDs to terminate"],
            "all": ["type": "boolean", "description": "Set true to close every active connection"]
        ]),
        tool("concord_list_rules", "List active routing rules in force.", props: [
            "query": ["type": "string", "description": "Optional filter keyword"],
            "limit": ["type": "integer", "description": "Max rules to return (default: 100)"]
        ]),
        tool("concord_dns_query", "Resolve a domain name through Concord's internal DNS engine.", props: [
            "name": ["type": "string", "description": "Domain name to resolve"],
            "type": ["type": "string", "description": "DNS record type (A, AAAA, HTTPS, TXT; default: A)"]
        ], required: ["name"]),
        tool("concord_flush_dns", "Clear Concord's DNS cache and optionally flush Fake-IP mappings.", props: [
            "flushFakeIp": ["type": "boolean", "description": "Also flush Fake-IP table (default: true)"]
        ]),
        tool("concord_probe_outbound_ip", "Probe the external public IPv4/IPv6 address and ASN seen through an outbound proxy.", props: [
            "proxy": ["type": "string", "description": "Optional proxy/group name"]
        ]),
        tool("concord_get_logs", "Read recent Concord engine logs buffered in PacketTunnel.", props: [
            "level": ["type": "string", "description": "Optional level filter (debug, info, warning, error)"],
            "query": ["type": "string", "description": "Optional substring filter"],
            "limit": ["type": "integer", "description": "Max log lines (default: 80)"],
            "clear": ["type": "boolean", "description": "Clear log buffer"]
        ]),
        tool("concord_mitm_status", "Inspect MITM Root CA certificate status and active Surge/Loon/QX/Stash module statuses."),
        tool("concord_mitm_fetch_modules", "Re-download remote JavaScript resources referenced by installed Surge modules.", props: [
            "name": ["type": "string", "description": "Optional module engine key; omit to refresh all"]
        ]),
        tool("concord_mitm_query_captures", "Query recent HTTP/HTTPS exchanges captured by Concord MITM.", props: [
            "query": ["type": "string", "description": "Optional URL/host/method filter"],
            "limit": ["type": "integer", "description": "Max exchanges (1..64, default: 30)"]
        ]),
        tool("concord_mitm_get_exchange", "Inspect full request/response headers, rewrite actions, and decoded body previews of a captured MITM exchange.", props: [
            "id": ["type": "integer", "description": "Exchange ID from concord_mitm_query_captures"]
        ], required: ["id"]),
        tool("concord_tailscale_status", "Get Tailscale mesh status, this iPhone's Tailnet IPv4/IPv6, login URL state, and peer list."),
        tool("concord_tailscale_ping", "Ping a Tailnet peer IP over Tailscale to check direct vs DERP relay latency.", props: [
            "addr": ["type": "string", "description": "Peer Tailscale IP (e.g. 100.x.y.z)"],
            "timeoutMs": ["type": "integer", "description": "Timeout in milliseconds (default: 3000)"]
        ], required: ["addr"])
    ]

    private static func tool(
        _ name: String,
        _ description: String,
        props: [String: [String: Any]] = [:],
        required: [String] = []
    ) -> [String: Any] {
        var schema: [String: Any] = [
            "type": "object",
            "properties": props
        ]
        if !required.isEmpty {
            schema["required"] = required
        }
        return [
            "name": name,
            "description": description,
            "inputSchema": schema
        ]
    }
}
