import Compression
import Foundation

/// Wire payloads shared between the main Concord SwiftUI app and `PacketTunnelProvider`
/// over `NETunnelProviderProtocol.providerConfiguration` (cold-start persistence) and
/// `NETunnelProviderSession.sendProviderMessage` (live zero-downtime RPC & telemetry).
enum TunnelIPC {
    static let providerConfigPayloadKey = "concord_payload_lzfse"

    struct LaunchConfiguration: Codable, Equatable {
        var profileName: String
        var composedYAML: String
        var selections: [String: String]
        var networkOptions: TunnelNetworkOptions
        var mitmCapture: Bool
        var caFingerprint: String?
    }

    struct RuntimeSnapshot: Codable, Equatable {
        var pid: Int32
        var uptimeSeconds: Int
        var memoryFootprintMB: Double
        var memoryLimitMB: Double
        var traffic: ConcordTrafficSample
        var openConnectionCount: Int
        var activeConnections: [ConcordConnectionItem]
        var recentLogs: [ConcordLogEntry]
        var warnings: [ConcordWarning]
        var lastError: String?
    }

    enum AppRequest: Codable {
        /// Fetch real-time memory, traffic, open connections, logs, and warnings from the extension.
        case snapshot
        /// Hot-reload a newly composed YAML profile (e.g. toggled MITM, Surge module, or profile switch).
        case reloadConfig(LaunchConfiguration)
        /// Forward an arbitrary JSON-RPC 2.0 request to the live Concord core inside `PacketTunnel`.
        case rpc(method: String, paramsJSON: Data)
        /// Sync `ca.crt` + `ca.key` from the shared Keychain into the running tunnel core.
        case reloadMitmCA
        /// Clear buffered log entries held by `PacketTunnelProvider`.
        case clearLogs
    }

    struct AppResponse: Codable {
        var ok: Bool
        var error: String?
        var payload: Data?

        static func success(_ data: Data? = nil) -> AppResponse {
            AppResponse(ok: true, error: nil, payload: data)
        }

        static func failure(_ message: String) -> AppResponse {
            AppResponse(ok: false, error: message, payload: nil)
        }
    }

    // MARK: - Compression for `providerConfiguration`

    static func encodeLaunchConfig(_ config: LaunchConfiguration) throws -> Data {
        let json = try JSONEncoder().encode(config)
        return compress(json) ?? json
    }

    static func decodeLaunchConfig(from data: Data) throws -> LaunchConfiguration {
        if let decompressed = decompress(data),
           let decoded = try? JSONDecoder().decode(LaunchConfiguration.self, from: decompressed) {
            return decoded
        }
        return try JSONDecoder().decode(LaunchConfiguration.self, from: data)
    }

    private static let magicHeader = Data("CLZF".utf8)

    private static func compress(_ input: Data) -> Data? {
        guard !input.isEmpty else { return nil }
        let dstCapacity = input.count + 512
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCapacity)
        defer { dstBuffer.deallocate() }

        let compressedSize = input.withUnsafeBytes { srcRaw -> Int in
            guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(
                dstBuffer,
                dstCapacity,
                srcPtr,
                input.count,
                nil,
                COMPRESSION_LZFSE
            )
        }
        guard compressedSize > 0 else { return nil }
        var out = magicHeader
        var origLenLE = UInt32(input.count).littleEndian
        withUnsafeBytes(of: &origLenLE) { out.append(contentsOf: $0) }
        out.append(dstBuffer, count: compressedSize)
        return out
    }

    private static func decompress(_ input: Data) -> Data? {
        guard input.count > 8, input.prefix(4) == magicHeader else { return nil }
        var origLenLE: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &origLenLE) { dst in
            input.copyBytes(to: dst, from: 4..<8)
        }
        let expectedSize = Int(UInt32(littleEndian: origLenLE))
        guard expectedSize > 0, expectedSize <= 32 * 1024 * 1024 else { return nil }

        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: expectedSize)
        defer { dstBuffer.deallocate() }

        let payload = input.dropFirst(8)
        let decodedSize = payload.withUnsafeBytes { srcRaw -> Int in
            guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_decode_buffer(
                dstBuffer,
                expectedSize,
                srcPtr,
                payload.count,
                nil,
                COMPRESSION_LZFSE
            )
        }
        guard decodedSize == expectedSize else { return nil }
        return Data(bytes: dstBuffer, count: decodedSize)
    }
}
