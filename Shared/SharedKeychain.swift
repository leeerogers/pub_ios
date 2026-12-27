import Foundation
import Security

/// Synchronizes the MITM Root CA (`ca.crt` + `ca.key`) between the main Concord app
/// and the `PacketTunnel` Network Extension via their primary shared Keychain access group.
enum SharedKeychain {
    static let serviceName = "app.concord.ios.shared.storage"
    static let caCertAccount = "mitm.ca.crt"
    static let caKeyAccount = "mitm.ca.key"
    static let launchConfigAccount = "tunnel.launch.config"
    static let lastTunnelErrorAccount = "tunnel.last.startup.error"

    /// Dynamically discovers the primary keychain access group granted by the active code signature
    /// (which `Concord.entitlements` and `PacketTunnel.entitlements` both place first as `<TeamID>.<BundleID>.shared`).
    static let resolvedAccessGroup: String? = {
        let probeService = "app.concord.ios.prefix-probe"
        let probeQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: probeService,
            kSecAttrAccount as String: "probe",
            kSecReturnAttributes as String: true
        ]
        var result: CFTypeRef?
        var status = SecItemCopyMatching(probeQuery as CFDictionary, &result)
        if status == errSecItemNotFound {
            var addQuery = probeQuery
            addQuery[kSecValueData as String] = Data("1".utf8)
            status = SecItemAdd(addQuery as CFDictionary, &result)
            let deleteQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: probeService,
                kSecAttrAccount as String: "probe"
            ]
            SecItemDelete(deleteQuery as CFDictionary)
        }
        if status == errSecSuccess,
           let dict = result as? [String: Any],
           let group = dict[kSecAttrAccessGroup as String] as? String,
           !group.isEmpty {
            return group
        }
        return nil
    }()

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
        SecItemDelete(query as CFDictionary)

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        return status == errSecSuccess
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
        let okCert = saveData(certData, account: caCertAccount)
        let okKey = saveData(keyData, account: caKeyAccount)
        return okCert && okKey
    }

    @discardableResult
    static func restoreMitmCAFromKeychain(toHome homeURL: URL) -> Bool {
        guard let certData = loadData(account: caCertAccount),
              let keyData = loadData(account: caKeyAccount),
              !certData.isEmpty,
              !keyData.isEmpty else {
            return false
        }
        let mitmDir = homeURL.appendingPathComponent("mitm", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: mitmDir, withIntermediateDirectories: true)
            let certURL = mitmDir.appendingPathComponent("ca.crt")
            let keyURL = mitmDir.appendingPathComponent("ca.key")
            let existingCert = try? Data(contentsOf: certURL)
            let existingKey = try? Data(contentsOf: keyURL)
            if existingCert != certData || existingKey != keyData {
                try certData.write(to: certURL, options: .atomic)
                try keyData.write(to: keyURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            return true
        } catch {
            return false
        }
    }
}
