import CryptoKit
import Darwin
import Foundation
import Network

// MARK: - Parsed Surge Module `[Panel]` & Task `[Script]` Metadata

struct SurgeModulePanelDef: Identifiable, Equatable {
    var id: String { "\(moduleEngineKey)|\(panelKey)" }
    let moduleId: UUID
    let moduleName: String
    let moduleEngineKey: String
    let panelKey: String
    let title: String
    let defaultContent: String
    let style: String
    let scriptName: String
}

struct SurgeModuleTaskScriptDef: Identifiable, Equatable {
    var id: String { "\(moduleEngineKey)|\(name)" }
    let moduleEngineKey: String
    let name: String
    let kind: String // generic, event, cron
    let detail: String
    let scriptPath: String
}

struct PhysicalNetworkSnapshot: Equatable {
    var kind: String // "cellular", "wifi", "wired", "other"
    var ipv4Interface: String?
    var ipv4Address: String?
    var ipv6Interface: String?
    var ipv6Address: String?
}

/// Shared helper used by both `Concord.app` and `PacketTunnel.appex` to:
/// 1. Extract and pre-download remote module resources (`script-path`, `jq-path`, `map-local` data URLs)
///    with automatic GitHub Raw -> jsDelivr Cloudflare/Fastly CDN fallback for mainland direct networks.
/// 2. Seed Concord's managed resource index (`mitm/module-resources.json` + `mitm/resources/managed/<sha256>.ext`)
///    so `mitm.readModule` validates modules cleanly offline with zero "has not been downloaded" warnings.
/// 3. Write attached scripts into `PacketTunnel`'s `mitm/resources/` with a live Surge `$network` shim
///    (`pdp_ip0` vs `en0`), enabling modules like `po0w.sgmodule` to accurately distinguish Cellular vs Wi-Fi.
enum ModuleResourceSupport {
    // MARK: - Remote Resource URL Extraction & Parsing

    static func extractRemoteResourceURLs(from rawText: String) -> [String] {
        var urls: [String] = []
        var seen = Set<String>()

        let patterns = [
            #"(?:script-path|jq-path)\s*=\s*"([^"]+)""#,
            #"(?:script-path|jq-path)\s*=\s*([^,\s"']+)"#
        ]

        for pat in patterns {
            guard let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) else { continue }
            let nsRange = NSRange(rawText.startIndex..<rawText.endIndex, in: rawText)
            for match in regex.matches(in: rawText, options: [], range: nsRange) {
                guard match.numberOfRanges >= 2,
                      let r = Range(match.range(at: 1), in: rawText) else { continue }
                let candidate = rawText[r].trimmingCharacters(in: .whitespacesAndNewlines)
                if isHTTPURL(candidate), seen.insert(candidate).inserted {
                    urls.append(candidate)
                }
            }
        }
        return urls
    }

    static func parsePanelsAndTaskScripts(for mod: InstalledSurgeModule) -> (
        panels: [SurgeModulePanelDef],
        taskScripts: [SurgeModuleTaskScriptDef]
    ) {
        var panels: [SurgeModulePanelDef] = []
        var scripts: [SurgeModuleTaskScriptDef] = []
        var currentSection = ""

        let normalized = mod.rawText.replacingOccurrences(of: "\r\n", with: "\n")
        for rawLine in normalized.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") || line.hasPrefix(";") {
                continue
            }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                currentSection = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces).lowercased()
                continue
            }

            if currentSection == "script" {
                guard let eqIdx = line.firstIndex(of: "=") else { continue }
                let name = line[..<eqIdx].trimmingCharacters(in: .whitespaces)
                let rhs = String(line[line.index(after: eqIdx)...])
                let kv = parseSurgeKeyValues(rhs)
                let kind = (kv["type"] ?? "").lowercased()
                guard kind == "generic" || kind == "event" || kind == "cron" else { continue }
                let scriptPath = kv["script-path"] ?? ""
                let detail: String
                switch kind {
                case "event":
                    detail = "事件触发 (\(kv["event-name"] ?? "network-changed"))"
                case "cron":
                    detail = "定时任务 (\(kv["cronexp"] ?? "* * * * *"))"
                default:
                    detail = "通用 / 面板脚本 (generic)"
                }
                if !name.isEmpty {
                    scripts.append(
                        SurgeModuleTaskScriptDef(
                            moduleEngineKey: mod.engineKey,
                            name: name,
                            kind: kind,
                            detail: detail,
                            scriptPath: scriptPath
                        )
                    )
                }
            } else if currentSection == "panel" {
                guard let eqIdx = line.firstIndex(of: "=") else { continue }
                let panelKey = line[..<eqIdx].trimmingCharacters(in: .whitespaces)
                let rhs = String(line[line.index(after: eqIdx)...])
                let kv = parseSurgeKeyValues(rhs)
                let scriptName = (kv["script-name"] ?? "").trimmingCharacters(in: .whitespaces)
                guard !panelKey.isEmpty, !scriptName.isEmpty else { continue }
                let title = kv["title"]?.isEmpty == false ? kv["title"]! : panelKey
                let content = kv["content"] ?? ""
                let style = kv["style"] ?? "info"
                panels.append(
                    SurgeModulePanelDef(
                        moduleId: mod.id,
                        moduleName: mod.name,
                        moduleEngineKey: mod.engineKey,
                        panelKey: panelKey,
                        title: title,
                        defaultContent: content,
                        style: style,
                        scriptName: scriptName
                    )
                )
            }
        }

        return (panels, scripts)
    }

    private static func parseSurgeKeyValues(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        var quoteChar: Character = "\""

        for ch in text {
            if inQuotes {
                if ch == quoteChar {
                    inQuotes = false
                } else {
                    current.append(ch)
                }
            } else if ch == "\"" || ch == "'" {
                inQuotes = true
                quoteChar = ch
            } else if ch == "," {
                tokens.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }

        for token in tokens {
            guard let eq = token.firstIndex(of: "=") else { continue }
            let k = token[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let v = token[token.index(after: eq)...]
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if !k.isEmpty {
                result[k] = v
            }
        }
        return result
    }

    // MARK: - Mirror-Resilient UTF-8 Downloader (GitHub Raw -> jsDelivr CDN Fallback)

    static func candidateMirrorURLs(for originalURLString: String) -> [URL] {
        let trimmed = originalURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let primary = URL(string: trimmed) else { return [] }
        var list: [URL] = [primary]

        // Map https://raw.githubusercontent.com/<owner>/<repo>/<branch>/<path>
        // or https://github.com/<owner>/<repo>/raw/<branch>/<path>
        // to testingcf.jsdelivr.net and fastly.jsdelivr.net mirrors.
        if let host = primary.host?.lowercased() {
            let comps = primary.pathComponents.filter { $0 != "/" }
            if host == "raw.githubusercontent.com", comps.count >= 4 {
                let owner = comps[0]
                let repo = comps[1]
                let branch = comps[2]
                let rest = comps.dropFirst(3).joined(separator: "/")
                for cdn in ["https://testingcf.jsdelivr.net", "https://fastly.jsdelivr.net"] {
                    if let mirror = URL(string: "\(cdn)/gh/\(owner)/\(repo)@\(branch)/\(rest)") {
                        list.append(mirror)
                    }
                }
            } else if host == "github.com", comps.count >= 5, comps[2] == "raw" {
                let owner = comps[0]
                let repo = comps[1]
                let branch = comps[3]
                let rest = comps.dropFirst(4).joined(separator: "/")
                for cdn in ["https://testingcf.jsdelivr.net", "https://fastly.jsdelivr.net"] {
                    if let mirror = URL(string: "\(cdn)/gh/\(owner)/\(repo)@\(branch)/\(rest)") {
                        list.append(mirror)
                    }
                }
            }
        }
        return list
    }

    static func fetchUTF8WithMirrorFallback(
        urlString: String,
        userAgent: String = "Surge iOS/3370 Concord/1.2.5"
    ) async throws -> String {
        let candidates = candidateMirrorURLs(for: urlString)
        guard !candidates.isEmpty else {
            throw URLError(.badURL)
        }

        var lastError: Error = URLError(.cannotLoadFromNetwork)
        for (idx, candidateURL) in candidates.enumerated() {
            let timeout: TimeInterval = (idx == 0 && candidates.count > 1) ? 9.0 : 18.0
            var req = URLRequest(url: candidateURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw NSError(
                        domain: "ConcordModuleResource",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) (\(candidateURL.host ?? ""))"]
                    )
                }
                if let text = String(data: data, encoding: .utf8),
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return text
                }
                throw NSError(
                    domain: "ConcordModuleResource",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "资源内容为空或非 UTF-8 文本"]
                )
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    // MARK: - Concord Content-Addressed Managed Store Seeder (`mitm.readModule`)

    static func attachmentFilename(forURL url: String) -> String {
        let hashHex = sha256Hex(Data(url.utf8))
        let ext = sanitizedExtension(forURL: url) ?? "js"
        return "att_\(hashHex.prefix(24)).\(ext)"
    }

    static func concordManagedFilename(forURL url: String, content: Data) -> String {
        let hashHex = sha256Hex(content)
        if let ext = sanitizedExtension(forURL: url) {
            return "\(hashHex).\(ext)"
        }
        return hashHex
    }

    /// Seeds `<homeURL>/mitm/resources/managed/<sha256>.<ext>` and `<homeURL>/mitm/module-resources.json` (v2)
    /// so `mitm.readModule` validates installed modules offline without "script-path ... has not been downloaded".
    static func seedInspectorManagedResources(modules: [InstalledSurgeModule], homeURL: URL) {
        let fm = FileManager.default
        let mitmDir = homeURL.appendingPathComponent("mitm", isDirectory: true)
        let managedDir = mitmDir
            .appendingPathComponent("resources", isDirectory: true)
            .appendingPathComponent("managed", isDirectory: true)
        try? fm.createDirectory(at: managedDir, withIntermediateDirectories: true)

        let indexURL = mitmDir.appendingPathComponent("module-resources.json")
        var urlsDict: [String: [String: Any]] = [:]
        if let existingData = try? Data(contentsOf: indexURL),
           let existingObj = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any],
           (existingObj["version"] as? Int) == 2,
           let existingURLs = existingObj["urls"] as? [String: [String: Any]] {
            urlsDict = existingURLs
        }

        let nowSec = Int(Date().timeIntervalSince1970)
        var changed = false

        for mod in modules {
            guard let cached = mod.cachedScripts, !cached.isEmpty else { continue }
            for (url, scriptText) in cached {
                let bytes = Data(scriptText.utf8)
                guard !bytes.isEmpty else { continue }
                let fileName = concordManagedFilename(forURL: url, content: bytes)
                let fileURL = managedDir.appendingPathComponent(fileName)
                if !fm.fileExists(atPath: fileURL.path) {
                    try? bytes.write(to: fileURL, options: .atomic)
                    changed = true
                }
                let prevFile = urlsDict[url]?["file"] as? String
                if prevFile != fileName {
                    urlsDict[url] = [
                        "file": fileName,
                        "fetchedAt": nowSec,
                        "size": bytes.count
                    ]
                    changed = true
                }
            }
        }

        if changed || !fm.fileExists(atPath: indexURL.path) {
            let rootObj: [String: Any] = [
                "version": 2,
                "urls": urlsDict
            ]
            if let encoded = try? JSONSerialization.data(withJSONObject: rootObj, options: [.prettyPrinted, .sortedKeys]) {
                try? encoded.write(to: indexURL, options: .atomic)
            }
        }
    }

    // MARK: - PacketTunnel Attached Scripts & Live iOS `$network` Polyfill (`pdp_ip0` vs `en0`)

    static func detectPhysicalNetworkSnapshot(path: Network.NWPath?) -> PhysicalNetworkSnapshot {
        var wifiIPv4: (String, String)?
        var cellIPv4: (String, String)?
        var otherIPv4: (String, String)?
        var wifiIPv6: (String, String)?
        var cellIPv6: (String, String)?

        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            defer { freeifaddrs(ifaddr) }
            var cur: UnsafeMutablePointer<ifaddrs>? = first
            while let node = cur {
                let ifa = node.pointee
                let flags = Int32(ifa.ifa_flags)
                let isUp = (flags & IFF_UP) != 0 && (flags & IFF_LOOPBACK) == 0
                if isUp, let addr = ifa.ifa_addr {
                    let name = String(cString: ifa.ifa_name)
                    if !name.hasPrefix("utun") && !name.hasPrefix("ipsec") && !name.hasPrefix("lo") {
                        let family = Int32(addr.pointee.sa_family)
                        if family == AF_INET || family == AF_INET6 {
                            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                            if getnameinfo(
                                addr,
                                socklen_t(addr.pointee.sa_len),
                                &hostBuf,
                                socklen_t(hostBuf.count),
                                nil,
                                0,
                                NI_NUMERICHOST
                            ) == 0 {
                                let ip = String(cString: hostBuf)
                                if family == AF_INET && !ip.hasPrefix("169.254.") {
                                    if name.hasPrefix("en") {
                                        if wifiIPv4 == nil { wifiIPv4 = (name, ip) }
                                    } else if name.hasPrefix("pdp_ip") {
                                        if cellIPv4 == nil { cellIPv4 = (name, ip) }
                                    } else if otherIPv4 == nil {
                                        otherIPv4 = (name, ip)
                                    }
                                } else if family == AF_INET6 && !ip.lowercased().hasPrefix("fe80:") {
                                    let cleanV6 = ip.components(separatedBy: "%").first ?? ip
                                    if name.hasPrefix("en") {
                                        if wifiIPv6 == nil { wifiIPv6 = (name, cleanV6) }
                                    } else if name.hasPrefix("pdp_ip") {
                                        if cellIPv6 == nil { cellIPv6 = (name, cleanV6) }
                                    }
                                }
                            }
                        }
                    }
                }
                cur = ifa.ifa_next
            }
        }

        let prefersCellular: Bool
        let prefersWiFi: Bool
        if let path {
            prefersWiFi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            prefersCellular = !prefersWiFi && path.usesInterfaceType(.cellular)
        } else {
            prefersWiFi = (wifiIPv4 != nil || wifiIPv6 != nil)
            prefersCellular = !prefersWiFi && (cellIPv4 != nil || cellIPv6 != nil)
        }

        if prefersCellular {
            return PhysicalNetworkSnapshot(
                kind: "cellular",
                ipv4Interface: cellIPv4?.0 ?? "pdp_ip0",
                ipv4Address: cellIPv4?.1,
                ipv6Interface: cellIPv6?.0 ?? (cellIPv4 == nil ? "pdp_ip0" : nil),
                ipv6Address: cellIPv6?.1
            )
        } else if prefersWiFi {
            return PhysicalNetworkSnapshot(
                kind: "wifi",
                ipv4Interface: wifiIPv4?.0 ?? "en0",
                ipv4Address: wifiIPv4?.1,
                ipv6Interface: wifiIPv6?.0,
                ipv6Address: wifiIPv6?.1
            )
        } else if let cell = cellIPv4 {
            return PhysicalNetworkSnapshot(
                kind: "cellular",
                ipv4Interface: cell.0,
                ipv4Address: cell.1,
                ipv6Interface: cellIPv6?.0,
                ipv6Address: cellIPv6?.1
            )
        } else if let other = otherIPv4 {
            return PhysicalNetworkSnapshot(
                kind: "other",
                ipv4Interface: other.0,
                ipv4Address: other.1,
                ipv6Interface: nil,
                ipv6Address: nil
            )
        } else {
            return PhysicalNetworkSnapshot(
                kind: "wifi",
                ipv4Interface: "en0",
                ipv4Address: nil,
                ipv6Interface: nil,
                ipv6Address: nil
            )
        }
    }

    static func buildSurgeNetworkJSHeader(for snap: PhysicalNetworkSnapshot) -> String {
        let v4Obj: [String: Any] = [
            "primaryInterface": snap.ipv4Interface.map { $0 as Any } ?? NSNull(),
            "primaryAddress": snap.ipv4Address.map { $0 as Any } ?? NSNull()
        ]
        let v6Obj: [String: Any] = [
            "primaryInterface": snap.ipv6Interface.map { $0 as Any } ?? NSNull(),
            "primaryAddress": snap.ipv6Address.map { $0 as Any } ?? NSNull()
        ]
        let netObj: [String: Any] = [
            "v4": v4Obj,
            "v6": v6Obj,
            "wifi": [
                "ssid": NSNull(),
                "bssid": NSNull()
            ] as [String: Any]
        ]
        let jsonStr: String
        if let data = try? JSONSerialization.data(withJSONObject: netObj),
           let encoded = String(data: data, encoding: .utf8) {
            jsonStr = encoded
        } else {
            let iface = snap.ipv4Interface ?? "en0"
            jsonStr = "{\"v4\":{\"primaryInterface\":\"\(iface)\"},\"wifi\":{\"ssid\":null}}"
        }
        // Single-line prefix without newline preserves original script line numbers for diagnostics.
        return "if(typeof globalThis.$network===\"undefined\"){globalThis.$network=\(jsonStr);} "
    }

    @discardableResult
    static func writeTunnelAttachedScripts(
        _ attachedScripts: [String: String],
        toHome homeURL: URL,
        path: Network.NWPath?
    ) -> PhysicalNetworkSnapshot {
        let snap = detectPhysicalNetworkSnapshot(path: path)
        guard !attachedScripts.isEmpty else { return snap }

        let resourcesDir = homeURL
            .appendingPathComponent("mitm", isDirectory: true)
            .appendingPathComponent("resources", isDirectory: true)
        try? FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

        let jsPrefix = buildSurgeNetworkJSHeader(for: snap)
        for (fileName, rawContent) in attachedScripts {
            guard !fileName.contains("/") && !fileName.contains("..") else { continue }
            let finalText = fileName.lowercased().hasSuffix(".js")
                ? (jsPrefix + rawContent)
                : rawContent
            let targetURL = resourcesDir.appendingPathComponent(fileName)
            try? Data(finalText.utf8).write(to: targetURL, options: .atomic)
        }
        return snap
    }

    // MARK: - Private Helpers

    private static func isHTTPURL(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.hasPrefix("https://") || lower.hasPrefix("http://")
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func sanitizedExtension(forURL url: String) -> String? {
        let clean = url.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? url
        guard let lastSlash = clean.split(separator: "/").last,
              let dotIdx = lastSlash.lastIndex(of: ".") else {
            return nil
        }
        let ext = String(lastSlash[lastSlash.index(after: dotIdx)...]).lowercased()
        guard (1...8).contains(ext.count),
              ext.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) && $0.isASCII }) else {
            return nil
        }
        return ext
    }
}
