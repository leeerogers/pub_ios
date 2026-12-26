import Foundation

// MARK: - Local App Configuration Models

struct SubscriptionQuota: Codable, Equatable {
    var uploadBytes: Int64
    var downloadBytes: Int64
    var totalBytes: Int64
    var expireUnix: Int64?

    var usedBytes: Int64 { max(0, uploadBytes + downloadBytes) }
    var remainingBytes: Int64 { max(0, totalBytes - usedBytes) }
    var usageFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usedBytes) / Double(totalBytes)))
    }

    static func parse(headerValue: String) -> SubscriptionQuota? {
        var fields: [String: Int64] = [:]
        for part in headerValue.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, let val = Int64(kv[1]) {
                fields[kv[0].lowercased()] = val
            }
        }
        guard let total = fields["total"], total > 0 else { return nil }
        return SubscriptionQuota(
            uploadBytes: fields["upload"] ?? 0,
            downloadBytes: fields["download"] ?? 0,
            totalBytes: total,
            expireUnix: fields["expire"]
        )
    }
}

struct ConcordProfileItem: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var subscriptionURL: String?
    var yamlText: String
    var updatedAt: Date = Date()
    var quota: SubscriptionQuota?

    static let builtInDefault = ConcordProfileItem(
        name: "默认直连配置",
        subscriptionURL: nil,
        yamlText: """
        mode: rule
        log-level: info
        ipv6: false
        unified-delay: true
        tcp-concurrent: true
        dns:
          enable: true
          ipv6: false
          enhanced-mode: fake-ip
          fake-ip-range: 198.18.0.1/16
          default-nameserver:
            - 223.5.5.5
            - 119.29.29.29
          nameserver:
            - https://dns.alidns.com/dns-query
            - https://doh.pub/dns-query
        proxies: []
        proxy-groups:
          - name: Proxy
            type: select
            proxies:
              - DIRECT
        rules:
          - GEOIP,LAN,DIRECT,no-resolve
          - MATCH,Proxy
        """
    )
}

struct InstalledSurgeModule: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var subtitle: String = ""
    var author: String = ""
    var category: String = ""
    var format: String = "surge"
    var sourceURL: String?
    var rawText: String
    var enabled: Bool = true
    var arguments: [String: String] = [:]
    var declaredArguments: [ConcordModuleArgument] = []
    var ruleCount: Int = 0
    var scriptCount: Int = 0
    var rewriteCount: Int = 0
    var asksConsent: Bool = false
    var issueCount: Int = 0
    var updatedAt: Date = Date()

    /// Unique identifier passed to Concord's `mitm.modules[].name`.
    var engineKey: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = trimmed.isEmpty ? "module" : trimmed
        return "\(prefix)-\(id.uuidString.prefix(8).lowercased())"
    }
}

struct ManagedMitmSettings: Codable, Equatable {
    var overrideProfileMitm: Bool = true
    var enableMitm: Bool = false
    var decryptTLS: Bool = true
    var enableH2: Bool = true
    var skipServerCertVerify: Bool = false
    var enableCapture: Bool = false
    var hostnames: [String] = []
    var caFingerprint: String = ""
}

struct ManagedTailscaleSettings: Codable, Equatable {
    var overrideProfileMesh: Bool = true
    var enabled: Bool = false
    var hostname: String = "concord-iphone"
    var authKey: String = ""
    var controlURL: String = ""
    var acceptRoutes: Bool = true
    var ephemeral: Bool = false
    var exitNode: String = ""
    var exitNodeAllowLANAccess: Bool = true
    var dialerProxy: String = ""
    var extraInboundTCPPorts: [Int] = []
}

struct ManagedMcpSettings: Codable, Equatable {
    var enabled: Bool = true
    var port: UInt16 = 6171
    /// Mirrors Surge's `allow-peer-access`: exposes `/v1/mcp` beyond loopback (LAN & Tailscale `tailscaleInbound`).
    var allowPeerAccess: Bool = false
    /// Automatically forwards `port` over Concord's `tailscaleInbound.tcp` when both Tailscale and `allowPeerAccess` are active.
    var exposeToTailnet: Bool = true
    /// Optional Bearer / `X-Key` secret required by `/v1/mcp`.
    var apiKey: String = ""
}

struct TunnelNetworkOptions: Codable, Equatable {
    var routingMode: String = "rule" // rule, global, direct
    var mtu: Int = 1400
    var congestionController: String = "bbr" // bbr, cubic, reno
    var enableIPv6: Bool = false
    var delayTestURL: String = "https://www.gstatic.com/generate_204"
    var delayTestTimeoutMs: Int = 5000
}

// MARK: - Concord Core JSON-RPC 2.0 DTOs (matching schema/api.json)

struct ConcordWarning: Codable, Identifiable, Equatable {
    var id: String { "\(level)|\(path)|\(message)" }
    let level: String
    let code: String?
    let path: String
    let message: String
    let key: String?
}

struct ConcordConfigApplyResult: Codable {
    let warnings: [ConcordWarning]
    let digest: String?
}

struct ConcordValidateIssue: Codable, Identifiable, Equatable {
    var id: String { "\(severity ?? "error")|\(path ?? "")|\(message)" }
    let severity: String?
    let code: String?
    let path: String?
    let message: String
    let line: Int?
}

struct ConcordConfigValidateResult: Codable {
    let issues: [ConcordValidateIssue]
}

struct ConcordGroupInfo: Codable, Identifiable, Equatable {
    var id: String { name }
    let name: String
    let type: String
    let now: String?
    let all: [String]?
    let testUrl: String
    let fixed: String?
    let hidden: Bool
    let icon: String
}

struct ConcordNodeInfo: Codable, Identifiable, Equatable {
    var id: String { name }
    let name: String
    let type: String
    let provider: String?
}

struct ConcordProxyGroups: Codable, Equatable {
    let order: [String]
    let groups: [ConcordGroupInfo]
    let nodes: [ConcordNodeInfo]
}

struct ConcordDelayRecord: Codable, Equatable {
    let time: String?
    let delay: Int?
    let value: Int?

    var effectiveDelay: Int {
        value ?? delay ?? 0
    }
}

struct ConcordProxyState: Codable, Equatable {
    let name: String
    let udp: Bool
    let alive: Bool
    let history: [ConcordDelayRecord]
}

struct ConcordProxyStates: Codable, Equatable {
    let proxies: [ConcordProxyState]
}

struct ConcordDelayResult: Codable, Equatable {
    let name: String
    let url: String
    let value: Int
}

struct ConcordProviderSubscriptionInfo: Codable, Equatable {
    let upload: Int64?
    let download: Int64?
    let total: Int64?
    let expire: Int64?
}

struct ConcordProviderInfo: Codable, Identifiable, Equatable {
    var id: String { name }
    let name: String
    let type: String?
    let vehicleType: String?
    let count: Int?
    let updatedAt: String?
    let subscriptionInfo: ConcordProviderSubscriptionInfo?
}

struct ConcordProviderList: Codable, Equatable {
    let providers: [ConcordProviderInfo]
}

struct ConcordTrafficSample: Codable, Equatable {
    var up: Int64 = 0
    var down: Int64 = 0
    var totalUp: Int64 = 0
    var totalDown: Int64 = 0
}

struct ConcordConnectionItem: Codable, Identifiable, Equatable {
    let id: UInt64
    let start: String
    let network: String
    let sourceIp: String
    let sourcePort: UInt16
    let destinationIp: String?
    let destinationPort: UInt16
    let host: String?
    let sniffHost: String?
    let inboundType: String
    let chains: [String]
    let rule: String
    let rulePayload: String?
    var upload: Int64
    var download: Int64

    var displayTarget: String {
        let targetHost = (sniffHost?.isEmpty == false ? sniffHost : nil)
            ?? (host?.isEmpty == false ? host : nil)
            ?? destinationIp
            ?? "unknown"
        return "\(targetHost):\(destinationPort)"
    }
}

struct ConcordConnectionCounter: Codable {
    let id: UInt64
    let upload: Int64
    let download: Int64
}

struct ConcordConnectionDelta: Codable {
    let opened: [ConcordConnectionItem]?
    let closed: [UInt64]?
    let counters: [ConcordConnectionCounter]?
}

struct ConcordLogEntry: Codable, Identifiable, Equatable {
    var id: String { "\(time)-\(level)-\(text.prefix(48))" }
    let level: String
    let time: Int64
    let text: String
}

// MARK: - Tailscale / Mesh DTOs (matching schema/api.json)

struct ConcordMeshLogin: Codable, Equatable {
    let state: String // idle, fetching, ready, failed
    let url: String?
    let error: String?
}

struct ConcordMeshPeer: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let dnsName: String
    let addrs: [String]
    let os: String
    let online: Bool
    let exitOption: Bool
    let lastSeen: Int64
    let keyExpiry: Int64
    let routes: [String]
    let rx: UInt64
    let tx: UInt64

    var primaryIPv4: String? {
        addrs.first { !$0.contains(":") } ?? addrs.first
    }
}

struct ConcordMeshStatus: Codable, Equatable {
    let network: String
    let state: String // running, stopped, starting, needsLogin, needsApproval, failed
    let login: ConcordMeshLogin
    let error: String?
    let name: String
    let own: ConcordMeshPeer?
    let exitNode: String
    let peers: [ConcordMeshPeer]
}

struct ConcordMeshPingResult: Codable, Equatable {
    let latencyUs: UInt64
    let path: String // direct, relay, peer
    let via: String

    var latencyMsString: String {
        String(format: "%.1f ms", Double(latencyUs) / 1000.0)
    }
}

struct TailscaleRuntimeBrief: Codable, Equatable {
    var state: String
    var tailnetName: String
    var ipv4: String?
    var onlinePeers: Int
    var totalPeers: Int
    var loginURL: String?
    var error: String?
}

// MARK: - MITM & Surge Module DTOs

struct ConcordMitmCertificateInfo: Codable, Equatable {
    let pem: String
    let fingerprint: String
    let subject: String
    let notBefore: String
    let notAfter: String

    enum CodingKeys: String, CodingKey {
        case pem
        case fingerprint
        case subject
        case notBefore = "not-before"
        case notAfter = "not-after"
    }
}

struct ConcordMitmCertificateResponse: Codable {
    let certificate: ConcordMitmCertificateInfo?
}

struct ConcordModuleMeta: Codable, Equatable {
    let name: String?
    let desc: String?
    let author: String?
    let icon: String?
    let homepage: String?
    let category: String?
    let system: String?
    let requirement: String?
    let argumentsDesc: String?
}

struct ConcordModuleArgument: Codable, Identifiable, Equatable {
    var id: String { name }
    let name: String
    let number: Bool
    let defaultValue: String
    let label: String?
    let desc: String?
    let line: UInt32

    enum CodingKeys: String, CodingKey {
        case name
        case number
        case defaultValue = "default"
        case label
        case desc
        case line
    }
}

struct ConcordMitmIssue: Codable, Identifiable, Equatable {
    var id: String { "\(index ?? 0)-\(message ?? detail ?? "issue")" }
    let index: Int?
    let text: String?
    let message: String?
    let detail: String?
    let kind: String?
}

struct ConcordMitmLineEntry: Codable, Equatable {
    let index: Int?
    let text: String?
}

struct ConcordMitmModuleView: Codable {
    let format: String
    let meta: ConcordModuleMeta
    let arguments: [ConcordModuleArgument]
    let declaredScripts: [UInt32]
    let asksConsent: Bool
    let issues: [String: [ConcordMitmIssue]]
    let views: [String: [ConcordMitmLineEntry]]
    let rules: [AnyCodableValue]
    let ruleSets: [AnyCodableValue]
}

struct ConcordMitmRefusedRule: Codable, Identifiable, Equatable {
    var id: String { "\(line)-\(detail)" }
    let line: UInt32
    let detail: String
}

struct ConcordMitmModuleStatus: Codable, Identifiable, Equatable {
    var id: String { name }
    let name: String
    let enabled: Bool
    let inForce: Bool
    let refusedRules: [ConcordMitmRefusedRule]
}

struct ConcordMitmModuleStatusList: Codable, Equatable {
    let modules: [ConcordMitmModuleStatus]
}

struct ConcordMitmExchangeSummary: Codable, Identifiable, Equatable {
    let id: Int64
    let start: String
    let pending: Bool?
    let duration: Int64
    let method: String
    let url: String
    let status: Int
    let requestSize: Int64
    let responseSize: Int64
    let error: String?
    let host: String
    let path: String
    let contentType: String?
    let rewritten: Bool?
    let actionKinds: [String]?

    enum CodingKeys: String, CodingKey {
        case id, start, pending, duration, method, url, status, error, host, path, rewritten
        case requestSize = "request-size"
        case responseSize = "response-size"
        case contentType = "content-type"
        case actionKinds = "action-kinds"
    }
}

struct ConcordMitmQueryAnswer: Codable, Equatable {
    let capturing: Bool
    let version: UInt64
    let held: Int
    let matched: Int
    let exchanges: [ConcordMitmExchangeSummary]
}

struct ConcordMitmExchangeDetail: Codable, Equatable {
    let id: Int64
    let start: String
    let pending: Bool?
    let duration: Int64
    let method: String
    let url: String
    let status: Int
    let requestSize: Int64
    let responseSize: Int64
    let error: String?
    let host: String
    let path: String
    let proto: String
    let ttfb: Int64
    let rewritten: Bool?
    let originalUrl: String?
    let requestHeader: [String: [String]]
    let responseHeader: [String: [String]]?
    let actionKinds: [String]?

    enum CodingKeys: String, CodingKey {
        case id, start, pending, duration, method, url, status, error, host, path, proto, ttfb, rewritten
        case requestSize = "request-size"
        case responseSize = "response-size"
        case originalUrl = "original-url"
        case requestHeader = "request-header"
        case responseHeader = "response-header"
        case actionKinds = "action-kinds"
    }
}

struct ConcordMitmExchangeResult: Codable {
    let result: ConcordMitmExchangeDetail?
}

struct ConcordMitmBody: Codable, Equatable {
    let data: String // Base64
    let truncated: Bool?
    let encoding: String?

    var previewText: String {
        guard let raw = Data(base64Encoded: data) else { return "<无法解码 Base64>" }
        if raw.isEmpty { return "<空内容>" }
        if let text = String(data: raw.prefix(65536), encoding: .utf8) {
            return text
        }
        return "<二进制内容 · \(raw.count) 字节>"
    }
}

struct ConcordMitmBodyResult: Codable {
    let result: ConcordMitmBody?
}

struct ConcordOutboundIpResult: Codable, Equatable {
    let ipv4: String?
    let ipv6: String?
    let country: String?
    let asn: String?
    let org: String?
}

struct AnyCodableValue: Codable, Equatable {
    init() {}
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { return }
        if (try? container.decode(Bool.self)) != nil { return }
        if (try? container.decode(Int64.self)) != nil { return }
        if (try? container.decode(Double.self)) != nil { return }
        if (try? container.decode(String.self)) != nil { return }
        if (try? container.decode([AnyCodableValue].self)) != nil { return }
        if (try? container.decode([String: AnyCodableValue].self)) != nil { return }
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encodeNil()
    }
}
