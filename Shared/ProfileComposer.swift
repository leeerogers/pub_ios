import Foundation

/// Composes the final Clash/Mihomo YAML profile applied by Concord's engine:
/// 1. Strips host-owned keys (`external-controller`, `secret`, `external-controller-cors`, `external-ui`, `external-ui-name`).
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

        let hasCustomGeoxURL = containsTopLevelKey("geox-url", in: baseYAML)
        let cleanedBody = stripTopLevelKeys(from: baseYAML, keysToRemove: keysToRemove)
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
        guard tailscale.enabled else { return [] }
        var set = Set(tailscale.extraInboundTCPPorts.filter { (2...65535).contains($0) })
        if mcp.enabled && mcp.allowPeerAccess && mcp.exposeToTailnet && mcp.port > 1 {
            set.insert(Int(mcp.port))
        }
        return set.sorted()
    }

    static func collectAttachedScripts(from modules: [InstalledSurgeModule]) -> [String: String] {
        var out: [String: String] = [:]
        for mod in modules {
            guard let cached = mod.cachedScripts else { continue }
            for (url, content) in cached where !content.isEmpty {
                let attName = ModuleResourceSupport.attachmentFilename(forURL: url)
                out[attName] = content
            }
        }
        return out
    }

    static func containsTopLevelKey(_ targetKey: String, in yaml: String) -> Bool {
        let normalized = yaml.replacingOccurrences(of: "\r\n", with: "\n")
        for line in normalized.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if let first = line.first, first == " " || first == "\t" { continue }
            if extractTopLevelKey(from: line) == targetKey {
                return true
            }
        }
        return false
    }

    static func stripTopLevelKeys(from yaml: String, keysToRemove: Set<String>) -> String {
        let normalized = yaml.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var result: [String] = []
        var skippingBlock = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                if !skippingBlock {
                    result.append(line)
                }
                continue
            }

            let firstChar = line.first
            let isIndented = (firstChar == " " || firstChar == "\t")

            if !isIndented {
                if trimmed == "---" || trimmed == "..." {
                    skippingBlock = false
                    result.append(line)
                    continue
                }
                if trimmed.hasPrefix("-") {
                    if !skippingBlock {
                        result.append(line)
                    }
                    continue
                }
                if let keyName = extractTopLevelKey(from: line) {
                    if keysToRemove.contains(keyName) {
                        skippingBlock = true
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

    private static func extractTopLevelKey(from line: String) -> String? {
        guard let colonIdx = line.firstIndex(of: ":") else { return nil }
        let afterColon = line.index(after: colonIdx)
        if afterColon < line.endIndex {
            let nextChar = line[afterColon]
            guard nextChar == " " || nextChar == "\t" || nextChar == "\r" || nextChar == "\n" else {
                return nil
            }
        }
        let rawKey = line[..<colonIdx]
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        return rawKey.isEmpty ? nil : rawKey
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
        if !cleanExit.isEmpty {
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
        var s = "mitm:\n"
        s += "  enable: \(effectiveEnable ? "true" : "false")\n"
        s += "  decrypt-tls: \((mitm.enableMitm && mitm.decryptTLS) ? "true" : "false")\n"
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
                    let sortedURLs = cached.keys.sorted { $0.count > $1.count }
                    for url in sortedURLs {
                        guard let scriptBody = cached[url], !scriptBody.isEmpty,
                              synthesizedText.contains(url) else { continue }
                        let attName = ModuleResourceSupport.attachmentFilename(forURL: url)
                        synthesizedText = synthesizedText.replacingOccurrences(of: url, with: attName)
                        moduleAttachments[attName] = attName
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
