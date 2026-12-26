import Foundation

/// Composes the final Clash/Mihomo YAML profile applied by Concord's engine:
/// 1. Strips host-owned keys (`external-controller`, `secret`, `external-controller-cors`, `external-ui`, `external-ui-name`)
///    as required by Concord's embedding contract.
/// 2. Optionally replaces the top-level `mitm:` section with the UI-managed MITM configuration and installed
///    Surge (`.sgmodule`), Loon (`.plugin`), Quantumult X, or Stash (`.stoverride`) modules.
enum ProfileComposer {
    private static let hostOwnedTopKeys: Set<String> = [
        "external-controller",
        "secret",
        "external-controller-cors",
        "external-ui",
        "external-ui-name",
        "external-controller-tls",
        "external-controller-unix",
        "external-controller-pipe"
    ]

    static func compose(
        baseYAML: String,
        routingMode: String,
        enableIPv6: Bool,
        mitm: ManagedMitmSettings,
        modules: [InstalledSurgeModule],
        systemVersionString: String
    ) -> String {
        var keysToRemove = hostOwnedTopKeys
        keysToRemove.insert("mode")
        keysToRemove.insert("ipv6")
        if mitm.overrideProfileMitm {
            keysToRemove.insert("mitm")
        }

        let cleanedBody = stripTopLevelKeys(from: baseYAML, keysToRemove: keysToRemove)
        var out = ""
        out.append("mode: \(jsonQuoted(routingMode))\n")
        out.append("ipv6: \(enableIPv6 ? "true" : "false")\n")
        if !cleanedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out.append(cleanedBody)
            if !out.hasSuffix("\n") {
                out.append("\n")
            }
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

    /// Removes specified top-level mapping keys (column 0 `key:` entries) and their indented block children
    /// while leaving every other section (`proxies`, `proxy-groups`, `proxy-providers`, `dns`, `rules`, anchors) untouched.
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
                    // Sequence item at column 0 belongs to the preceding top-level key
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
                s += "    - name: \(jsonQuoted(mod.engineKey))\n"
                s += "      enabled: \(mod.enabled ? "true" : "false")\n"
                s += "      text: \(jsonQuoted(mod.rawText))\n"
                let nonEmptyArgs = mod.arguments.filter { !$0.key.isEmpty }
                if !nonEmptyArgs.isEmpty {
                    s += "      arguments:\n"
                    for key in nonEmptyArgs.keys.sorted() {
                        let val = nonEmptyArgs[key] ?? ""
                        s += "        \(jsonQuoted(key)): \(jsonQuoted(val))\n"
                    }
                }
            }
        }

        return s
    }

    /// Produces a YAML 1.2 / JSON double-quoted scalar safely escaping newlines, quotes, backslashes, and control bytes.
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
