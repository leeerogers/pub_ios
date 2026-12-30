import CryptoKit
import Darwin
import Foundation

// MARK: - App Version Single Source of Truth

enum ConcordAppInfo {
    static let version = "1.2.6"
}

// MARK: - Home & Appearance Preferences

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
        case .outboundPath: return "point.3.filled.connected.trianglepath.dotted"
        case .policyLatency: return "speedometer"
        case .meshAndMcp: return "network"
        case .trafficUsage: return "chart.bar.fill"
        case .events: return "bell.fill"
        }
    }
}

enum NodeFlagHelper {
    /// Phrase / CJK keywords matched via substring (`contains`) — ordered so specific names win before short codes.
    private static let substringRules: [(keywords: [String], badge: String)] = [
        (["direct", "直连"], "🟢"),
        (["reject", "drop", "拦截", "拒绝"], "⛔"),
        (["tailscale", "tsnet"], "🕸️"),
        (["hong kong", "hongkong", "香港", "沪港", "深港", "广港"], "🇭🇰"),
        (["taiwan", "taipei", "台湾", "台北", "新北", "彰化", "hinet"], "🇹🇼"),
        (["japan", "tokyo", "osaka", "日本", "东京", "大阪"], "🇯🇵"),
        (["singapore", "新加坡", "狮城"], "🇸🇬"),
        (["australia", "sydney", "melbourne", "澳大利亚", "澳洲", "悉尼"], "🇦🇺"),
        (["russia", "moscow", "俄罗斯", "莫斯科"], "🇷🇺"),
        (["united states", "america", "美国", "洛杉矶", "圣何塞", "西雅图", "硅谷"], "🇺🇸"),
        (["korea", "seoul", "韩国", "首尔", "春川"], "🇰🇷"),
        (["germany", "frankfurt", "德国", "法兰克福"], "🇩🇪"),
        (["britain", "united kingdom", "london", "英国", "伦敦"], "🇬🇧"),
        (["netherlands", "amsterdam", "荷兰", "阿姆斯特丹"], "🇳🇱"),
        (["france", "paris", "法国", "巴黎"], "🇫🇷"),
        (["canada", "toronto", "vancouver", "加拿大", "多伦多", "温哥华"], "🇨🇦"),
        (["india", "mumbai", "印度", "孟买"], "🇮🇳"),
        (["turkey", "istanbul", "土耳其", "伊斯坦布尔"], "🇹🇷"),
        (["iceland", "reykjavik", "冰岛", "雷克雅未克"], "🇮🇸")
    ]

    /// Short 2–3 letter ASCII ISO/airport codes matched strictly on non-ASCII-letter token boundaries
    /// (prevents false positives like "Australia" -> US, "Node" -> DE, "Network" -> TW, "Online" -> NL).
    private static let tokenRules: [(tokens: Set<String>, badge: String)] = [
        (["hk", "hkg", "hkt"], "🇭🇰"),
        (["tw", "tpe"], "🇹🇼"),
        (["jp", "nrt", "kix", "tyo"], "🇯🇵"),
        (["sg", "sin", "sgp"], "🇸🇬"),
        (["us", "usa", "lax", "sjc", "sea", "ord", "ewr"], "🇺🇸"),
        (["kr", "kor", "icn"], "🇰🇷"),
        (["de", "deu", "fra"], "🇩🇪"),
        (["uk", "gb", "gbr", "lhr"], "🇬🇧"),
        (["nl", "nld", "ams"], "🇳🇱"),
        (["fr", "fra_cdg", "cdg"], "🇫🇷"),
        (["au", "aus", "syd"], "🇦🇺"),
        (["ca", "can", "yyz", "yvr"], "🇨🇦"),
        (["in", "ind", "bom"], "🇮🇳"),
        (["tr", "tur", "ist"], "🇹🇷"),
        (["ru", "rus", "svo"], "🇷🇺"),
        (["is", "isl", "kef"], "🇮🇸")
    ]

    static func badge(for name: String) -> String {
        if let firstScalar = name.unicodeScalars.first,
           (0x1F1E6...0x1F1FF).contains(firstScalar.value) {
            return ""
        }
        let lower = name.lowercased()
        for entry in substringRules where entry.keywords.contains(where: { lower.contains($0) }) {
            return entry.badge
        }
        let asciiTokens = Set(
            lower.unicodeScalars
                .split(whereSeparator: { !(($0.value >= 97 && $0.value <= 122)) })
                .map { String(String.UnicodeScalarView($0)) }
        )
        for entry in tokenRules where !entry.tokens.isDisjoint(with: asciiTokens) {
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

    var usedBytes: Int64 {
        let u = max(0, uploadBytes)
        let d = max(0, downloadBytes)
        let (sum, overflow) = u.addingReportingOverflow(d)
        return overflow ? Int64.max : sum
    }

    var remainingBytes: Int64 {
        let total = max(0, totalBytes)
        let used = usedBytes
        return total > used ? (total - used) : 0
    }

    var usageFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usedBytes) / Double(totalBytes)))
    }

    static func parse(headerValue: String) -> SubscriptionQuota? {
        var fields: [String: Int64] = [:]
        for part in headerValue.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2 else { continue }
            let key = kv[0].lowercased()
            let rawVal = kv[1]
            if let v = Int64(rawVal) {
                fields[key] = max(0, v)
            } else if let uv = UInt64(rawVal) {
                fields[key] = uv > UInt64(Int64.max) ? Int64.max : Int64(uv)
            } else if let dv = Double(rawVal), dv.isFinite, dv >= 0 {
                fields[key] = dv >= Double(Int64.max) ? Int64.max : Int64(dv)
            }
        }
        guard let total = fields["total"], total > 0 else { return nil }
        let rawExpire = fields["expire"]
        let normalizedExpire = (rawExpire != nil && rawExpire! > 0) ? rawExpire : nil
        return SubscriptionQuota(
            uploadBytes: fields["upload"] ?? 0,
            downloadBytes: fields["download"] ?? 0,
            totalBytes: total,
            expireUnix: normalizedExpire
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
    /// Per-profile policy group node selections (optional for seamless upgrade from earlier builds).
    var selections: [String: String]? = nil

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
    /// Locally cached UTF-8 contents of remote `script-path` / `jq-path` / `map-local` URLs referenced by this module.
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
    /// Exposes `/v1/mcp` beyond loopback (LAN & Tailscale `tailscaleInbound`); requires non-empty `apiKey`.
    var allowPeerAccess: Bool = false
    /// Automatically forwards `port` over Concord's `tailscaleInbound.tcp` when both Tailscale and `allowPeerAccess` are active.
    var exposeToTailnet: Bool = true
    /// Optional Bearer / `X-Key` secret required by `/v1/mcp` (mandatory when `allowPeerAccess` is enabled or `Origin` header is present).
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

// MARK: - Concord Core JSON-RPC 2.0 DTOs (verified against upstream schema/api.json)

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
    var id: String { "\(path ?? ""):\(line ?? 0):\(column ?? 0)|\(message)" }
    let path: String?
    let line: Int?
    let column: Int?
    let message: String
    let severity: String?
    let code: String?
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

/// Matches upstream `crates/proto/src/types/proxy.rs` `DelayRecord { time: i64, delay: u16 }`.
struct ConcordDelayRecord: Codable, Equatable {
    let time: Int64
    let delay: Int

    var effectiveDelay: Int { delay }

    enum CodingKeys: String, CodingKey {
        case time, delay, value
    }

    init(time: Int64 = 0, delay: Int) {
        self.time = time
        self.delay = delay
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let tInt = try? c.decode(Int64.self, forKey: .time) {
            time = tInt
        } else if let tStr = try? c.decode(String.self, forKey: .time), let parsed = Int64(tStr) {
            time = parsed
        } else {
            time = 0
        }
        if let d = try? c.decode(Int.self, forKey: .delay) {
            delay = d
        } else if let v = try? c.decode(Int.self, forKey: .value) {
            delay = v
        } else {
            delay = 0
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(time, forKey: .time)
        try c.encode(delay, forKey: .delay)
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

/// Matches upstream `crates/proto/src/types/proxy.rs` `ProviderInfo` (`updatedAt: Option<i64>`).
struct ConcordProviderInfo: Codable, Identifiable, Equatable {
    var id: String { "\(type ?? "proxy")|\(name)" }
    let name: String
    let type: String?
    let vehicleType: String?
    let count: Int?
    let updatedAt: Int64?
    let subscriptionInfo: ConcordProviderSubscriptionInfo?

    var isRuleProvider: Bool {
        type?.lowercased() == "rule"
    }

    var itemUnitLabel: String {
        isRuleProvider ? "条规则" : "个节点"
    }

    enum CodingKeys: String, CodingKey {
        case name, type, vehicleType, count, updatedAt, subscriptionInfo
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        type = try c.decodeIfPresent(String.self, forKey: .type)
        vehicleType = try c.decodeIfPresent(String.self, forKey: .vehicleType)
        count = try c.decodeIfPresent(Int.self, forKey: .count)
        if let ts = try? c.decodeIfPresent(Int64.self, forKey: .updatedAt) {
            updatedAt = ts
        } else if let tsStr = try? c.decodeIfPresent(String.self, forKey: .updatedAt) {
            updatedAt = Int64(tsStr)
        } else {
            updatedAt = nil
        }
        subscriptionInfo = try c.decodeIfPresent(ConcordProviderSubscriptionInfo.self, forKey: .subscriptionInfo)
    }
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

/// Matches upstream `crates/proto/src/types/live.rs` `ConnectionInfo` (`start: i64` Unix ms).
struct ConcordConnectionItem: Codable, Identifiable, Equatable {
    let id: UInt64
    let start: Int64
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

    enum CodingKeys: String, CodingKey {
        case id, start, network, sourceIp, sourcePort, destinationIp, destinationPort
        case host, sniffHost, inboundType, chains, rule, rulePayload, upload, download
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UInt64.self, forKey: .id)
        if let sInt = try? c.decode(Int64.self, forKey: .start) {
            start = sInt
        } else if let sStr = try? c.decode(String.self, forKey: .start), let parsed = Int64(sStr) {
            start = parsed
        } else {
            start = 0
        }
        network = (try? c.decode(String.self, forKey: .network)) ?? "tcp"
        sourceIp = (try? c.decode(String.self, forKey: .sourceIp)) ?? ""
        sourcePort = (try? c.decode(UInt16.self, forKey: .sourcePort)) ?? 0
        destinationIp = try c.decodeIfPresent(String.self, forKey: .destinationIp)
        destinationPort = (try? c.decode(UInt16.self, forKey: .destinationPort)) ?? 0
        host = try c.decodeIfPresent(String.self, forKey: .host)
        sniffHost = try c.decodeIfPresent(String.self, forKey: .sniffHost)
        inboundType = (try? c.decode(String.self, forKey: .inboundType)) ?? ""
        chains = (try? c.decode([String].self, forKey: .chains)) ?? []
        rule = (try? c.decode(String.self, forKey: .rule)) ?? ""
        rulePayload = try c.decodeIfPresent(String.self, forKey: .rulePayload)
        upload = (try? c.decode(Int64.self, forKey: .upload)) ?? 0
        download = (try? c.decode(Int64.self, forKey: .download)) ?? 0
    }

    var displayHost: String {
        (sniffHost?.isEmpty == false ? sniffHost : nil)
            ?? (host?.isEmpty == false ? host : nil)
            ?? destinationIp
            ?? "unknown"
    }

    var displayTarget: String {
        let h = displayHost
        if h.contains(":") && !h.hasPrefix("[") {
            return "[\(h)]:\(destinationPort)"
        }
        return "\(h):\(destinationPort)"
    }

    func matchesSearchQuery(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return displayTarget.localizedCaseInsensitiveContains(query)
            || (destinationIp?.localizedCaseInsensitiveContains(query) ?? false)
            || sourceIp.localizedCaseInsensitiveContains(query)
            || rule.localizedCaseInsensitiveContains(query)
            || (rulePayload?.localizedCaseInsensitiveContains(query) ?? false)
            || network.localizedCaseInsensitiveContains(query)
            || chains.joined(separator: " ").localizedCaseInsensitiveContains(query)
    }

    var isAppleDomain: Bool {
        let h = displayHost.lowercased()
        return h.hasSuffix(".apple.com") || h == "apple.com"
            || h.hasSuffix(".icloud.com") || h == "icloud.com"
            || h.hasSuffix(".mzstatic.com")
    }
}

private struct LossyDecodableElement<Element: Decodable>: Decodable {
    let value: Element?
    init(from decoder: Decoder) throws {
        value = try? Element(from: decoder)
    }
}

/// Initial `snapshot` returned by `connection.watch` (`ConnectionSnapshot { connections: Vec<ConnectionInfo> }`).
struct ConcordConnectionSnapshot: Decodable {
    let connections: [ConcordConnectionItem]

    enum CodingKeys: String, CodingKey {
        case connections
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let lossy = (try? c.decode([LossyDecodableElement<ConcordConnectionItem>].self, forKey: .connections)) ?? []
        connections = lossy.compactMap(\.value)
    }
}

struct ConcordConnectionCounter: Codable {
    let id: UInt64
    let upload: Int64
    let download: Int64
}

/// Stream event delta from `connection.watch` — decodes `opened` lossily so a malformed item never drops `closed` IDs!
struct ConcordConnectionDelta: Decodable {
    let opened: [ConcordConnectionItem]?
    let closed: [UInt64]?
    let counters: [ConcordConnectionCounter]?

    enum CodingKeys: String, CodingKey {
        case opened, closed, counters
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let lossyOpened = try? c.decodeIfPresent([LossyDecodableElement<ConcordConnectionItem>].self, forKey: .opened) {
            opened = lossyOpened.compactMap(\.value)
        } else {
            opened = nil
        }
        closed = try? c.decodeIfPresent([UInt64].self, forKey: .closed)
        counters = try? c.decodeIfPresent([ConcordConnectionCounter].self, forKey: .counters)
    }
}

private enum LogSequenceGenerator {
    private static let lock = NSLock()
    private static var counter: UInt64 = 1

    static func next() -> UInt64 {
        lock.withLock {
            let v = counter
            counter &+= 1
            return v
        }
    }
}

struct ConcordLogEntry: Codable, Identifiable, Equatable {
    let seq: UInt64
    let level: String
    let time: Int64
    let text: String

    var id: UInt64 { seq }

    var normalizedLevel: String {
        let lower = level.lowercased()
        return lower == "warn" ? "warning" : lower
    }

    enum CodingKeys: String, CodingKey {
        case seq, level, time, text
    }

    init(seq: UInt64 = LogSequenceGenerator.next(), level: String, time: Int64, text: String) {
        self.seq = seq
        self.level = level
        self.time = time
        if text.utf8.count > 2048 {
            let prefixData = Data(text.utf8.prefix(2048))
            self.text = String(decoding: prefixData, as: UTF8.self) + "…"
        } else {
            self.text = text
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedSeq = try c.decodeIfPresent(UInt64.self, forKey: .seq)
        let rawLevel = try c.decode(String.self, forKey: .level)
        let rawTime = (try? c.decode(Int64.self, forKey: .time)) ?? 0
        let rawText = (try? c.decode(String.self, forKey: .text)) ?? ""
        self.init(seq: decodedSeq ?? LogSequenceGenerator.next(), level: rawLevel, time: rawTime, text: rawText)
    }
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
        case 2: return "NS"
        case 5: return "CNAME"
        case 6: return "SOA"
        case 12: return "PTR"
        case 15: return "MX"
        case 16: return "TXT"
        case 28: return "AAAA"
        case 33: return "SRV"
        case 64: return "SVCB"
        case 65: return "HTTPS"
        case 257: return "CAA"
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

    var rcodeName: String {
        switch rcode {
        case 0: return "NOERROR (0)"
        case 1: return "FORMERR (1)"
        case 2: return "SERVFAIL (2)"
        case 3: return "NXDOMAIN (3)"
        case 4: return "NOTIMP (4)"
        case 5: return "REFUSED (5)"
        default: return "RCODE \(rcode)"
        }
    }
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

    private static func isValidLiteralIP(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return false }
        var v4 = in_addr()
        if trimmed.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            return true
        }
        var v6 = in6_addr()
        if trimmed.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 {
            return true
        }
        return false
    }

    static func parse(from raw: ConcordOutboundIpRaw) -> ConcordOutboundIpSummary {
        if let err = raw.error, !err.isEmpty {
            return ConcordOutboundIpSummary(ip: "探测失败", country: nil, org: nil, delayMs: raw.delay, chains: raw.chains, error: err)
        }
        let trimmed = raw.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let candidateIP = ((obj["ip"] as? String) ?? (obj["query"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidLiteralIP(candidateIP) else {
                let apiErr = (obj["error"] as? String)
                    ?? (obj["message"] as? String)
                    ?? "探测接口未返回有效 IP 地址"
                return ConcordOutboundIpSummary(
                    ip: "探测失败",
                    country: nil,
                    org: nil,
                    delayMs: raw.delay,
                    chains: raw.chains,
                    error: apiErr
                )
            }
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
            return ConcordOutboundIpSummary(ip: candidateIP, country: country, org: org, delayMs: raw.delay, chains: raw.chains, error: nil)
        }

        // Cloudflare /cdn-cgi/trace key=value format
        var kv: [String: String] = [:]
        for line in trimmed.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                kv[String(parts[0]).trimmingCharacters(in: .whitespaces)] = String(parts[1]).trimmingCharacters(in: .whitespaces)
            }
        }
        if let cfIP = kv["ip"], isValidLiteralIP(cfIP) {
            return ConcordOutboundIpSummary(
                ip: cfIP,
                country: kv["loc"],
                org: kv["colo"].map { "Cloudflare \($0)" },
                delayMs: raw.delay,
                chains: raw.chains,
                error: nil
            )
        }

        let firstLine = trimmed.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if isValidLiteralIP(firstLine) {
            return ConcordOutboundIpSummary(ip: firstLine, country: nil, org: nil, delayMs: raw.delay, chains: raw.chains, error: nil)
        }
        return ConcordOutboundIpSummary(
            ip: "探测失败",
            country: nil,
            org: nil,
            delayMs: raw.delay,
            chains: raw.chains,
            error: "响应不是合法的 IP 地址（可能触发限流或网关拦截）"
        )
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
        addrs.first { !$0.contains(":") }
    }

    var primaryIPv6: String? {
        addrs.first { $0.contains(":") }
    }

    var primaryAddress: String? {
        primaryIPv4 ?? primaryIPv6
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
    var id: String { "\(index ?? 0)-\(kind ?? "")-\(message ?? "issue")" }
    let index: Int?
    let message: String?
    let kind: String?
}

struct ConcordMitmLineEntry: Codable, Equatable {
    let index: Int?
    let view: AnyCodableValue?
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
    let off: [ConcordMitmIssue]?
    let ignored: [ConcordMitmLineEntry]?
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

/// Matches upstream `MitmScriptOutput`: both `result` and `error` carry `skip_serializing_if = "String::is_empty"`,
/// so Rust omits `"error"` when empty and omits `"result"` when empty!
struct ConcordMitmScriptOutput: Codable, Equatable {
    let logs: [String]
    let result: String
    let error: String

    enum CodingKeys: String, CodingKey {
        case logs, result, error
    }

    init(logs: [String] = [], result: String = "", error: String = "") {
        self.logs = logs
        self.result = result
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        logs = try c.decodeIfPresent([String].self, forKey: .logs) ?? []
        result = try c.decodeIfPresent(String.self, forKey: .result) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
    }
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

// MARK: - Standards-Compliant W3C HAR 1.2 Builder (Shared by App & PacketTunnel MCP)

enum ConcordHarBuilder {
    static func buildEntry(
        summary: ConcordMitmExchangeSummary,
        detail: ConcordMitmExchangeDetail?,
        reqBody: ConcordMitmBody?,
        respBody: ConcordMitmBody?,
        includeBodies: Bool = true
    ) -> [String: Any] {
        var reqHeaders: [[String: String]] = []
        var reqContentType: String?
        var reqCookies: [[String: Any]] = []
        if let hdrs = detail?.requestHeader {
            for key in hdrs.keys.sorted() {
                let lower = key.lowercased()
                for val in hdrs[key] ?? [] {
                    reqHeaders.append(["name": key, "value": val])
                    if lower == "content-type" && reqContentType == nil {
                        reqContentType = val
                    } else if lower == "cookie" {
                        for pair in val.split(separator: ";") {
                            let kv = pair.split(separator: "=", maxSplits: 1)
                            if kv.count == 2 {
                                reqCookies.append([
                                    "name": kv[0].trimmingCharacters(in: .whitespaces),
                                    "value": kv[1].trimmingCharacters(in: .whitespaces)
                                ])
                            }
                        }
                    }
                }
            }
        }

        var respHeaders: [[String: String]] = []
        var redirectURL = ""
        var respCookies: [[String: Any]] = []
        if let hdrs = detail?.responseHeader {
            for key in hdrs.keys.sorted() {
                let lower = key.lowercased()
                for val in hdrs[key] ?? [] {
                    respHeaders.append(["name": key, "value": val])
                    if lower == "location" && redirectURL.isEmpty {
                        redirectURL = val
                    } else if lower == "set-cookie",
                              let firstPart = val.split(separator: ";").first {
                        let kv = firstPart.split(separator: "=", maxSplits: 1)
                        if kv.count == 2 {
                            respCookies.append([
                                "name": kv[0].trimmingCharacters(in: .whitespaces),
                                "value": kv[1].trimmingCharacters(in: .whitespaces)
                            ])
                        }
                    }
                }
            }
        }

        let targetURL = detail?.url ?? summary.url
        var queryItems: [[String: String]] = []
        if let comps = URLComponents(string: targetURL), let items = comps.queryItems {
            for item in items {
                queryItems.append(["name": item.name, "value": item.value ?? ""])
            }
        }

        let proto = detail?.proto ?? "HTTP/1.1"
        var requestObj: [String: Any] = [
            "method": detail?.method ?? summary.method,
            "url": targetURL,
            "httpVersion": proto,
            "cookies": reqCookies,
            "headers": reqHeaders,
            "queryString": queryItems,
            "headersSize": -1,
            "bodySize": summary.requestSize
        ]
        if includeBodies, let qb = reqBody?.decodedData, !qb.isEmpty {
            requestObj["postData"] = [
                "mimeType": reqContentType ?? "application/octet-stream",
                "text": String(data: qb, encoding: .utf8) ?? qb.base64EncodedString()
            ]
        }

        var contentObj: [String: Any] = [
            "size": summary.responseSize,
            "mimeType": summary.contentType ?? "application/octet-stream"
        ]
        if includeBodies, let pb = respBody {
            if let utf8 = pb.decodedData.flatMap({ String(data: $0, encoding: .utf8) }) {
                contentObj["text"] = utf8
            } else if !pb.data.isEmpty {
                contentObj["text"] = pb.data
                contentObj["encoding"] = "base64"
            }
        }

        let waitMs = max(0, detail?.ttfb ?? summary.duration)
        let receiveMs = max(0, summary.duration - waitMs)

        return [
            "startedDateTime": summary.start,
            "time": max(0, summary.duration),
            "request": requestObj,
            "response": [
                "status": summary.status,
                "statusText": HTTPURLResponse.localizedString(forStatusCode: summary.status),
                "httpVersion": proto,
                "cookies": respCookies,
                "headers": respHeaders,
                "content": contentObj,
                "redirectURL": redirectURL,
                "headersSize": -1,
                "bodySize": summary.responseSize
            ],
            "cache": [String: Any](),
            "timings": [
                "send": 0,
                "wait": waitMs,
                "receive": receiveMs
            ]
        ]
    }

    static func buildDocument(entries: [[String: Any]], creatorName: String) -> [String: Any] {
        [
            "log": [
                "version": "1.2",
                "creator": [
                    "name": creatorName,
                    "version": ConcordAppInfo.version
                ],
                "entries": entries
            ]
        ]
    }
}

// MARK: - Lossless JSON Value Wrapper

enum AnyCodableValue: Codable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([AnyCodableValue])
    case object([String: AnyCodableValue])

    init() {
        self = .null
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([AnyCodableValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: AnyCodableValue].self) {
            self = .object(obj)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let b):
            try container.encode(b)
        case .int(let i):
            try container.encode(i)
        case .double(let d):
            try container.encode(d)
        case .string(let s):
            try container.encode(s)
        case .array(let arr):
            try container.encode(arr)
        case .object(let obj):
            try container.encode(obj)
        }
    }
}
