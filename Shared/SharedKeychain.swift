import Foundation
import Security

/// Synchronizes the MITM Root CA (`ca.crt` + `ca.key`), compressed `LaunchConfiguration`,
/// and startup diagnostics between `Concord.app` and `PacketTunnel.appex` via their shared Keychain group.
enum SharedKeychain {
    static let serviceName = "app.concord.ios.shared.storage"
    static let caBundleAccount = "mitm.ca.bundle"
    static let caCertAccount = "mitm.ca.crt"
    static let caKeyAccount = "mitm.ca.key"
    static let launchConfigAccount = "tunnel.launch.config"
    static let lastTunnelErrorAccount = "tunnel.last.startup.error"

    private struct MitmCABundle: Codable {
        let cert: Data
        let key: Data
    }

    private static let accessGroupLock = NSLock()
    private static var cachedAccessGroup: String?

    /// Dynamically discovers the primary keychain access group granted by the active code signature
    /// (`<TeamID>.<BundleID>.shared`). Uses `kSecAttrAccessibleAfterFirstUnlock` + unique probe accounts
    /// and retries on subsequent calls if a locked-device boot temporarily prevented probing.
    static var resolvedAccessGroup: String? {
        accessGroupLock.withLock {
            if let cachedAccessGroup {
                return cachedAccessGroup
            }
            let probeService = "app.concord.ios.prefix-probe"
            let probeAccount = "probe-\(UUID().uuidString)"
            let addQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: probeService,
                kSecAttrAccount as String: probeAccount,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
                kSecValueData as String: Data("1".utf8),
                kSecReturnAttributes as String: true
            ]
            var result: CFTypeRef?
            let status = SecItemAdd(addQuery as CFDictionary, &result)
            let deleteQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: probeService,
                kSecAttrAccount as String: probeAccount
            ]
            SecItemDelete(deleteQuery as CFDictionary)

            if status == errSecSuccess,
               let dict = result as? [String: Any],
               let group = dict[kSecAttrAccessGroup as String] as? String,
               !group.isEmpty {
                cachedAccessGroup = group
                return group
            }
            return nil
        }
    }

    private static func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        if let group = resolvedAccessGroup {
            query[kSecAttrAccessGroup as String] = group
        }
        return query
    }

    @discardableResult
    static func saveData(_ data: Data, account: String) -> Bool {
        let query = baseQuery(account: account)
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttrs as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus != errSecItemNotFound {
            SecItemDelete(query as CFDictionary)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        return addStatus == errSecSuccess
    }

    static func loadData(account: String) -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    static func delete(account: String) {
        let query = baseQuery(account: account)
        SecItemDelete(query as CFDictionary)
    }

    @discardableResult
    static func saveLaunchConfigData(_ data: Data) -> Bool {
        saveData(data, account: launchConfigAccount)
    }

    static func loadLaunchConfigData() -> Data? {
        loadData(account: launchConfigAccount)
    }

    @discardableResult
    static func saveLastTunnelError(_ message: String) -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return saveData(Data(trimmed.utf8), account: lastTunnelErrorAccount)
    }

    static func consumeLastTunnelError() -> String? {
        guard let data = loadData(account: lastTunnelErrorAccount),
              let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        delete(account: lastTunnelErrorAccount)
        return text
    }

    static func clearLastTunnelError() {
        delete(account: lastTunnelErrorAccount)
    }

    @discardableResult
    static func exportMitmCAToKeychain(fromHome homeURL: URL) -> Bool {
        let mitmDir = homeURL.appendingPathComponent("mitm", isDirectory: true)
        let certURL = mitmDir.appendingPathComponent("ca.crt")
        let keyURL = mitmDir.appendingPathComponent("ca.key")
        guard let certData = try? Data(contentsOf: certURL),
              let keyData = try? Data(contentsOf: keyURL),
              !certData.isEmpty,
              !keyData.isEmpty else {
            return false
        }
        let bundle = MitmCABundle(cert: certData, key: keyData)
        if let bundleData = try? JSONEncoder().encode(bundle) {
            return saveData(bundleData, account: caBundleAccount)
        }
        return false
    }

    @discardableResult
    static func restoreMitmCAFromKeychain(toHome homeURL: URL) -> Bool {
        let certData: Data
        let keyData: Data
        if let rawBundle = loadData(account: caBundleAccount),
           let decoded = try? JSONDecoder().decode(MitmCABundle.self, from: rawBundle),
           !decoded.cert.isEmpty,
           !decoded.key.isEmpty {
            certData = decoded.cert
            keyData = decoded.key
        } else if let legacyCert = loadData(account: caCertAccount),
                  let legacyKey = loadData(account: caKeyAccount),
                  !legacyCert.isEmpty,
                  !legacyKey.isEmpty {
            certData = legacyCert
            keyData = legacyKey
        } else {
            return false
        }

        let mitmDir = homeURL.appendingPathComponent("mitm", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: mitmDir, withIntermediateDirectories: true)
            let certURL = mitmDir.appendingPathComponent("ca.crt")
            let keyURL = mitmDir.appendingPathComponent("ca.key")
            let existingCert = try? Data(contentsOf: certURL)
            let existingKey = try? Data(contentsOf: keyURL)
            let protection: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            if existingCert != certData || existingKey != keyData {
                try certData.write(to: certURL, options: protection)
                try keyData.write(to: keyURL, options: protection)
            }
            return true
        } catch {
            return false
        }
    }
}
