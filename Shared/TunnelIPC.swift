import Compression
import Darwin
import Foundation

enum TunnelIPC {
    static let providerConfigPayloadKey = "concord_payload_lzfse"
    static let providerConfigSha256Key = "concord_payload_sha256"

    struct LaunchConfiguration: Codable, Equatable {
        var profileName: String
        var composedYAML: String
        var selections: [String: String]
        var networkOptions: TunnelNetworkOptions
        var mitmCapture: Bool
        var caFingerprint: String?
        var tailscaleEnabled: Bool
        var tailscaleInboundTCPPorts: [Int]
        var mcpSettings: ManagedMcpSettings
        var attachedScripts: [String: String]? = nil
        var nonJSScriptNames: [String]? = nil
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
        var tailscaleBrief: TailscaleRuntimeBrief?
        var mcpListeningEndpoint: String?
        var mcpCallCount: Int
        var lastError: String?
        var activeRoutingMode: String? = nil
        var activeMTU: Int? = nil
        var activeCongestionController: String? = nil
    }

    enum AppRequest: Codable {
        case snapshot
        case reloadConfigFromKeychain
        case reloadConfig(LaunchConfiguration)
        case rpc(method: String, paramsJSON: Data)
        case reloadMitmCA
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

    private static let magicHeader = Data("CLZF".utf8)
    private static let maxPayloadBytes = 32 * 1024 * 1024

    static func encodeLaunchConfig(_ config: LaunchConfiguration) throws -> Data {
        let json = try JSONEncoder().encode(config)
        return compress(json) ?? json
    }

    static func decodeLaunchConfig(from data: Data) throws -> LaunchConfiguration {
        if data.count > 8 && data.prefix(4) == magicHeader {
            guard let decompressed = decompress(data) else {
                throw NSError(
                    domain: "app.concord.ios.ipc",
                    code: -10,
                    userInfo: [NSLocalizedDescriptionKey: "解压隧道启动配置失败"]
                )
            }
            return try JSONDecoder().decode(LaunchConfiguration.self, from: decompressed)
        }
        return try JSONDecoder().decode(LaunchConfiguration.self, from: data)
    }

    private static func compress(_ input: Data) -> Data? {
        guard !input.isEmpty, input.count <= maxPayloadBytes else { return nil }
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
        guard compressedSize > 0, compressedSize + 8 < input.count else { return nil }
        var out = Data()
        out.reserveCapacity(8 + compressedSize)
        out.append(magicHeader)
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
        guard expectedSize > 0, expectedSize <= maxPayloadBytes else { return nil }

        guard let rawPtr = Darwin.malloc(expectedSize) else { return nil }
        let dstBuffer = rawPtr.assumingMemoryBound(to: UInt8.self)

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
        guard decodedSize == expectedSize else {
            Darwin.free(rawPtr)
            return nil
        }
        return Data(bytesNoCopy: rawPtr, count: decodedSize, deallocator: .free)
    }
}
