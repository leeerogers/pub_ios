import CoreFoundation
import CryptoKit
import Foundation
import Network

/// Stateless MCP (Model Context Protocol, Streamable HTTP `2025-11-25` / `2025-06-18` / `2025-03-26` / `2024-11-05`)
/// server running inside `PacketTunnelProvider` (`127.0.0.1:6171/v1/mcp`, or `0.0.0.0:6171/v1/mcp` +
/// Tailscale `tailscaleInbound` when `allowPeerAccess` and `apiKey` are enabled).
final class TunnelMcpServer: @unchecked Sendable {
    struct HostContext {
        var snapshotProvider: () -> TunnelIPC.RuntimeSnapshot
        var allConnectionsProvider: () -> [ConcordConnectionItem]
        var activeRoutingModeProvider: () -> String
        var didChangeRoutingMode: (String) -> Void
        var didSelectProxy: (String, String) -> Void
        var clearLogs: () -> Void
    }

    private struct ParsedHTTPHead {
        let method: String
        let path: String
        let headers: [String: String]
        let headerEndIndex: Int
        let isChunked: Bool
        let contentLength: Int?
        let expectsContinue: Bool
    }

    private let queue = DispatchQueue(label: "app.concord.ios.tunnel.mcp")
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var currentSettings = ManagedMcpSettings(enabled: false)
    private var activeBindAllInterfaces = false
    private var activePort: UInt16 = 0
    private var activeEndpoint: String?
    private var handledCallCount: Int = 0
    private let hostContext: HostContext

    private let maxConcurrentConnections = 16
    private let maxRequestBytes = 512 * 1024
    private let maxToolOutputBytes = 192 * 1024

    init(hostContext: HostContext) {
        self.hostContext = hostContext
    }

    var statusSummary: (endpoint: String?, callCount: Int) {
        stateLock.withLock {
            (activeEndpoint, handledCallCount)
        }
    }

    func apply(settings: ManagedMcpSettings) {
        queue.async {
            let trimmedKey = settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            // Security invariant: never bind `0.0.0.0` (`allowPeerAccess`) with an empty API key!
            let effectivePeerAccess = settings.allowPeerAccess && !trimmedKey.isEmpty
            let validPort = (1024...65535).contains(Int(settings.port))

            // If listener socket parameters (`enabled`, `port`, `effectivePeerAccess`) haven't changed and listener is live,
            // update `currentSettings` (e.g. `apiKey` / `exposeToTailnet`) in-place without tearing down the socket!
            if self.listener != nil,
               settings.enabled,
               validPort,
               self.activePort == settings.port,
               self.activeBindAllInterfaces == effectivePeerAccess {
                self.currentSettings = settings
                return
            }

            self.stopOnQueue()
            self.currentSettings = settings
            guard settings.enabled, validPort,
                  let nwPort = NWEndpoint.Port(rawValue: settings.port) else {
                return
            }

            do {
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                params.acceptLocalOnly = !effectivePeerAccess

                let newListener = try NWListener(using: params, on: nwPort)
                let bindHost = effectivePeerAccess ? "0.0.0.0" : "127.0.0.1"
                let endpointText = "http://\(bindHost):\(settings.port)/v1/mcp"

                newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                    guard let self, let newListener, self.listener === newListener else { return }
                    switch state {
                    case .ready:
                        self.stateLock.withLock {
                            self.activeEndpoint = endpointText
                        }
                    case .failed, .cancelled:
                        self.listener = nil
                        self.activePort = 0
                        self.stateLock.withLock {
                            self.activeEndpoint = nil
                        }
                    default:
                        break
                    }
                }

                newListener.newConnectionHandler = { [weak self] conn in
                    self?.handleConnection(conn)
                }

                self.listener = newListener
                self.activePort = settings.port
                self.activeBindAllInterfaces = effectivePeerAccess
                newListener.start(queue: self.queue)
            } catch {
                self.listener = nil
                self.activePort = 0
                self.stateLock.withLock {
                    self.activeEndpoint = nil
                }
            }
        }
    }

    func stop() {
        queue.async {
            self.stopOnQueue()
        }
    }

    func stopAndWait() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.stopOnQueue()
                continuation.resume()
            }
        }
    }

    private func stopOnQueue() {
        let oldListener = listener
        listener = nil
        activePort = 0
        oldListener?.cancel()

        for (_, conn) in activeConnections {
            conn.cancel()
        }
        activeConnections.removeAll()

        stateLock.withLock {
            activeEndpoint = nil
        }
    }

    // MARK: - HTTP Connection Framing (`Content-Length` + `Transfer-Encoding: chunked` + `100-continue` + Read Timeout)

    private func handleConnection(_ connection: NWConnection) {
        if activeConnections.count >= maxConcurrentConnections {
            connection.cancel()
            return
        }
        let connId = ObjectIdentifier(connection)
        activeConnections[connId] = connection

        let timeoutItem = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.activeConnections.removeValue(forKey: connId)
            connection.cancel()
        }
        queue.asyncAfter(deadline: .now() + 15.0, execute: timeoutItem)

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                timeoutItem.cancel()
                self?.activeConnections.removeValue(forKey: connId)
            default:
                break
            }
        }

        let snapshotSettings = currentSettings
        connection.start(queue: queue)
        receiveHTTPRequest(
            on: connection,
            buffer: Data(),
            cachedHead: nil,
            sentContinue: false,
            timeoutItem: timeoutItem,
            settings: snapshotSettings
        )
    }

    private func receiveHTTPRequest(
        on connection: NWConnection,
        buffer: Data,
        cachedHead: ParsedHTTPHead?,
        sentContinue: Bool,
        timeoutItem: DispatchWorkItem,
        settings: ManagedMcpSettings
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                timeoutItem.cancel()
                connection.cancel()
                return
            }
            if error != nil {
                timeoutItem.cancel()
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let chunk, !chunk.isEmpty {
                accumulated.append(chunk)
            }

            if accumulated.count > self.maxRequestBytes + 16384 {
                timeoutItem.cancel()
                self.sendHTTP(
                    on: connection,
                    status: "413 Payload Too Large",
                    contentType: "application/json",
                    body: Data("{\"error\":\"payload_too_large\"}".utf8)
                )
                return
            }

            var head = cachedHead
            if head == nil {
                let separator = Data("\r\n\r\n".utf8)
                if let headerRange = accumulated.range(of: separator) {
                    let headerData = accumulated.subdata(in: 0..<headerRange.lowerBound)
                    guard let headerText = String(data: headerData, encoding: .utf8) else {
                        timeoutItem.cancel()
                        self.sendHTTP(on: connection, status: "400 Bad Request", contentType: "application/json", body: Data("{\"error\":\"bad_header\"}".utf8))
                        return
                    }
                    let rawParsed = Self.parseHTTPHead(headerText)
                    let te = rawParsed.headers["transfer-encoding"]?.lowercased() ?? ""
                    let isChunked = te.contains("chunked")
                    var parsedCL: Int?
                    if let clStr = rawParsed.headers["content-length"] {
                        guard let clVal = Int(clStr), clVal >= 0 else {
                            timeoutItem.cancel()
                            self.sendHTTP(on: connection, status: "400 Bad Request", contentType: "application/json", body: Data("{\"error\":\"invalid_content_length\"}".utf8))
                            return
                        }
                        if clVal > self.maxRequestBytes {
                            timeoutItem.cancel()
                            self.sendHTTP(on: connection, status: "413 Payload Too Large", contentType: "application/json", body: Data("{\"error\":\"payload_too_large\"}".utf8))
                            return
                        }
                        parsedCL = clVal
                    }
                    let expects100 = (rawParsed.headers["expect"]?.lowercased().contains("100-continue") == true)
                    head = ParsedHTTPHead(
                        method: rawParsed.method,
                        path: rawParsed.path,
                        headers: rawParsed.headers,
                        headerEndIndex: headerRange.upperBound,
                        isChunked: isChunked,
                        contentLength: parsedCL,
                        expectsContinue: expects100
                    )
                } else if accumulated.count > 16384 {
                    timeoutItem.cancel()
                    self.sendHTTP(on: connection, status: "431 Request Header Fields Too Large", contentType: "application/json", body: Data("{\"error\":\"headers_too_large\"}".utf8))
                    return
                } else if isComplete {
                    timeoutItem.cancel()
                    connection.cancel()
                    return
                } else {
                    self.receiveHTTPRequest(
                        on: connection,
                        buffer: accumulated,
                        cachedHead: nil,
                        sentContinue: sentContinue,
                        timeoutItem: timeoutItem,
                        settings: settings
                    )
                    return
                }
            }

            guard let parsedHead = head else { return }

            var didSendContinue = sentContinue
            if parsedHead.expectsContinue && !didSendContinue {
                didSendContinue = true
                connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { _ in })
            }

            let rawBodySlice = accumulated.subdata(in: parsedHead.headerEndIndex..<accumulated.count)

            if parsedHead.isChunked {
                switch Self.decodeChunkedBody(rawBodySlice, maxBytes: self.maxRequestBytes) {
                case .complete(let decodedBody):
                    timeoutItem.cancel()
                    self.launchRequestTask(on: connection, head: parsedHead, body: decodedBody, settings: settings)
                case .needMore:
                    if isComplete {
                        timeoutItem.cancel()
                        self.sendHTTP(on: connection, status: "400 Bad Request", contentType: "application/json", body: Data("{\"error\":\"incomplete_chunked_body\"}".utf8))
                    } else {
                        self.receiveHTTPRequest(
                            on: connection,
                            buffer: accumulated,
                            cachedHead: parsedHead,
                            sentContinue: didSendContinue,
                            timeoutItem: timeoutItem,
                            settings: settings
                        )
                    }
                case .tooLarge:
                    timeoutItem.cancel()
                    self.sendHTTP(on: connection, status: "413 Payload Too Large", contentType: "application/json", body: Data("{\"error\":\"payload_too_large\"}".utf8))
                case .malformed:
                    timeoutItem.cancel()
                    self.sendHTTP(on: connection, status: "400 Bad Request", contentType: "application/json", body: Data("{\"error\":\"malformed_chunked_body\"}".utf8))
                }
                return
            }

            let expectedLen = parsedHead.contentLength ?? 0
            if rawBodySlice.count < expectedLen {
                if isComplete {
                    timeoutItem.cancel()
                    self.sendHTTP(on: connection, status: "400 Bad Request", contentType: "application/json", body: Data("{\"error\":\"incomplete_body\"}".utf8))
                } else {
                    self.receiveHTTPRequest(
                        on: connection,
                        buffer: accumulated,
                        cachedHead: parsedHead,
                        sentContinue: didSendContinue,
                        timeoutItem: timeoutItem,
                        settings: settings
                    )
                }
                return
            }

            timeoutItem.cancel()
            let exactBody = expectedLen > 0 ? rawBodySlice.subdata(in: 0..<expectedLen) : Data()
            self.launchRequestTask(on: connection, head: parsedHead, body: exactBody, settings: settings)
        }
    }

    private enum ChunkDecodeState {
        case complete(Data)
        case needMore
        case tooLarge
        case malformed
    }

    private static func decodeChunkedBody(_ input: Data, maxBytes: Int) -> ChunkDecodeState {
        var cursor = 0
        var out = Data()
        let crlf = Data("\r\n".utf8)

        while true {
            guard let lineEnd = input.range(of: crlf, options: [], in: cursor..<input.count) else {
                return .needMore
            }
            let sizeLineData = input.subdata(in: cursor..<lineEnd.lowerBound)
            guard let sizeLine = String(data: sizeLineData, encoding: .ascii) else {
                return .malformed
            }
            let hexPart = sizeLine.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !hexPart.isEmpty, let chunkLen = Int(hexPart, radix: 16), chunkLen >= 0 else {
                return .malformed
            }
            cursor = lineEnd.upperBound

            if chunkLen == 0 {
                // Require terminating CRLF (or trailer headers ending with CRLFCRLF)
                if input.count - cursor >= 2 && input.subdata(in: cursor..<(cursor + 2)) == crlf {
                    return .complete(out)
                }
                if let trailerEnd = input.range(of: Data("\r\n\r\n".utf8), options: [], in: cursor..<input.count) {
                    _ = trailerEnd
                    return .complete(out)
                }
                return .needMore
            }

            if out.count + chunkLen > maxBytes {
                return .tooLarge
            }
            guard input.count - cursor >= chunkLen + 2 else {
                return .needMore
            }
            out.append(input.subdata(in: cursor..<(cursor + chunkLen)))
            cursor += chunkLen
            guard input.subdata(in: cursor..<(cursor + 2)) == crlf else {
                return .malformed
            }
            cursor += 2
        }
    }

    private func launchRequestTask(
        on connection: NWConnection,
        head: ParsedHTTPHead,
        body: Data,
        settings: ManagedMcpSettings
    ) {
        Task {
            await self.dispatchHTTPRequest(
                on: connection,
                method: head.method,
                path: head.path,
                headers: head.headers,
                body: body,
                settings: settings
            )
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
                if let existing = headers[k], !existing.isEmpty {
                    headers[k] = "\(existing), \(v)"
                } else {
                    headers[k] = v
                }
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
        // MCP Streamable HTTP DNS-rebinding & browser cross-site defense:
        // Any browser request carrying an `Origin` header is rejected with `403 Forbidden` unless
        // a non-empty `apiKey` is configured AND verified! Never emit `Access-Control-Allow-Origin: *`.
        let hasBrowserOrigin = (headers["origin"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        let trimmedExpectedKey = settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        if hasBrowserOrigin && (trimmedExpectedKey.isEmpty || !verifyAuthorization(headers: headers, expectedKey: trimmedExpectedKey)) {
            let forbidden = Data("{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32003,\"message\":\"Forbidden: cross-origin browser requests require an explicit MCP API key\"}}".utf8)
            sendHTTP(on: connection, status: "403 Forbidden", contentType: "application/json", body: forbidden)
            return
        }

        if method == "OPTIONS" {
            sendHTTP(
                on: connection,
                status: "204 No Content",
                contentType: nil,
                extraHeaders: ["Allow: POST, OPTIONS"],
                body: Data()
            )
            return
        }

        if !verifyAuthorization(headers: headers, expectedKey: trimmedExpectedKey) {
            let unauthorized = Data("{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32001,\"message\":\"Unauthorized: invalid or missing Bearer / X-Key token\"}}".utf8)
            sendHTTP(on: connection, status: "401 Unauthorized", contentType: "application/json", body: unauthorized)
            return
        }

        if method == "GET" && path == "/health" {
            let snap = hostContext.snapshotProvider()
            let healthObj: [String: Any] = [
                "ok": true,
                "server": "concord-ios-mcp",
                "version": ConcordAppInfo.version,
                "uptimeSeconds": snap.uptimeSeconds,
                "memoryFootprintMB": snap.memoryFootprintMB,
                "toolsCount": Self.toolDefinitions.count
            ]
            let data = (try? JSONSerialization.data(withJSONObject: healthObj)) ?? Data("{\"ok\":true}".utf8)
            sendHTTP(on: connection, status: "200 OK", contentType: "application/json", body: data)
            return
        }

        guard path == "/v1/mcp" || path == "/mcp" else {
            sendHTTP(
                on: connection,
                status: "404 Not Found",
                contentType: "application/json",
                body: Data("{\"error\":\"not_found\",\"endpoint\":\"/v1/mcp\"}".utf8)
            )
            return
        }

        // Per MCP Streamable HTTP (`2025-06-18` / `2025-11-25`), stateless servers without an SSE stream
        // MUST return `405 Method Not Allowed` for `GET` on the MCP endpoint.
        guard method == "POST" else {
            sendHTTP(
                on: connection,
                status: "405 Method Not Allowed",
                contentType: nil,
                extraHeaders: ["Allow: POST, OPTIONS"],
                body: Data()
            )
            return
        }

        guard let parsedJSON = try? JSONSerialization.jsonObject(with: body) else {
            let parseErr = Self.rpcErrorObject(id: nil, code: -32700, message: "Parse error")
            let data = (try? JSONSerialization.data(withJSONObject: parseErr)) ?? Data()
            sendHTTP(on: connection, status: "400 Bad Request", contentType: "application/json", body: data)
            return
        }

        if let single = parsedJSON as? [String: Any] {
            let outcome = await handleJSONRPCMessage(single)
            switch outcome {
            case .reply(let replyObj):
                let data = (try? JSONSerialization.data(withJSONObject: replyObj)) ?? Data()
                sendHTTP(on: connection, status: "200 OK", contentType: "application/json", body: data)
            case .acceptedNoBody:
                sendHTTP(on: connection, status: "202 Accepted", contentType: nil, body: Data())
            case .badRequest(let errObj):
                let data = (try? JSONSerialization.data(withJSONObject: errObj)) ?? Data()
                sendHTTP(on: connection, status: "400 Bad Request", contentType: "application/json", body: data)
            }
        } else if let batch = parsedJSON as? [Any] {
            guard !batch.isEmpty else {
                let inv = Self.rpcErrorObject(id: nil, code: -32600, message: "Invalid Request: empty batch")
                let data = (try? JSONSerialization.data(withJSONObject: inv)) ?? Data()
                sendHTTP(on: connection, status: "400 Bad Request", contentType: "application/json", body: data)
                return
            }
            var replies: [[String: Any]] = []
            for elem in batch {
                guard let item = elem as? [String: Any] else {
                    replies.append(Self.rpcErrorObject(id: nil, code: -32600, message: "Invalid Request"))
                    continue
                }
                switch await handleJSONRPCMessage(item) {
                case .reply(let r):
                    replies.append(r)
                case .badRequest(let errObj):
                    replies.append(errObj)
                case .acceptedNoBody:
                    break
                }
            }
            if replies.isEmpty {
                sendHTTP(on: connection, status: "202 Accepted", contentType: nil, body: Data())
            } else {
                let data = (try? JSONSerialization.data(withJSONObject: replies)) ?? Data()
                sendHTTP(on: connection, status: "200 OK", contentType: "application/json", body: data)
            }
        } else {
            let inv = Self.rpcErrorObject(id: nil, code: -32600, message: "Expected a JSON-RPC 2.0 object or batch.")
            let data = (try? JSONSerialization.data(withJSONObject: inv)) ?? Data()
            sendHTTP(on: connection, status: "400 Bad Request", contentType: "application/json", body: data)
        }
    }

    private func verifyAuthorization(headers: [String: String], expectedKey: String) -> Bool {
        guard !expectedKey.isEmpty else { return true }

        var candidates: [String] = []
        if let auth = headers["authorization"] {
            for part in auth.split(separator: ",") {
                let trimmedPart = part.trimmingCharacters(in: .whitespaces)
                if trimmedPart.lowercased().hasPrefix("bearer ") {
                    candidates.append(String(trimmedPart.dropFirst(7)).trimmingCharacters(in: .whitespaces))
                } else if !trimmedPart.isEmpty {
                    candidates.append(trimmedPart)
                }
            }
        }
        if let xKey = headers["x-key"]?.trimmingCharacters(in: .whitespaces), !xKey.isEmpty {
            candidates.append(xKey)
        }
        if let apiKey = headers["x-api-key"]?.trimmingCharacters(in: .whitespaces), !apiKey.isEmpty {
            candidates.append(apiKey)
        }

        guard !candidates.isEmpty else { return false }
        let expectedDigest = Array(SHA256.hash(data: Data(expectedKey.utf8)))

        for candidate in candidates {
            let candidateDigest = Array(SHA256.hash(data: Data(candidate.utf8)))
            var diff: UInt8 = 0
            for i in 0..<expectedDigest.count {
                diff |= (expectedDigest[i] ^ candidateDigest[i])
            }
            if diff == 0 {
                return true
            }
        }
        return false
    }

    private func sendHTTP(
        on connection: NWConnection,
        status: String,
        contentType: String?,
        extraHeaders: [String] = [],
        body: Data
    ) {
        var head = "HTTP/1.1 \(status)\r\n"
        if let contentType, !body.isEmpty {
            head += "Content-Type: \(contentType)\r\n"
        }
        for h in extraHeaders {
            head += "\(h)\r\n"
        }
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n\r\n"

        var wire = Data(head.utf8)
        wire.append(body)
        connection.send(content: wire, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - MCP JSON-RPC 2.0 Dispatcher

    private enum RpcDispatchOutcome {
        case reply([String: Any])
        case acceptedNoBody
        case badRequest([String: Any])
    }

    private func handleJSONRPCMessage(_ msg: [String: Any]) async -> RpcDispatchOutcome {
        let hasIdKey = msg.keys.contains("id")
        let rawId = msg["id"]
        let validId: Any? = {
            if let s = rawId as? String { return s }
            if let n = rawId as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n }
            return nil
        }()

        // Client-sent JSON-RPC Response (contains `result` or `error` and no `method`) -> `202 Accepted`
        if msg["method"] == nil {
            if msg.keys.contains("result") || msg.keys.contains("error") {
                return .acceptedNoBody
            }
            return .badRequest(Self.rpcErrorObject(id: validId, code: -32600, message: "Invalid Request: missing method"))
        }

        guard let method = msg["method"] as? String else {
            return .badRequest(Self.rpcErrorObject(id: validId, code: -32600, message: "Invalid Request: method must be a string"))
        }

        // JSON-RPC Notification (no `id` key, or `notifications/*`) -> `202 Accepted`
        if !hasIdKey || method.hasPrefix("notifications/") {
            return .acceptedNoBody
        }

        // Requests with `id: null` or boolean `id` violate MCP's `RequestId = string | number` schema
        guard let rpcId = validId else {
            return .badRequest(Self.rpcErrorObject(id: nil, code: -32600, message: "Invalid Request: id must be a string or number"))
        }

        let params = (msg["params"] as? [String: Any]) ?? [:]

        switch method {
        case "initialize":
            let supported = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
            let clientVersion = (params["protocolVersion"] as? String) ?? "2025-06-18"
            let negotiated = supported.contains(clientVersion) ? clientVersion : "2025-06-18"
            return .reply(Self.rpcResultObject(id: rpcId, result: [
                "protocolVersion": negotiated,
                "capabilities": [
                    "tools": ["listChanged": false]
                ],
                "serverInfo": [
                    "name": "concord",
                    "title": "Concord iOS",
                    "version": ConcordAppInfo.version
                ],
                "instructions": "Concord iOS PacketTunnel MCP server controlling Rust userspace TUN routing, Clash/Mihomo policy groups, MITM decrypted HTTP captures, HAR 1.2 exports, Surge modules, internal DNS, diagnostics, and Tailscale mesh."
            ]))

        case "ping":
            return .reply(Self.rpcResultObject(id: rpcId, result: [String: Any]()))

        case "tools/list":
            return .reply(Self.rpcResultObject(id: rpcId, result: [
                "tools": Self.toolDefinitions
            ]))

        case "tools/call":
            guard let toolName = params["name"] as? String else {
                return .reply(Self.rpcErrorObject(id: rpcId, code: -32602, message: "The argument 'name' is required."))
            }
            let args: [String: Any]
            if let rawArgs = params["arguments"], !(rawArgs is NSNull) {
                guard let dict = rawArgs as? [String: Any] else {
                    return .reply(Self.rpcErrorObject(id: rpcId, code: -32602, message: "The arguments must be an object."))
                }
                args = dict
            } else {
                args = [:]
            }

            stateLock.withLock {
                handledCallCount += 1
            }

            let (rawText, isError) = await executeTool(name: toolName, args: args)
            let safeText = truncateIfNeeded(rawText)
            return .reply(Self.rpcResultObject(id: rpcId, result: [
                "content": [
                    ["type": "text", "text": safeText]
                ],
                "isError": isError
            ]))

        default:
            return .reply(Self.rpcErrorObject(id: rpcId, code: -32601, message: "Method not found: \(method)"))
        }
    }

    private func truncateIfNeeded(_ text: String) -> String {
        let utf8 = text.utf8
        guard utf8.count > maxToolOutputBytes else { return text }
        let prefixData = Data(utf8.prefix(maxToolOutputBytes))
        let prefixStr = String(decoding: prefixData, as: UTF8.self)
        return "\(prefixStr)\n\n[Truncated: \(maxToolOutputBytes) of \(utf8.count) bytes shown. Narrow the request with the tool's filters or limits.]"
    }

    private static func rpcResultObject(id: Any, result: Any) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func rpcErrorObject(id: Any?, code: Int, message: String) -> [String: Any] {
        var obj: [String: Any] = [
            "jsonrpc": "2.0",
            "error": ["code": code, "message": message]
        ]
        if let id {
            obj["id"] = id
        }
        return obj
    }

    private static func parseStrictInteger(_ raw: Any?) -> Int64? {
        if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            let d = n.doubleValue
            guard d.isFinite, d == d.rounded(.towardZero),
                  d >= Double(Int64.min), d <= Double(Int64.max) else {
                return nil
            }
            return n.int64Value
        }
        if let s = raw as? String, let parsed = Int64(s.trimmingCharacters(in: .whitespaces)) {
            return parsed
        }
        return nil
    }

    private func resolvePrimaryDiagnosticPolicy() async -> String {
        let mode = hostContext.activeRoutingModeProvider().lowercased()
        if mode == "direct" {
            return "DIRECT"
        }
        guard let pg: ConcordProxyGroups = try? await ConcordCoreSession.shared.call(method: "proxy.groups") else {
            return "DIRECT"
        }
        if mode == "global", let globalGroup = pg.groups.first(where: { $0.name.uppercased() == "GLOBAL" }) {
            return globalGroup.now ?? globalGroup.name
        }
        let byName = Dictionary(uniqueKeysWithValues: pg.groups.map { ($0.name, $0) })
        for orderedName in pg.order {
            if let g = byName[orderedName], !g.hidden {
                return g.now ?? g.name
            }
        }
        if let first = pg.groups.first(where: { !$0.hidden }) {
            return first.now ?? first.name
        }
        return "DIRECT"
    }

    // MARK: - 29 Concord MCP Tools Implementation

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
                hostContext.didChangeRoutingMode(mode)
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
                hostContext.didSelectProxy(group, proxy)
                return (Self.prettyData(raw), false)

            case "concord_test_proxy_delay":
                guard let proxy = (args["proxy"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !proxy.isEmpty else {
                    return ("Missing required 'proxy'", true)
                }
                let timeout = max(500, min(15000, (args["timeoutMs"] as? Int) ?? 5000))
                let url = ((args["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                    ?? "https://www.gstatic.com/generate_204"
                let raw = try await ConcordCoreSession.shared.callRaw(
                    method: "delay.test",
                    paramsObject: ["proxy": proxy, "url": url, "timeout": timeout]
                )
                return (Self.prettyData(raw), false)

            case "concord_test_group_delays":
                let groups: ConcordProxyGroups = try await ConcordCoreSession.shared.call(method: "proxy.groups")
                let targetGroup = (args["group"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let timeout = max(500, min(15000, (args["timeoutMs"] as? Int) ?? 5000))
                var targets: [(String, String)] = []
                var seen = Set<String>()

                for g in groups.groups {
                    if !targetGroup.isEmpty && g.name != targetGroup { continue }
                    if targetGroup.isEmpty && g.hidden { continue }
                    let testUrl = g.testUrl.isEmpty ? "https://www.gstatic.com/generate_204" : g.testUrl
                    for m in g.all ?? [] where !seen.contains(m) {
                        seen.insert(m)
                        targets.append((m, testUrl))
                    }
                }

                if targets.isEmpty {
                    return ("No matching policy group or members found", true)
                }

                // Sliding-window bounded concurrency (`maxConcurrency = 8`) prevents 100+ simultaneous
                // TLS handshakes from spiking PacketTunnel over iOS's 50 MB memory limit!
                let maxConcurrency = 8
                var results: [[String: Any]] = []
                results.reserveCapacity(targets.count)

                await withTaskGroup(of: (String, Int).self) { tg in
                    var nextIndex = 0
                    let initialCount = min(maxConcurrency, targets.count)
                    while nextIndex < initialCount {
                        let (member, url) = targets[nextIndex]
                        nextIndex += 1
                        tg.addTask {
                            let res: ConcordDelayResult? = try? await ConcordCoreSession.shared.call(
                                method: "delay.test",
                                paramsObject: ["proxy": member, "url": url, "timeout": timeout]
                            )
                            return (member, res?.value ?? -1)
                        }
                    }

                    while let (member, ms) = await tg.next() {
                        results.append(["proxy": member, "delayMs": ms])
                        if nextIndex < targets.count {
                            let (nextMember, nextURL) = targets[nextIndex]
                            nextIndex += 1
                            tg.addTask {
                                let res: ConcordDelayResult? = try? await ConcordCoreSession.shared.call(
                                    method: "delay.test",
                                    paramsObject: ["proxy": nextMember, "url": nextURL, "timeout": timeout]
                                )
                                return (nextMember, res?.value ?? -1)
                            }
                        }
                    }
                }

                results.sort { ($0["proxy"] as? String ?? "") < ($1["proxy"] as? String ?? "") }
                return (Self.prettyJSON(["tested": results.count, "results": results]), false)

            case "concord_list_providers":
                let raw = try await ConcordCoreSession.shared.callRaw(method: "provider.list")
                return (Self.prettyData(raw), false)

            case "concord_update_provider":
                guard let providerName = (args["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !providerName.isEmpty else {
                    return ("Missing required 'name'", true)
                }
                try await ConcordCoreSession.shared.callVoid(method: "provider.update", paramsObject: ["name": providerName])
                return (Self.prettyJSON(["updated": providerName]), false)

            case "concord_get_traffic":
                let didReset = (args["reset"] as? Bool) == true
                if didReset {
                    try await ConcordCoreSession.shared.callVoid(method: "traffic.reset")
                }
                let snap = hostContext.snapshotProvider()
                return (Self.prettyJSON([
                    "upBytesPerSec": snap.traffic.up,
                    "downBytesPerSec": snap.traffic.down,
                    "totalUpBytes": didReset ? 0 : snap.traffic.totalUp,
                    "totalDownBytes": didReset ? 0 : snap.traffic.totalDown
                ]), false)

            case "concord_list_connections":
                let allConns = hostContext.allConnectionsProvider()
                let filter = ((args["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let limit = max(1, min(200, (args["limit"] as? Int) ?? 50))
                let matched = allConns.filter { $0.matchesSearchQuery(filter) }
                let encoded = try JSONEncoder().encode(Array(matched.prefix(limit)))
                return (Self.prettyData(encoded), false)

            case "concord_close_connections":
                let closeAll = (args["all"] as? Bool) ?? false
                var validIds: [UInt64] = []
                if let rawIds = args["ids"] as? [Any] {
                    for elem in rawIds {
                        guard let parsed = Self.parseStrictInteger(elem), parsed >= 0 else {
                            return ("Invalid connection ID in 'ids': expected non-negative integers", true)
                        }
                        validIds.append(UInt64(parsed))
                    }
                }
                if !closeAll && validIds.isEmpty {
                    return ("Specify 'all: true' or a non-empty 'ids' array of connection IDs", true)
                }
                var params: [String: Any] = ["all": closeAll]
                if !validIds.isEmpty {
                    params["ids"] = validIds
                }
                try await ConcordCoreSession.shared.callVoid(method: "connection.close", paramsObject: params)
                return (Self.prettyJSON(["closed": true, "all": closeAll, "count": validIds.count]), false)

            case "concord_list_rules":
                let raw = try await ConcordCoreSession.shared.callRaw(method: "rule.list")
                let query = ((args["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let limit = max(1, min(500, (args["limit"] as? Int) ?? 100))
                if let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                   let rules = obj["rules"] as? [[String: Any]] {
                    let filtered = rules.filter { r in
                        guard !query.isEmpty else { return true }
                        let line = "\(r["type"] ?? "") \(r["payload"] ?? "") \(r["target"] ?? "")"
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
                guard let rawDomain = args["name"] as? String else {
                    return ("Missing required 'name' (domain)", true)
                }
                var domain = rawDomain.trimmingCharacters(in: .whitespacesAndNewlines)
                if domain.contains("://"), let u = URL(string: domain), let h = u.host {
                    domain = h
                }
                guard !domain.isEmpty else {
                    return ("Missing required 'name' (domain)", true)
                }
                let recordType = ((args["type"] as? String) ?? (args["qtype"] as? String) ?? "A")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .uppercased()
                let raw = try await ConcordCoreSession.shared.callRaw(
                    method: "dns.query",
                    paramsObject: ["name": domain, "qtype": recordType]
                )
                return (Self.prettyData(raw), false)

            case "concord_flush_dns":
                try await ConcordCoreSession.shared.callVoid(method: "dns.clearCache")
                if (args["flushFakeIp"] as? Bool) ?? true {
                    try await ConcordCoreSession.shared.callVoid(method: "dns.flushFakeIp")
                }
                return (Self.prettyJSON(["clearedDnsCache": true]), false)

            case "concord_probe_outbound_ip":
                var targetProxy = (args["proxy"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if targetProxy.isEmpty {
                    targetProxy = await resolvePrimaryDiagnosticPolicy()
                }
                let raw = try await ConcordCoreSession.shared.callRaw(
                    method: "probe.outboundIp",
                    paramsObject: [
                        "proxy": targetProxy,
                        "urls": [
                            "https://api.ip.sb/geoip",
                            "https://ipinfo.io/json",
                            "https://1.1.1.1/cdn-cgi/trace"
                        ],
                        "timeout": 6000
                    ]
                )
                return (Self.prettyData(raw), false)

            case "concord_run_diagnostics":
                let snap = hostContext.snapshotProvider()
                let dnsStart = Date()
                let dnsRaw = try? await ConcordCoreSession.shared.callRaw(
                    method: "dns.query",
                    paramsObject: ["name": "www.apple.com", "qtype": "A"]
                )
                let dnsMs = Int(Date().timeIntervalSince(dnsStart) * 1000)
                let dnsObj = dnsRaw.flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [String: Any]()

                let primaryPolicy = await resolvePrimaryDiagnosticPolicy()
                let delayRes: ConcordDelayResult? = try? await ConcordCoreSession.shared.call(
                    method: "delay.test",
                    paramsObject: ["proxy": primaryPolicy, "url": "https://www.gstatic.com/generate_204", "timeout": 5000]
                )
                let ipRaw = try? await ConcordCoreSession.shared.callRaw(
                    method: "probe.outboundIp",
                    paramsObject: [
                        "proxy": primaryPolicy,
                        "urls": ["https://api.ip.sb/geoip", "https://1.1.1.1/cdn-cgi/trace"],
                        "timeout": 5000
                    ]
                )
                let ipObj = ipRaw.flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [String: Any]()

                return (Self.prettyJSON([
                    "memoryFootprintMB": snap.memoryFootprintMB,
                    "memoryLimitMB": snap.memoryLimitMB,
                    "uptimeSeconds": snap.uptimeSeconds,
                    "openConnections": snap.openConnectionCount,
                    "routingMode": hostContext.activeRoutingModeProvider(),
                    "dnsLookupMs": dnsMs,
                    "dnsResult": dnsObj,
                    "testedPolicy": primaryPolicy,
                    "policyLatencyMs": delayRes?.value ?? -1,
                    "outboundIp": ipObj,
                    "tailscaleState": snap.tailscaleBrief?.state ?? "disabled",
                    "tailscaleIPv4": snap.tailscaleBrief?.ipv4 as Any
                ]), false)

            case "concord_get_logs":
                if (args["clear"] as? Bool) == true {
                    hostContext.clearLogs()
                    return (Self.prettyJSON(["cleared": true]), false)
                }
                let snap = hostContext.snapshotProvider()
                let rawLevel = ((args["level"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let targetLevel = rawLevel == "warn" ? "warning" : rawLevel
                let query = ((args["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let limit = max(1, min(250, (args["limit"] as? Int) ?? 80))
                let logs = snap.recentLogs.filter { item in
                    let okLevel = targetLevel.isEmpty || item.normalizedLevel == targetLevel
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
                if let modName = (args["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !modName.isEmpty {
                    params["name"] = modName
                }
                try await ConcordCoreSession.shared.callVoid(method: "mitm.fetchModule", paramsObject: params)
                return (Self.prettyJSON([
                    "fetched": true,
                    "note": "Engine managed module resources refreshed. For pre-cached remote scripts managed by the Concord iOS app, use the Modules screen to sync external script URLs."
                ]), false)

            case "concord_mitm_run_script":
                guard let scriptName = (args["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !scriptName.isEmpty else {
                    return ("Missing required 'name' of cron/event/generic script", true)
                }
                let raw = try await ConcordCoreSession.shared.callRaw(
                    method: "mitm.runScript",
                    paramsObject: ["name": scriptName],
                    timeoutSeconds: 35
                )
                return (Self.prettyData(raw), false)

            case "concord_mitm_query_captures":
                let limit = max(1, min(64, (args["limit"] as? Int) ?? 30))
                var filter: [String: Any] = [:]
                if let text = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    filter["text"] = text
                }
                let raw = try await ConcordCoreSession.shared.callRaw(
                    method: "mitm.query",
                    paramsObject: ["filter": filter, "limit": limit]
                )
                return (Self.prettyData(raw), false)

            case "concord_mitm_get_exchange":
                guard let exId = Self.parseStrictInteger(args["id"]), exId >= 0 else {
                    return ("Missing or invalid non-negative integer 'id'", true)
                }
                let detailRaw = try await ConcordCoreSession.shared.callRaw(method: "mitm.exchange", paramsObject: ["id": exId])
                let reqBody: ConcordMitmBodyResult? = try? await ConcordCoreSession.shared.call(method: "mitm.body", paramsObject: ["id": exId, "response": false])
                let respBody: ConcordMitmBodyResult? = try? await ConcordCoreSession.shared.call(method: "mitm.body", paramsObject: ["id": exId, "response": true])
                let detailObj = (try? JSONSerialization.jsonObject(with: detailRaw)) ?? [String: Any]()
                return (Self.prettyJSON([
                    "exchange": detailObj,
                    "requestBodyPreview": reqBody?.result?.previewText as Any,
                    "responseBodyPreview": respBody?.result?.previewText as Any
                ]), false)

            case "concord_export_captures_har":
                let limit = max(1, min(30, (args["limit"] as? Int) ?? 15))
                var filter: [String: Any] = [:]
                if let q = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
                    filter["text"] = q
                }
                let ans: ConcordMitmQueryAnswer = try await ConcordCoreSession.shared.call(
                    method: "mitm.query",
                    paramsObject: ["filter": filter, "limit": limit]
                )

                var entries: [[String: Any]] = []
                let safeBudgetBytes = maxToolOutputBytes - 4096
                for ex in ans.exchanges {
                    let detailRes: ConcordMitmExchangeResult? = try? await ConcordCoreSession.shared.call(
                        method: "mitm.exchange",
                        paramsObject: ["id": ex.id]
                    )
                    let entry = ConcordHarBuilder.buildEntry(
                        summary: ex,
                        detail: detailRes?.result,
                        reqBody: nil,
                        respBody: nil,
                        includeBodies: false
                    )
                    var candidateEntries = entries
                    candidateEntries.append(entry)
                    let candidateDoc = ConcordHarBuilder.buildDocument(entries: candidateEntries, creatorName: "Concord iOS MCP")
                    let candidateStr = Self.prettyJSON(candidateDoc)
                    if candidateStr.utf8.count > safeBudgetBytes && !entries.isEmpty {
                        break
                    }
                    entries.append(entry)
                }

                let har = ConcordHarBuilder.buildDocument(entries: entries, creatorName: "Concord iOS MCP")
                return (Self.prettyJSON(har), false)

            case "concord_tailscale_status":
                let raw = try await ConcordCoreSession.shared.callRaw(
                    method: "mesh.status",
                    paramsObject: ["network": "tailscale"]
                )
                return (Self.prettyData(raw), false)

            case "concord_tailscale_ping":
                guard let addr = (args["addr"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !addr.isEmpty else {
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

    // MARK: - 29 Tool Schema Definitions (with MCP 2025-06-18 `title` & `annotations`)

    static let toolDefinitions: [[String: Any]] = [
        tool("concord_get_status", title: "Get Status", "Get overall tunnel status, physical memory footprint (against iOS 50 MB limit), traffic rates, active connection count, outbound mode, Tailscale IP, and MCP server info.", readOnly: true),
        tool("concord_get_core_stats", title: "Get Core Memory Stats", "Get Concord engine internal memory breakdown (rules, DNS cache, Fake-IP, connections, QuickJS slots, Tailscale Go heap).", props: [
            "view": ["type": "string", "enum": ["summary", "detail"], "description": "Memory stats detail level (default: detail)"]
        ], readOnly: true),
        tool("concord_release_memory", title: "Release Idle Memory", "Trigger lossless buffer pool and allocator page release inside the PacketTunnel extension.", readOnly: false, idempotent: true),
        tool("concord_get_warnings", title: "Get Warnings", "List structured configuration warnings reported by Concord for the active profile.", readOnly: true),
        tool("concord_get_outbound_mode", title: "Get Outbound Mode", "Read current general routing settings including outbound mode (rule / global / direct) and group selections.", readOnly: true),
        tool("concord_set_outbound_mode", title: "Set Outbound Mode", "Switch Concord outbound routing mode without restarting the tunnel.", props: [
            "mode": ["type": "string", "enum": ["rule", "global", "direct"], "description": "Target outbound routing mode"]
        ], required: ["mode"], readOnly: false, idempotent: true),
        tool("concord_list_proxy_groups", title: "List Policy Groups", "List all Clash/Mihomo policy groups, their active selection, candidate nodes, and latency history.", props: [
            "includeStates": ["type": "boolean", "description": "Include node delay history and alive flags (default: true)"]
        ], readOnly: true),
        tool("concord_select_proxy", title: "Select Group Policy", "Select an outbound node in a `select` or `smart` policy group.", props: [
            "group": ["type": "string", "description": "Policy group name"],
            "proxy": ["type": "string", "description": "Selected node name (empty string clears manual pin on smart group)"]
        ], required: ["group", "proxy"], readOnly: false, idempotent: true),
        tool("concord_test_proxy_delay", title: "Test Policy Delay", "Run a live URL latency test on a specific proxy node or policy group.", props: [
            "proxy": ["type": "string", "description": "Proxy node or group name"],
            "url": ["type": "string", "description": "Optional probe URL"],
            "timeoutMs": ["type": "integer", "description": "Timeout in milliseconds (500..15000, default: 5000)"]
        ], required: ["proxy"], readOnly: true, openWorld: true),
        tool("concord_test_group_delays", title: "Test Policy Group Delays", "Benchmark all policies in a specific policy group, or all visible policy groups when omitted, with bounded concurrency.", props: [
            "group": ["type": "string", "description": "Optional policy group name; omit to test all visible groups"],
            "timeoutMs": ["type": "integer", "description": "Timeout in milliseconds (500..15000, default: 5000)"]
        ], readOnly: true, openWorld: true),
        tool("concord_list_providers", title: "List External Providers", "List external proxy and rule providers configured in the active profile.", readOnly: true),
        tool("concord_update_provider", title: "Update External Provider", "Fetch and reload an external provider by name.", props: [
            "name": ["type": "string", "description": "Provider name"]
        ], required: ["name"], readOnly: false, openWorld: true),
        tool("concord_get_traffic", title: "Get Traffic", "Read current upload/download rates and cumulative byte counters, optionally resetting totals.", props: [
            "reset": ["type": "boolean", "description": "Reset cumulative traffic counters"]
        ], readOnly: false),
        tool("concord_list_connections", title: "List Active Connections", "List active TCP/UDP connections passing through the tunnel with matched rule and proxy chains.", props: [
            "query": ["type": "string", "description": "Optional substring filter on host, IP, rule, rulePayload, or chain"],
            "limit": ["type": "integer", "description": "Max items to return (1..200, default: 50)"]
        ], readOnly: true),
        tool("concord_close_connections", title: "Kill Connections", "Close specific active connections by ID or close all connections.", props: [
            "ids": ["type": "array", "items": ["type": "integer"], "description": "Connection IDs to terminate"],
            "all": ["type": "boolean", "description": "Set true to close every active connection"]
        ], readOnly: false, destructive: true),
        tool("concord_list_rules", title: "List Effective Rules", "List effective routing rules in matching order, including module-injected rules.", props: [
            "query": ["type": "string", "description": "Optional filter keyword on rule type, payload, or target policy"],
            "limit": ["type": "integer", "description": "Max rules to return (default: 100)"]
        ], readOnly: true),
        tool("concord_dns_query", title: "DNS Lookup", "Resolve a domain name through Concord's internal DNS engine.", props: [
            "name": ["type": "string", "description": "Domain name to resolve"],
            "type": ["type": "string", "description": "DNS record type (A, AAAA, HTTPS, SVCB, CNAME, TXT, MX, NS, SRV, PTR, SOA, CAA; default: A)"]
        ], required: ["name"], readOnly: true, openWorld: true),
        tool("concord_flush_dns", title: "Flush DNS Cache", "Clear Concord's DNS cache and optionally flush Fake-IP mappings.", props: [
            "flushFakeIp": ["type": "boolean", "description": "Also flush Fake-IP table (default: true)"]
        ], readOnly: false, idempotent: true),
        tool("concord_probe_outbound_ip", title: "Probe Outbound IP", "Probe the external public IPv4/IPv6 address, country, and ASN seen through an outbound policy.", props: [
            "proxy": ["type": "string", "description": "Optional policy/proxy name; defaults to active routing policy"]
        ], readOnly: true, openWorld: true),
        tool("concord_run_diagnostics", title: "Run Network Diagnostics", "Run an automated multi-step health check covering PacketTunnel memory, internal DNS latency, active policy latency, outbound IP, and Tailscale status.", readOnly: true, openWorld: true),
        tool("concord_get_logs", title: "Get Logs", "Read recent Concord engine logs buffered in PacketTunnel.", props: [
            "level": ["type": "string", "description": "Optional level filter (debug, info, warning, error)"],
            "query": ["type": "string", "description": "Optional substring filter"],
            "limit": ["type": "integer", "description": "Max log lines (default: 80)"],
            "clear": ["type": "boolean", "description": "Clear log buffer"]
        ], readOnly: false),
        tool("concord_mitm_status", title: "Get MitM & Module Status", "Inspect MITM Root CA certificate status and active Surge/Loon/QX/Stash module statuses.", readOnly: true),
        tool("concord_mitm_fetch_modules", title: "Fetch Module Scripts", "Re-download remote JavaScript resources managed by Concord's module runtime.", props: [
            "name": ["type": "string", "description": "Optional module engine key; omit to refresh all"]
        ], readOnly: false, openWorld: true),
        tool("concord_mitm_run_script", title: "Run Module Task Script", "Manually execute a Surge module cron, event, or generic/panel script (with $trigger='button') and return its output and console logs.", props: [
            "name": ["type": "string", "description": "Script name declared in [Script], e.g. '网络信息面板'"]
        ], required: ["name"], readOnly: false, openWorld: true),
        tool("concord_mitm_query_captures", title: "List Captured HTTP Requests", "Query recent HTTP/HTTPS exchanges captured by Concord MITM.", props: [
            "query": ["type": "string", "description": "Optional URL/host/method filter"],
            "limit": ["type": "integer", "description": "Max exchanges (1..64, default: 30)"]
        ], readOnly: true),
        tool("concord_mitm_get_exchange", title: "Get Captured HTTP Exchange", "Inspect full request/response headers, rewrite actions, and decoded body previews of a captured MITM exchange.", props: [
            "id": ["type": "integer", "description": "Exchange ID from concord_mitm_query_captures"]
        ], required: ["id"], readOnly: true),
        tool("concord_export_captures_har", title: "Export Captures as HAR", "Export captured HTTP/HTTPS exchanges in standard W3C HAR 1.2 JSON format.", props: [
            "query": ["type": "string", "description": "Optional URL/host filter"],
            "limit": ["type": "integer", "description": "Max entries to include (1..30, default: 15)"]
        ], readOnly: true),
        tool("concord_tailscale_status", title: "Get Tailscale Status", "Get Tailscale mesh status, this iPhone's Tailnet IPv4/IPv6, login URL state, and peer list.", readOnly: true),
        tool("concord_tailscale_ping", title: "Ping Tailscale Peer", "Ping a Tailnet peer IP over Tailscale to check direct vs DERP relay latency.", props: [
            "addr": ["type": "string", "description": "Peer Tailscale IP (e.g. 100.x.y.z)"],
            "timeoutMs": ["type": "integer", "description": "Timeout in milliseconds (default: 3000)"]
        ], required: ["addr"], readOnly: true, openWorld: true)
    ]

    private static func tool(
        _ name: String,
        title: String,
        _ description: String,
        props: [String: [String: Any]] = [:],
        required: [String] = [],
        readOnly: Bool = true,
        destructive: Bool = false,
        idempotent: Bool = false,
        openWorld: Bool = false
    ) -> [String: Any] {
        var schema: [String: Any] = [
            "type": "object",
            "properties": props,
            "additionalProperties": false
        ]
        if !required.isEmpty {
            schema["required"] = required
        }
        return [
            "name": name,
            "title": title,
            "description": description,
            "inputSchema": schema,
            "annotations": [
                "title": title,
                "readOnlyHint": readOnly,
                "destructiveHint": readOnly ? false : destructive,
                "idempotentHint": readOnly ? true : idempotent,
                "openWorldHint": openWorld
            ]
        ]
    }
}
