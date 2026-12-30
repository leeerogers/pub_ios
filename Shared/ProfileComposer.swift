import Foundation

/// Composes the final Clash/Mihomo YAML profile applied by Concord's engine:
/// 1. Strips host-owned & router-only keys (`external-controller`, `secret`, `ebpf`, `tproxy-port`, etc.),
///    normalizes UTF-8 BOM / `\r` line endings, and cleans YAML document markers (`---` / `...`) and multi-line flow blocks.
/// 2. Optionally synthesizes the top-level `mitm:` section with installed Surge/Loon/QX/Stash modules.
/// 3. Optionally synthesizes the top-level `mesh:` (`mesh.tailscale`) section for Tailnet membership.
enum ProfileComposer {
    private static let hostOwnedTopKeys: Set<String> = [
        "external-controller",
        "secret",
        "external-controller-cors",
        "external-ui",
        "external-ui-name",
        "external-controller-tls",
        "external-controller-unix",
        "external-controller-pipe",
        "redir-port",
        "tproxy-port",
        "routing-mark",
        "interface-name",
        "ebpf",
        "auto-redir"
    ]

    static func compose(
        baseYAML: String,
        routingMode: String,
        enableIPv6: Bool,
        mitm: ManagedMitmSettings,
        modules: [InstalledSurgeModule],
        tailscale: ManagedTailscaleSettings,
        systemVersionString: String
    ) -> String {
        var keysToRemove = hostOwnedTopKeys
        keysToRemove.insert("mode")
        keysToRemove.insert("ipv6")
        keysToRemove.insert("allow-lan")
        if mitm.overrideProfileMitm {
            keysToRemove.insert("mitm")
        }
        if tailscale.overrideProfileMesh {
            keysToRemove.insert("mesh")
        }

        let normalizedBase = normalizeRawText(baseYAML)
        let hasCustomGeoxURL = containsTopLevelKey("geox-url", in: normalizedBase)
        let cleanedBody = stripTopLevelKeys(from: normalizedBase, keysToRemove: keysToRemove)

        var out = ""
        out.append("mode: \(jsonQuoted(routingMode))\n")
        out.append("ipv6: \(enableIPv6 ? "true" : "false")\n")
        out.append("allow-lan: false\n")
        if !hasCustomGeoxURL {
            out.append("geox-url:\n")
            out.append("  mmdb: \"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip-lite.metadb\"\n")
            out.append("  asn: \"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/GeoLite2-ASN.mmdb\"\n")
            out.append("  geosite: \"https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geosite.dat\"\n")
        }
        if !cleanedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out.append(cleanedBody)
            if !out.hasSuffix("\n") {
                out.append("\n")
            }
        }

        if tailscale.overrideProfileMesh && tailscale.enabled {
            out.append(renderMeshSection(tailscale: tailscale))
        }

        if mitm.overrideProfileMitm {
            let hasEnabledModules = modules.contains(where: \.enabled)
            let effectiveEnable = mitm.enableMitm || hasEnabledModules
            out.append(
                renderMitmSection(
                    mitm: mitm,
                    effectiveEnable: effectiveEnable,
                    modules: modules,
                    systemVersionString: systemVersionString
                )
            )
        }

        return out
    }

    static func resolvedTailscaleInboundTCPPorts(
        tailscale: ManagedTailscaleSettings,
        mcp: ManagedMcpSettings
    ) -> [Int] {
        guard tailscale.overrideProfileMesh && tailscale.enabled else { return [] }
        var set = Set(tailscale.extraInboundTCPPorts.filter { (1024...65535).contains($0) })
        if mcp.enabled && mcp.allowPeerAccess && !mcp.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && mcp.exposeToTailnet && (1024...65535).contains(Int(mcp.port)) {
            set.insert(Int(mcp.port))
        }
        return set.sorted()
    }

    static func collectAttachedScripts(
        from modules: [InstalledSurgeModule],
        onlyEnabled: Bool = true
    ) -> (scripts: [String: String], nonJSNames: [String]) {
        var out: [String: String] = [:]
        var nonJS = Set<String>()
        for mod in modules {
            if onlyEnabled && !mod.enabled { continue }
            guard let cached = mod.cachedScripts, !cached.isEmpty else { continue }
            let resourceSpecs = ModuleResourceSupport.extractRemoteResources(from: mod.rawText)
            let nonJSURLs = Set(resourceSpecs.filter { !$0.isJavaScript }.map(\.url))
            for (url, content) in cached where !content.isEmpty {
                let isJS = !nonJSURLs.contains(url)
                let attName = ModuleResourceSupport.attachmentFilename(forURL: url, isJavaScript: isJS)
                out[attName] = content
                if !isJS {
                    nonJS.insert(attName)
                }
            }
        }
        return (out, nonJS.sorted())
    }

    static func normalizeRawText(_ raw: String) -> String {
        var s = raw
        if s.hasPrefix("\u{FEFF}") {
            s.removeFirst()
        }
        s = s.replacingOccurrences(of: "\r\n", with: "\n")
        s = s.replacingOccurrences(of: "\r", with: "\n")
        return s
    }

    static func containsTopLevelKey(_ targetKey: String, in yaml: String) -> Bool {
        let normalized = normalizeRawText(yaml)
        let trimmedAll = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedAll.hasPrefix("{"),
           let data = trimmedAll.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj[targetKey] != nil
        }

        for line in normalized.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if let first = line.first, first == " " || first == "\t" { continue }
            if extractTopLevelKey(from: line)?.key == targetKey {
                return true
            }
        }
        return false
    }

    static func stripTopLevelKeys(from yaml: String, keysToRemove: Set<String>) -> String {
        let normalized = normalizeRawText(yaml)
        let trimmedAll = normalized.trimmingCharacters(in: .whitespacesAndNewlines)

        // If the entire base profile is a valid JSON object (YAML 1.2 subset), strip keys structurally
        // and emit clean top-level YAML blocks so prepended/appended YAML sections never collide with `{...}`.
        if trimmedAll.hasPrefix("{"),
           let data = trimmedAll.data(using: .utf8),
           var jsonObj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for k in keysToRemove {
                jsonObj.removeValue(forKey: k)
            }
            var lines: [String] = []
            for key in jsonObj.keys.sorted() {
                if let val = jsonObj[key],
                   let valData = try? JSONSerialization.data(withJSONObject: val, options: [.fragmentsAllowed]),
                   let valStr = String(data: valData, encoding: .utf8) {
                    lines.append("\(jsonQuoted(key)): \(valStr)")
                }
            }
            return lines.joined(separator: "\n")
        }

        let lines = normalized.components(separatedBy: "\n")
        var result: [String] = []
        var skippingBlock = false
        var skippingFlowDepth = 0

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // If we are inside a multi-line flow collection (`{ ... }` or `[ ... ]`) belonging to a stripped key,
            // keep skipping until bracket depth returns to 0 (even if the closing `}` / `]` is at column 0).
            if skippingFlowDepth > 0 {
                skippingFlowDepth = max(0, skippingFlowDepth + flowBracketDelta(in: line))
                if skippingFlowDepth == 0 {
                    skippingBlock = false
                }
                continue
            }

            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                if !skippingBlock {
                    result.append(line)
                }
                continue
            }

            let firstChar = line.first
            let isIndented = (firstChar == " " || firstChar == "\t")

            if !isIndented {
                // Strip YAML document directives and document boundary markers so `compose` emits a single document.
                if trimmed == "---" || trimmed.hasPrefix("--- ") || trimmed.hasPrefix("---\t") || trimmed.hasPrefix("---#")
                    || trimmed == "..." || trimmed.hasPrefix("... ") || trimmed.hasPrefix("...\t")
                    || trimmed.hasPrefix("%YAML ") || trimmed.hasPrefix("%TAG ") {
                    skippingBlock = false
                    continue
                }

                // YAML sequence item at column 0 (`-` followed by whitespace or end-of-line, NOT `-key: val`)
                if trimmed == "-" || trimmed.hasPrefix("- ") || trimmed.hasPrefix("-\t") {
                    if !skippingBlock {
                        result.append(line)
                    }
                    continue
                }

                if let parsedKey = extractTopLevelKey(from: line) {
                    if keysToRemove.contains(parsedKey.key) {
                        let rhs = parsedKey.rest.trimmingCharacters(in: .whitespaces)
                        let flowDelta = flowBracketDelta(in: rhs)
                        if flowDelta > 0 {
                            skippingFlowDepth = flowDelta
                            skippingBlock = true
                        } else if rhs.isEmpty || rhs.hasPrefix("#") || rhs.hasPrefix("|") || rhs.hasPrefix(">") {
                            // Block mapping / sequence / block scalar continues on indented lines below
                            skippingBlock = true
                        } else {
                            // Complete single-line scalar (e.g. `secret: "abc"`) — don't swallow following top-level comments
                            skippingBlock = false
                        }
                        continue
                    } else {
                        skippingBlock = false
                    }
                } else {
                    skippingBlock = false
                }
            }

            if !skippingBlock {
                result.append(line)
            }
        }

        return result.joined(separator: "\n")
    }

    private static func extractTopLevelKey(from line: String) -> (key: String, rest: String)? {
        var idx = line.startIndex
        while idx < line.endIndex && (line[idx] == " " || line[idx] == "\t") {
            idx = line.index(after: idx)
        }
        guard idx < line.endIndex else { return nil }

        let first = line[idx]
        if first == "\"" || first == "'" {
            let quote = first
            var cur = line.index(after: idx)
            var keyChars = ""
            var closed = false
            while cur < line.endIndex {
                let ch = line[cur]
                if quote == "\"" && ch == "\\" {
                    let next = line.index(after: cur)
                    if next < line.endIndex {
                        keyChars.append(line[next])
                        cur = line.index(after: next)
                        continue
                    }
                } else if quote == "'" && ch == "'" {
                    let next = line.index(after: cur)
                    if next < line.endIndex && line[next] == "'" {
                        keyChars.append("'")
                        cur = line.index(after: next)
                        continue
                    }
                }
                if ch == quote {
                    closed = true
                    cur = line.index(after: cur)
                    break
                }
                keyChars.append(ch)
                cur = line.index(after: cur)
            }
            guard closed, !keyChars.isEmpty else { return nil }
            while cur < line.endIndex && (line[cur] == " " || line[cur] == "\t") {
                cur = line.index(after: cur)
            }
            guard cur < line.endIndex, line[cur] == ":" else { return nil }
            let restStart = line.index(after: cur)
            return (keyChars, String(line[restStart...]))
        }

        guard let colonIdx = line[idx...].firstIndex(of: ":") else { return nil }
        let afterColon = line.index(after: colonIdx)
        if afterColon < line.endIndex {
            let nextChar = line[afterColon]
            guard nextChar == " " || nextChar == "\t" || nextChar == "\r" || nextChar == "\n" else {
                return nil
            }
        }
        let rawKey = line[idx..<colonIdx].trimmingCharacters(in: .whitespaces)
        guard !rawKey.isEmpty else { return nil }
        return (rawKey, String(line[afterColon...]))
    }

    private static func flowBracketDelta(in text: String) -> Int {
        var delta = 0
        var inQuote = false
        var quoteChar: Character = "\""
        var escaped = false

        for ch in text {
            if inQuote {
                if escaped {
                    escaped = false
                    continue
                }
                if quoteChar == "\"" && ch == "\\" {
                    escaped = true
                    continue
                }
                if ch == quoteChar {
                    inQuote = false
                }
                continue
            }
            if ch == "#" {
                break
            }
            if ch == "\"" || ch == "'" {
                inQuote = true
                quoteChar = ch
            } else if ch == "{" || ch == "[" {
                delta += 1
            } else if ch == "}" || ch == "]" {
                delta -= 1
            }
        }
        return delta
    }

    private static func renderMeshSection(tailscale: ManagedTailscaleSettings) -> String {
        var s = "mesh:\n"
        s += "  tailscale:\n"
        s += "    enable: true\n"
        let cleanHost = tailscale.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanHost.isEmpty {
            s += "    hostname: \(jsonQuoted(cleanHost))\n"
        }
        let cleanKey = tailscale.authKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanKey.isEmpty {
            s += "    auth-key: \(jsonQuoted(cleanKey))\n"
        }
        let cleanControl = tailscale.controlURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanControl.isEmpty {
            s += "    control-url: \(jsonQuoted(cleanControl))\n"
        }
        s += "    state-dir: \"tailscale\"\n"
        s += "    ephemeral: \(tailscale.ephemeral ? "true" : "false")\n"
        s += "    accept-routes: \(tailscale.acceptRoutes ? "true" : "false")\n"
        let cleanExit = tailscale.exitNode.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanExit.isEmpty && cleanExit.lowercased() != cleanHost.lowercased() {
            s += "    exit-node: \(jsonQuoted(cleanExit))\n"
            s += "    exit-node-allow-lan-access: \(tailscale.exitNodeAllowLANAccess ? "true" : "false")\n"
        }
        let cleanDialer = tailscale.dialerProxy.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanDialer.isEmpty && cleanDialer.uppercased() != "TAILSCALE" {
            s += "    dialer-proxy: \(jsonQuoted(cleanDialer))\n"
        }
        return s
    }

    private static func renderMitmSection(
        mitm: ManagedMitmSettings,
        effectiveEnable: Bool,
        modules: [InstalledSurgeModule],
        systemVersionString: String
    ) -> String {
        let shouldDecryptTLS = effectiveEnable && mitm.decryptTLS && !mitm.caFingerprint.isEmpty
        var s = "mitm:\n"
        s += "  enable: \(effectiveEnable ? "true" : "false")\n"
        s += "  decrypt-tls: \(shouldDecryptTLS ? "true" : "false")\n"
        s += "  h2: \(mitm.enableH2 ? "true" : "false")\n"
        s += "  skip-server-cert-verify: \(mitm.skipServerCertVerify ? "true" : "false")\n"
        if !mitm.caFingerprint.isEmpty {
            s += "  ca-fingerprint: \(jsonQuoted(mitm.caFingerprint))\n"
        }
        s += "  module-language: \"zh-Hans\"\n"
        if !systemVersionString.isEmpty {
            s += "  module-system-version: \(jsonQuoted(systemVersionString))\n"
        }

        let validHosts = mitm.hostnames
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !validHosts.isEmpty {
            s += "  hostname:\n"
            for host in validHosts {
                s += "    - \(jsonQuoted(host))\n"
            }
        }

        if !modules.isEmpty {
            s += "  modules:\n"
            for mod in modules {
                var synthesizedText = mod.rawText
                var moduleAttachments: [String: String] = [:]
                if let cached = mod.cachedScripts, !cached.isEmpty {
                    let resourceSpecs = ModuleResourceSupport.extractRemoteResources(from: mod.rawText)
                    let nonJSURLs = Set(resourceSpecs.filter { !$0.isJavaScript }.map(\.url))
                    let sortedURLs = cached.keys.sorted { $0.count > $1.count }
                    for url in sortedURLs {
                        guard let scriptBody = cached[url], !scriptBody.isEmpty else { continue }
                        let isJS = !nonJSURLs.contains(url)
                        let attName = ModuleResourceSupport.attachmentFilename(forURL: url, isJavaScript: isJS)
                        let replaced = replaceResourceURLInModuleLines(synthesizedText, targetURL: url, replacement: attName)
                        if replaced != synthesizedText {
                            synthesizedText = replaced
                            moduleAttachments[attName] = attName
                        }
                    }
                }

                s += "    - name: \(jsonQuoted(mod.engineKey))\n"
                s += "      enabled: \(mod.enabled ? "true" : "false")\n"
                s += "      text: \(jsonQuoted(synthesizedText))\n"
                let nonEmptyArgs = mod.arguments.filter { !$0.key.isEmpty }
                if !nonEmptyArgs.isEmpty {
                    s += "      arguments:\n"
                    for key in nonEmptyArgs.keys.sorted() {
                        let val = nonEmptyArgs[key] ?? ""
                        s += "        \(jsonQuoted(key)): \(jsonQuoted(val))\n"
                    }
                }
                if !moduleAttachments.isEmpty {
                    s += "      attachments:\n"
                    for attKey in moduleAttachments.keys.sorted() {
                        let val = moduleAttachments[attKey] ?? attKey
                        s += "        \(jsonQuoted(attKey)): \(jsonQuoted(val))\n"
                    }
                }
            }
        }

        return s
    }

    /// Replaces `targetURL` only on non-comment lines at exact URL token boundaries
    /// (avoiding corrupting `#!homepage` metadata or longer URLs sharing the same prefix).
    private static func replaceResourceURLInModuleLines(
        _ rawText: String,
        targetURL: String,
        replacement: String
    ) -> String {
        let escapedURL = NSRegularExpression.escapedPattern(for: targetURL)
        let pattern = #"((?:script-path|jq-path|mock-data|data)\s*=\s*["']?)"# + escapedURL + #"(?=["'\s,]|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return rawText
        }
        let escapedReplacement = NSRegularExpression.escapedTemplate(for: replacement)
        let lines = normalizeRawText(rawText).components(separatedBy: "\n")
        var outLines: [String] = []
        outLines.reserveCapacity(lines.count)

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") || trimmed.hasPrefix("//") || trimmed.hasPrefix(";") {
                outLines.append(line)
                continue
            }
            let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
            let updated = regex.stringByReplacingMatches(
                in: line,
                options: [],
                range: nsRange,
                withTemplate: "$1\(escapedReplacement)"
            )
            outLines.append(updated)
        }
        return outLines.joined(separator: "\n")
    }

    static func jsonQuoted(_ text: String) -> String {
        if let data = try? JSONEncoder().encode(text),
           let encoded = String(data: data, encoding: .utf8) {
            return encoded
        }
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }
}
