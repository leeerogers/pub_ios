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

struct ModuleRemoteResourceSpec: Equatable {
    let url: String
    let isJavaScript: Bool
}

struct PhysicalNetworkSnapshot: Equatable {
    var kind: String // "cellular", "wifi", "wired", "other"
    var ipv4Interface: String?
    var ipv4Address: String?
    var ipv6Interface: String?
    var ipv6Address: String?

    var digestComment: String {
        "# concord-net-env: \(kind)|\(ipv4Interface ?? "-")|\(ipv4Address ?? "-")|\(ipv6Interface ?? "-")|\(ipv6Address ?? "-")"
    }
}

/// Shared helper used by both `Concord.app` and `PacketTunnel.appex` to:
/// 1. Extract and pre-download remote module resources (`script-path`, `jq-path`, `map-local` data URLs)
///    with safe public GitHub Raw -> jsDelivr CDN fallback.
/// 2. Seed Concord's managed resource index (`mitm/module-resources.json` + `mitm/resources/managed/<sha256>.ext`)
///    so `mitm.readModule` validates modules cleanly offline with zero "has not been downloaded" warnings.
/// 3. Write attached scripts into `PacketTunnel`'s `mitm/resources/` with a live Surge `$network` polyfill
///    (`pdp_ip0` vs `en0`), enabling network-aware Surge/Loon modules to distinguish Cellular vs Wi-Fi accurately.
enum ModuleResourceSupport {
    // MARK: - Remote Resource URL Extraction & Parsing

    static func extractRemoteResources(from rawText: String) -> [ModuleRemoteResourceSpec] {
        var specs: [ModuleRemoteResourceSpec] = []
        var indexByURL: [String: Int] = [:]

        let normalized = ProfileComposer.normalizeRawText(rawText)
        let activeLines = normalized
            .components(separatedBy: "\n")
            .filter { line in
                let t = line.trimmingCharacters(in: .whitespaces)
                return !t.isEmpty && !t.hasPrefix("#") && !t.hasPrefix("//") && !t.hasPrefix(";")
            }
            .joined(separator: "\n")

        let patterns = [
            #"(script-path|jq-path|mock-data|data)\s*=\s*"([^"]+)""#,
            #"(script-path|jq-path|mock-data|data)\s*=\s*'([^']+)'"#,
            #"(script-path|jq-path|mock-data|data)\s*=\s*([^,\s"']+)"#
        ]

        for pat in patterns {
            guard let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) else { continue }
            let nsRange = NSRange(activeLines.startIndex..<activeLines.endIndex, in: activeLines)
            for match in regex.matches(in: activeLines, options: [], range: nsRange) {
                guard match.numberOfRanges >= 3,
                      let keyRange = Range(match.range(at: 1), in: activeLines),
                      let urlRange = Range(match.range(at: 2), in: activeLines) else { continue }
                let key = activeLines[keyRange].lowercased()
                let candidate = activeLines[urlRange].trimmingCharacters(in: .whitespacesAndNewlines)
                guard isHTTPURL(candidate) else { continue }
                let isJS = (key == "script-path")
                if let existingIdx = indexByURL[candidate] {
                    if isJS && !specs[existingIdx].isJavaScript {
                        specs[existingIdx] = ModuleRemoteResourceSpec(url: candidate, isJavaScript: true)
                    }
                } else {
                    indexByURL[candidate] = specs.count
                    specs.append(ModuleRemoteResourceSpec(url: candidate, isJavaScript: isJS))
                }
            }
        }
        return specs
    }

    static func extractRemoteResourceURLs(from rawText: String) -> [String] {
        extractRemoteResources(from: rawText).map(\.url)
    }

    static func parsePanelsAndTaskScripts(for mod: InstalledSurgeModule) -> (
        panels: [SurgeModulePanelDef],
        taskScripts: [SurgeModuleTaskScriptDef]
    ) {
        var panels: [SurgeModulePanelDef] = []
        var scripts: [SurgeModuleTaskScriptDef] = []
        var currentSection = ""

        var effectiveArgs = mod.arguments
        for decl in mod.declaredArguments where effectiveArgs[decl.name] == nil {
            effectiveArgs[decl.name] = decl.defaultValue
        }

        let expandedText = expandModulePlaceholders(ProfileComposer.normalizeRawText(mod.rawText), arguments: effectiveArgs)
        for rawLine in expandedText.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") || line.hasPrefix(";") {
                continue
            }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                currentSection = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces).lowercased()
                continue
            }

            if currentSection == "script" {
                if let parsedScript = parseScriptLine(line, moduleEngineKey: mod.engineKey) {
                    scripts.append(parsedScript)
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

    private static func expandModulePlaceholders(_ text: String, arguments: [String: String]) -> String {
        guard !arguments.isEmpty, text.contains("{{{") else { return text }
        var out = text
        for (key, value) in arguments where !key.isEmpty {
            out = out.replacingOccurrences(of: "{{{\(key)}}}", with: value)
        }
        return out
    }

    private static func parseScriptLine(_ line: String, moduleEngineKey: String) -> SurgeModuleTaskScriptDef? {
        let lower = line.lowercased()
        // Support Loon `.plugin` task script syntax:
        // - `cron "0 8 * * *" script-path=..., tag=每日签到`
        // - `network-changed script-path=..., tag=网络切换`
        // - `generic script-path=..., tag=面板脚本`
        if lower.hasPrefix("cron ") || lower.hasPrefix("network-changed ") || lower.hasPrefix("generic ") {
            if lower.hasPrefix("cron ") {
                let rest = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                var cronExp = "* * * * *"
                var kvPart = rest
                if rest.hasPrefix("\"") || rest.hasPrefix("'") {
                    let q = rest.first!
                    if let closeIdx = rest.dropFirst().firstIndex(of: q) {
                        cronExp = String(rest[rest.index(after: rest.startIndex)..<closeIdx])
                        kvPart = String(rest[rest.index(after: closeIdx)...]).trimmingCharacters(in: .whitespaces)
                    }
                }
                let kv = parseSurgeKeyValues(kvPart)
                let name = (kv["tag"] ?? "").trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { return nil }
                return SurgeModuleTaskScriptDef(
                    moduleEngineKey: moduleEngineKey,
                    name: name,
                    kind: "cron",
                    detail: "定时任务 (\(cronExp))",
                    scriptPath: kv["script-path"] ?? ""
                )
            } else if lower.hasPrefix("network-changed ") {
                let kvPart = String(line.dropFirst("network-changed ".count))
                let kv = parseSurgeKeyValues(kvPart)
                let name = (kv["tag"] ?? "network-changed").trimmingCharacters(in: .whitespaces)
                return SurgeModuleTaskScriptDef(
                    moduleEngineKey: moduleEngineKey,
                    name: name,
                    kind: "event",
                    detail: "事件触发 (network-changed)",
                    scriptPath: kv["script-path"] ?? ""
                )
            } else {
                let kvPart = String(line.dropFirst("generic ".count))
                let kv = parseSurgeKeyValues(kvPart)
                let name = (kv["tag"] ?? "").trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { return nil }
                return SurgeModuleTaskScriptDef(
                    moduleEngineKey: moduleEngineKey,
                    name: name,
                    kind: "generic",
                    detail: "通用 / 面板脚本 (generic)",
                    scriptPath: kv["script-path"] ?? ""
                )
            }
        }

        // Standard Surge `[Script]` syntax: `Name = type=cron, cronexp="...", script-path=...`
        guard let eqIdx = line.firstIndex(of: "=") else { return nil }
        let name = line[..<eqIdx].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        let rhs = String(line[line.index(after: eqIdx)...])
        let kv = parseSurgeKeyValues(rhs)
        let kind = (kv["type"] ?? "").lowercased()
        guard kind == "generic" || kind == "event" || kind == "cron" else { return nil }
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
        return SurgeModuleTaskScriptDef(
            moduleEngineKey: moduleEngineKey,
            name: name,
            kind: kind,
            detail: detail,
            scriptPath: scriptPath
        )
    }

    private static func parseSurgeKeyValues(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        var idx = text.startIndex
        let end = text.endIndex

        while idx < end {
            while idx < end && (text[idx] == " " || text[idx] == "\t" || text[idx] == ",") {
                idx = text.index(after: idx)
            }
            guard idx < end else { break }

            let keyStart = idx
            while idx < end && text[idx] != "=" && text[idx] != "," {
                idx = text.index(after: idx)
            }
            guard idx < end, text[idx] == "=" else {
                while idx < end && text[idx] != "," {
                    idx = text.index(after: idx)
                }
                continue
            }

            let key = text[keyStart..<idx].trimmingCharacters(in: .whitespaces).lowercased()
            idx = text.index(after: idx) // skip '='
            while idx < end && (text[idx] == " " || text[idx] == "\t") {
                idx = text.index(after: idx)
            }

            var value = ""
            if idx < end && (text[idx] == "\"" || text[idx] == "'") {
                let quote = text[idx]
                idx = text.index(after: idx)
                var escaped = false
                while idx < end {
                    let ch = text[idx]
                    if escaped {
                        value.append(ch)
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == quote {
                        idx = text.index(after: idx)
                        break
                    } else {
                        value.append(ch)
                    }
                    idx = text.index(after: idx)
                }
                while idx < end && text[idx] != "," {
                    idx = text.index(after: idx)
                }
            } else {
                let valStart = idx
                while idx < end && text[idx] != "," {
                    idx = text.index(after: idx)
                }
                value = text[valStart..<idx].trimmingCharacters(in: .whitespaces)
            }

            if !key.isEmpty {
                result[key] = value
            }
        }
        return result
    }

    // MARK: - Mirror-Resilient UTF-8 Downloader (Public GitHub Raw -> jsDelivr CDN Fallback)

    static func candidateMirrorURLs(for originalURLString: String) -> [URL] {
        let trimmed = originalURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let primary = URL(string: trimmed),
              let comps = URLComponents(string: trimmed) else { return [] }
        var list: [URL] = [primary]

        // Security guard: NEVER leak private/authenticated URLs (Basic Auth or token/signature query params)
        // to third-party public jsDelivr CDNs!
        if comps.user != nil || comps.password != nil {
            return list
        }
        if let queryItems = comps.queryItems, !queryItems.isEmpty {
            let sensitiveKeys = ["token", "access_token", "auth", "key", "sig", "signature"]
            let hasAuthParam = queryItems.contains { item in
                let k = item.name.lowercased()
                return sensitiveKeys.contains(k) || k.hasPrefix("x-amz-")
            }
            if hasAuthParam {
                return list
            }
        }

        guard let host = comps.host?.lowercased() else { return list }
        let encodedSegments = comps.percentEncodedPath
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }

        func appendJsDelivrMirrors(owner: String, repo: String, refAndPath: ArraySlice<String>) {
            var segs = Array(refAndPath)
            // Handle `refs/heads/<branch>/<path>` or `refs/tags/<tag>/<path>` when single-segment ref
            if segs.count >= 4 && segs[0] == "refs" && (segs[1] == "heads" || segs[1] == "tags") {
                segs.removeFirst(2)
            }
            guard segs.count >= 2 else { return }
            let ref = segs[0]
            let rest = segs.dropFirst().joined(separator: "/")
            guard !ref.isEmpty, !rest.isEmpty else { return }
            for cdn in ["https://testingcf.jsdelivr.net", "https://fastly.jsdelivr.net"] {
                if let mirror = URL(string: "\(cdn)/gh/\(owner)/\(repo)@\(ref)/\(rest)") {
                    list.append(mirror)
                }
            }
        }

        if host == "raw.githubusercontent.com", encodedSegments.count >= 4 {
            appendJsDelivrMirrors(
                owner: encodedSegments[0],
                repo: encodedSegments[1],
                refAndPath: encodedSegments.dropFirst(2)
            )
        } else if host == "github.com", encodedSegments.count >= 5, encodedSegments[2] == "raw" {
            appendJsDelivrMirrors(
                owner: encodedSegments[0],
                repo: encodedSegments[1],
                refAndPath: encodedSegments.dropFirst(3)
            )
        }
        return list
    }

    static func fetchUTF8WithMirrorFallback(
        urlString: String,
        userAgent: String = "Surge iOS/3370 Concord/\(ConcordAppInfo.version)"
    ) async throws -> String {
        let candidates = candidateMirrorURLs(for: urlString)
        guard !candidates.isEmpty else {
            throw URLError(.badURL)
        }

        var primaryError: Error?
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
                if idx == 0 {
                    primaryError = error
                }
                lastError = error
            }
        }
        throw primaryError ?? lastError
    }

    // MARK: - Concord Content-Addressed Managed Store Seeder (`mitm.readModule`)

    static func attachmentFilename(forURL url: String, isJavaScript: Bool = true) -> String {
        let hashHex = sha256Hex(Data(url.utf8))
        let ext = sanitizedExtension(forURL: url) ?? (isJavaScript ? "js" : "dat")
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
    /// so `mitm.readModule` validates installed modules offline without "script-path ... has not been downloaded",
    /// and prunes orphaned managed files no longer referenced by any installed module.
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
        var activeURLs = Set<String>()
        var activeFiles = Set<String>()
        var changed = false

        for mod in modules {
            guard let cached = mod.cachedScripts, !cached.isEmpty else { continue }
            for (url, scriptText) in cached {
                let bytes = Data(scriptText.utf8)
                guard !bytes.isEmpty else { continue }
                activeURLs.insert(url)
                let fileName = concordManagedFilename(forURL: url, content: bytes)
                activeFiles.insert(fileName)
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

        let staleKeys = urlsDict.keys.filter { !activeURLs.contains($0) }
        if !staleKeys.isEmpty {
            for k in staleKeys { urlsDict.removeValue(forKey: k) }
            changed = true
        }

        if let existingFiles = try? fm.contentsOfDirectory(at: managedDir, includingPropertiesForKeys: nil) {
            for fileURL in existingFiles where !activeFiles.contains(fileURL.lastPathComponent) {
                try? fm.removeItem(at: fileURL)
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
        var wiredIPv4: (String, String)?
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
                    if !name.hasPrefix("utun") && !name.hasPrefix("ipsec") && !name.hasPrefix("lo") && !name.hasPrefix("llw") && !name.hasPrefix("awdl") {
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
                                    if name == "en0" {
                                        if wifiIPv4 == nil { wifiIPv4 = (name, ip) }
                                    } else if name.hasPrefix("pdp_ip") {
                                        if cellIPv4 == nil { cellIPv4 = (name, ip) }
                                    } else if name.hasPrefix("en") {
                                        if wiredIPv4 == nil { wiredIPv4 = (name, ip) }
                                    } else if otherIPv4 == nil {
                                        otherIPv4 = (name, ip)
                                    }
                                } else if family == AF_INET6 && !ip.lowercased().hasPrefix("fe80:") {
                                    let cleanV6 = ip.components(separatedBy: "%").first ?? ip
                                    if name == "en0" {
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

        // Respect `NWPath.availableInterfaces.first?.type` first so Wi-Fi Assist / dual-stack cellular
        // fallback reports `"cellular"` (`pdp_ip0`) instead of `"wifi"` (`en0`) when Wi-Fi has no internet!
        let primaryType = path?.availableInterfaces.first?.type
        let prefersCellular: Bool
        let prefersWiFi: Bool
        let prefersWired: Bool

        if let primaryType {
            prefersCellular = (primaryType == .cellular)
            prefersWiFi = (primaryType == .wifi)
            prefersWired = (primaryType == .wiredEthernet)
        } else if let path {
            prefersCellular = path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
            prefersWiFi = path.usesInterfaceType(.wifi)
            prefersWired = path.usesInterfaceType(.wiredEthernet)
        } else {
            prefersWiFi = (wifiIPv4 != nil || wifiIPv6 != nil)
            prefersWired = !prefersWiFi && (wiredIPv4 != nil)
            prefersCellular = !prefersWiFi && !prefersWired && (cellIPv4 != nil || cellIPv6 != nil)
        }

        if prefersCellular {
            return PhysicalNetworkSnapshot(
                kind: "cellular",
                ipv4Interface: cellIPv4?.0 ?? "pdp_ip0",
                ipv4Address: cellIPv4?.1,
                ipv6Interface: cellIPv6?.0 ?? (cellIPv4 == nil ? "pdp_ip0" : nil),
                ipv6Address: cellIPv6?.1
            )
        } else if prefersWired, let wired = wiredIPv4 {
            return PhysicalNetworkSnapshot(
                kind: "wired",
                ipv4Interface: wired.0,
                ipv4Address: wired.1,
                ipv6Interface: nil,
                ipv6Address: nil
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
        } else if let other = otherIPv4 ?? wiredIPv4 {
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

    static func buildSurgeNetworkJSHeader(
        for snap: PhysicalNetworkSnapshot,
        dnsServers: [String] = []
    ) -> String {
        let cleanDNS = dnsServers.map { entry -> String in
            if let colon = entry.lastIndex(of: ":"), !entry.contains("]") {
                let prefix = String(entry[..<colon])
                if !prefix.contains(":") {
                    return prefix
                }
            }
            return entry
        }
        let v4Obj: [String: Any] = [
            "primaryInterface": snap.ipv4Interface.map { $0 as Any } ?? NSNull(),
            "primaryAddress": snap.ipv4Address.map { $0 as Any } ?? NSNull(),
            "primaryRouter": NSNull()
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
            ] as [String: Any],
            "dns": cleanDNS
        ]
        let jsonStr: String
        if let data = try? JSONSerialization.data(withJSONObject: netObj),
           let encoded = String(data: data, encoding: .utf8) {
            jsonStr = encoded
        } else {
            let iface = snap.ipv4Interface ?? "en0"
            jsonStr = "{\"v4\":{\"primaryInterface\":\"\(iface)\",\"primaryAddress\":null,\"primaryRouter\":null},\"v6\":{\"primaryInterface\":null,\"primaryAddress\":null},\"wifi\":{\"ssid\":null,\"bssid\":null},\"dns\":[]}"
        }
        // Unconditionally merge-overwrite `globalThis.$network` so reused QuickJS contexts or built-in stubs
        // always reflect the latest live interface (`pdp_ip0` vs `en0`) after a physical network switch!
        return "globalThis.$network=Object.assign({},globalThis.$network||{},\(jsonStr)); "
    }

    /// Injects `jsHeader` without breaking a leading `#!...` shebang or `"use strict";` directive prologue,
    /// and without inserting extra newlines so line numbers in error diagnostics remain 1:1.
    private static func injectJSHeader(_ jsHeader: String, into rawScript: String) -> String {
        var script = ProfileComposer.normalizeRawText(rawScript)
        var shebangLine: String?
        if script.hasPrefix("#!") {
            if let nl = script.firstIndex(of: "\n") {
                shebangLine = String(script[..<nl])
                script = String(script[script.index(after: nl)...])
            } else {
                return script
            }
        }

        let trimmedLeading = script.drop(while: { $0 == " " || $0 == "\t" })
        let injectedBody: String
        if trimmedLeading.hasPrefix("\"use strict\";") {
            let afterDirective = trimmedLeading.dropFirst("\"use strict\";".count)
            injectedBody = "\"use strict\"; " + jsHeader + afterDirective
        } else if trimmedLeading.hasPrefix("'use strict';") {
            let afterDirective = trimmedLeading.dropFirst("'use strict';".count)
            injectedBody = "'use strict'; " + jsHeader + afterDirective
        } else {
            injectedBody = jsHeader + script
        }

        if let shebangLine {
            return shebangLine + "\n" + injectedBody
        }
        return injectedBody
    }

    @discardableResult
    static func writeTunnelAttachedScripts(
        _ attachedScripts: [String: String],
        nonJSScriptNames: Set<String> = [],
        toHome homeURL: URL,
        path: Network.NWPath?,
        dnsServers: [String] = []
    ) -> PhysicalNetworkSnapshot {
        let snap = detectPhysicalNetworkSnapshot(path: path)
        let fm = FileManager.default
        let resourcesDir = homeURL
            .appendingPathComponent("mitm", isDirectory: true)
            .appendingPathComponent("resources", isDirectory: true)
        try? fm.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

        let jsPrefix = buildSurgeNetworkJSHeader(for: snap, dnsServers: dnsServers)
        var activeNames = Set<String>()

        for (fileName, rawContent) in attachedScripts {
            guard !fileName.contains("/") && !fileName.contains("..") else { continue }
            activeNames.insert(fileName)
            let lower = fileName.lowercased()
            let shouldInjectJS = !nonJSScriptNames.contains(fileName)
                && (lower.hasSuffix(".js") || lower.hasSuffix(".mjs") || lower.hasSuffix(".cjs"))
            let finalText = shouldInjectJS
                ? injectJSHeader(jsPrefix, into: rawContent)
                : rawContent
            let targetURL = resourcesDir.appendingPathComponent(fileName)
            try? Data(finalText.utf8).write(to: targetURL, options: .atomic)
        }

        // Prune orphaned `att_*` files from uninstalled or updated modules.
        if let existing = try? fm.contentsOfDirectory(at: resourcesDir, includingPropertiesForKeys: nil) {
            for item in existing {
                let name = item.lastPathComponent
                if name.hasPrefix("att_") && !activeNames.contains(name) {
                    try? fm.removeItem(at: item)
                }
            }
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
