import Foundation

// MARK: - Surge 6 Style UI & Home Preferences

enum StartSwitchStyle: String, Codable, CaseIterable, Identifiable {
    case collapsesWhenRunning = "collapses"
    case alwaysExpanded = "expanded"
    case alwaysCollapsed = "collapsed"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .collapsesWhenRunning: return "运行后收起为紧凑断开卡片"
        case .alwaysExpanded: return "始终展开滑动开关"
        case .alwaysCollapsed: return "始终收起为顶部胶囊"
        }
    }
}

enum AppAppearanceMode: String, Codable, CaseIterable, Identifiable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "始终浅色"
        case .dark: return "始终深色"
        }
    }
}

enum PolicyDisplayMode: String, Codable, CaseIterable, Identifiable {
    case compactCards = "compact"
    case fullCards = "full"
    case list = "list"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .compactCards: return "双列卡片"
        case .fullCards: return "大尺寸卡片"
        case .list: return "列表视图"
        }
    }

    var iconName: String {
        switch self {
        case .compactCards: return "square.grid.2x2"
        case .fullCards: return "rectangle.stack"
        case .list: return "list.bullet"
        }
    }
}

enum DashboardCardKind: String, Codable, CaseIterable, Identifiable {
    case activity = "activity"
    case outboundPath = "outbound_path"
    case policyLatency = "policy_latency"
    case meshAndMcp = "mesh_mcp"
    case trafficUsage = "traffic_usage"
    case events = "events"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .activity: return "实时速率与扩展内存"
        case .outboundPath: return "出站模式与延迟链路"
        case .policyLatency: return "策略延迟排行"
        case .meshAndMcp: return "Tailscale 组网与 MCP"
        case .trafficUsage: return "流量分流与套餐余量"
        case .events: return "事件与配置告警"
        }
    }

    var iconName: String {
        switch self {
        case .activity: return "bolt.fill"
        case .outboundPath: return "point.3.connected.trianglepath.dotted"
        case .policyLatency: return "speedometer"
        case .meshAndMcp: return "network"
        case .trafficUsage: return "chart.bar.fill"
        case .events: return "bell.fill"
        }
    }
}

enum NodeFlagHelper {
    private static let rules: [(keywords: [String], badge: String)] = [
        (["direct", "直连"], "🟢"),
        (["reject", "drop", "拦截", "拒绝"], "⛔"),
        (["hk", "hong kong", "hongkong", "香港", "沪港", "深港", "广港", "hkt", "hkg"], "🇭🇰"),
        (["tw", "taiwan", "taipei", "台湾", "台北", "新北", "彰化", "hinet", "tpe"], "🇹🇼"),
        (["jp", "japan", "tokyo", "osaka", "日本", "东京", "大阪", "nrt", "kix"], "🇯🇵"),
        (["sg", "singapore", "新加坡", "狮城", "sin"], "🇸🇬"),
        (["us", "usa", "united states", "america", "美国", "洛杉矶", "圣何塞", "西雅图", "硅谷", "lax", "sjc"], "🇺🇸"),
        (["kr", "korea", "seoul", "韩国", "首尔", "春川", "icn"], "🇰🇷"),
        (["de", "germany", "frankfurt", "德国", "法兰克福", "fra"], "🇩🇪"),
        (["uk", "gb", "britain", "london", "英国", "伦敦", "lhr"], "🇬🇧"),
        (["nl", "netherlands", "amsterdam", "荷兰", "阿姆斯特丹", "ams"], "🇳🇱"),
        (["fr", "france", "paris", "法国", "巴黎"], "🇫🇷"),
        (["au", "australia", "sydney", "澳大利亚", "澳洲", "悉尼"], "🇦🇺"),
        (["ca", "canada", "toronto", "加拿大", "多伦多", "温哥华"], "🇨🇦"),
        (["in", "india", "mumbai", "印度", "孟买"], "🇮🇳"),
        (["tr", "turkey", "土耳其", "伊斯坦布尔"], "🇹🇷"),
        (["ru", "russia", "moscow", "俄罗斯", "莫斯科"], "🇷🇺"),
        (["is", "iceland", "冰岛", "雷克雅未克"], "🇮🇸"),
        (["tailscale", "tsnet"], "🕸️")
    ]

    static func badge(for name: String) -> String {
        let lower = name.lowercased()
        // If the node name already starts with a regional flag emoji, avoid duplicating it.
        if let firstScalar = name.unicodeScalars.first,
           (0x1F1E6...0x1F1FF).contains(firstScalar.value) {
            return ""
        }
        for entry in rules where entry.keywords.contains(where: { lower.contains($0) }) {
            return entry.badge
        }
        return "🌐"
    }
}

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
    /// Locally cached UTF-8 contents of remote `script-path` / `jq-path` URLs referenced by this module.
    /// Optional for seamless backwards-compatible JSON decoding from earlier state bundles.
    var cachedScripts: [String: String]? = nil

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
    var hideAppleRequests: Bool = true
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

struct HomeAppearanceSettings: Codable, Equatable {
    var switchStyle: StartSwitchStyle = .collapsesWhenRunning
    var appearanceMode: AppAppearanceMode = .system
    var policyDisplayMode: PolicyDisplayMode = .compactCards
    var hiddenCards: [DashboardCardKind] = []

    var visibleCards: [DashboardCardKind] {
        DashboardCardKind.allCases.filter { !hiddenCards.contains($0) }
    }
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

    var displayHost: String {
        (sniffHost?.isEmpty == false ? sniffHost : nil)
            ?? (host?.isEmpty == false ? host : nil)
            ?? destinationIp
            ?? "unknown"
    }

    var displayTarget: String {
        "\(displayHost):\(destinationPort)"
    }

    var isAppleDomain: Bool {
        let h = displayHost.lowercased()
        return h.hasSuffix(".apple.com") || h == "apple.com"
            || h.hasSuffix(".icloud.com") || h == "icloud.com"
            || h.hasSuffix(".mzstatic.com")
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

// MARK: - Rules, DNS Query, Outbound IP Probe & Core Stats DTOs

struct ConcordRuleEntry: Codable, Identifiable, Equatable {
    var id: String { "\(type)|\(payload)|\(target)" }
    let type: String
    let payload: String
    let target: String
}

struct ConcordRuleList: Codable, Equatable {
    let rules: [ConcordRuleEntry]
}

struct ConcordDnsRecord: Codable, Identifiable, Equatable {
    var id: String { "\(name)|\(rtype)|\(data)" }
    let name: String
    let rtype: UInt16
    let ttl: UInt32
    let data: String

    var recordTypeName: String {
        switch rtype {
        case 1: return "A"
        case 5: return "CNAME"
        case 16: return "TXT"
        case 28: return "AAAA"
        case 65: return "HTTPS"
        default: return "TYPE\(rtype)"
        }
    }
}

struct ConcordDnsQueryResult: Codable, Equatable {
    let rcode: UInt16
    let truncated: Bool
    let authenticData: Bool
    let answers: [ConcordDnsRecord]
    let authorities: [ConcordDnsRecord]
}

struct ConcordOutboundIpRaw: Codable, Equatable {
    let url: String
    let body: String
    let delay: Int64
    let chains: [String]
    let error: String?
}

struct ConcordOutboundIpSummary: Equatable {
    var ip: String
    var country: String?
    var org: String?
    var delayMs: Int64
    var chains: [String]
    var error: String?

    static func parse(from raw: ConcordOutboundIpRaw) -> ConcordOutboundIpSummary {
        if let err = raw.error, !err.isEmpty {
            return ConcordOutboundIpSummary(ip: "探测失败", country: nil, org: nil, delayMs: raw.delay, chains: raw.chains, error: err)
        }
        let trimmed = raw.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let ip = (obj["ip"] as? String) ?? (obj["query"] as? String) ?? trimmed
            let country = (obj["country"] as? String) ?? (obj["country_code"] as? String)
            var orgParts: [String] = []
            if let asn = obj["asn"] {
                let s = String(describing: asn)
                orgParts.append(s.uppercased().hasPrefix("AS") ? s : "AS\(s)")
            }
            if let orgName = (obj["organization"] as? String) ?? (obj["org"] as? String) ?? (obj["isp"] as? String), !orgName.isEmpty {
                orgParts.append(orgName)
            }
            let org = orgParts.isEmpty ? nil : orgParts.joined(separator: " ")
            return ConcordOutboundIpSummary(ip: ip, country: country, org: org, delayMs: raw.delay, chains: raw.chains, error: nil)
        }
        // Fallback for Cloudflare /cdn-cgi/trace key=value format
        var kv: [String: String] = [:]
        for line in trimmed.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                kv[String(parts[0])] = String(parts[1])
            }
        }
        if let cfIP = kv["ip"] {
            return ConcordOutboundIpSummary(
                ip: cfIP,
                country: kv["loc"],
                org: kv["colo"].map { "Cloudflare \($0)" },
                delayMs: raw.delay,
                chains: raw.chains,
                error: nil
            )
        }
        let fallbackIP = String(trimmed.prefix(64))
        return ConcordOutboundIpSummary(ip: fallbackIP.isEmpty ? "未知" : fallbackIP, country: nil, org: nil, delayMs: raw.delay, chains: raw.chains, error: nil)
    }
}

struct ConcordCoreStatsBreakdown: Equatable {
    var rssBytes: UInt64 = 0
    var physicalFootprintBytes: UInt64 = 0
    var ruleCount: Int = 0
    var ruleTableBytes: UInt64 = 0
    var dnsCacheEntries: Int = 0
    var dnsCacheBytes: UInt64 = 0
    var openTCP: Int = 0
    var udpFlows: Int = 0
    var quickJsBytes: UInt64 = 0
    var tailscaleGoBytes: UInt64 = 0
    var sharedIdleBytes: UInt64 = 0
    var rawPrettyJSON: String = "{}"

    static func parse(from data: Data) -> ConcordCoreStatsBreakdown {
        var out = ConcordCoreStatsBreakdown()
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return out
        }
        if let pretty = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: pretty, encoding: .utf8) {
            out.rawPrettyJSON = str
        }
        out.rssBytes = (root["rss"] as? NSNumber)?.uint64Value ?? 0
        out.sharedIdleBytes = (root["sharedIdleBytes"] as? NSNumber)?.uint64Value ?? 0
        if let proc = root["process"] as? [String: Any] {
            out.physicalFootprintBytes = (proc["physicalFootprintBytes"] as? NSNumber)?.uint64Value ?? 0
        }
        if let rules = root["rules"] as? [String: Any] {
            out.ruleCount = (rules["mainCount"] as? NSNumber)?.intValue ?? 0
            out.ruleTableBytes = (rules["mainTableBytes"] as? NSNumber)?.uint64Value ?? 0
        }
        if let dns = root["dns"] as? [String: Any] {
            out.dnsCacheEntries = (dns["cacheEntries"] as? NSNumber)?.intValue ?? 0
            out.dnsCacheBytes = (dns["cacheStorageEstimatedBytes"] as? NSNumber)?.uint64Value ?? 0
        }
        if let conns = root["connections"] as? [String: Any] {
            out.openTCP = (conns["open"] as? NSNumber)?.intValue ?? 0
            out.udpFlows = (conns["udpFlows"] as? NSNumber)?.intValue ?? 0
        }
        if let scripts = root["scripts"] as? [String: Any],
           let qjs = scripts["quickJsBytes"] as? [String: Any] {
            out.quickJsBytes = (qjs["used"] as? NSNumber)?.uint64Value ?? 0
        }
        if let ts = root["tailscale"] as? [String: Any] {
            out.tailscaleGoBytes = (ts["goBytes"] as? NSNumber)?.uint64Value ?? 0
        }
        return out
    }
}

struct DiagnosticStepResult: Identifiable, Equatable {
    enum State: Equatable {
        case running
        case ok
        case warning
        case failed
    }
    let id: String
    var title: String
    var detail: String
    var latencyText: String?
    var state: State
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

struct ConcordMitmScriptOutput: Codable, Equatable {
    let logs: [String]
    let result: String
    let error: String
}

struct ConcordMitmScriptRunResponse: Codable, Equatable {
    let result: ConcordMitmScriptOutput
}

struct SurgePanelRuntimeState: Equatable {
    var title: String
    var content: String
    var style: String // good, info, alert, error
    var logs: [String]
    var error: String?
    var updatedAt: Date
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

    var isAppleDomain: Bool {
        let h = host.lowercased()
        return h.hasSuffix(".apple.com") || h == "apple.com"
            || h.hasSuffix(".icloud.com") || h == "icloud.com"
            || h.hasSuffix(".mzstatic.com")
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

    var decodedData: Data? {
        Data(base64Encoded: data)
    }

    var previewText: String {
        guard let raw = decodedData else { return "<无法解码 Base64>" }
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
