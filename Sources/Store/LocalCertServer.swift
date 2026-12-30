import Foundation
import Network
import UIKit

/// Ephemeral loopback HTTP server (`127.0.0.1:<ephemeral>`) that serves an Apple `.mobileconfig`
/// Root Certificate profile so Safari triggers iOS's native one-tap "已下载描述文件" installation prompt.
final class LocalCertServer: @unchecked Sendable {
    static let shared = LocalCertServer()

    private var listener: NWListener?
    private var activePort: UInt16 = 0
    private var currentCertInfo: ConcordMitmCertificateInfo?
    private var currentDER: Data?
    private var autoStopWorkItem: DispatchWorkItem?
    private var bgTaskId: UIBackgroundTaskIdentifier = .invalid
    private let queue = DispatchQueue(label: "app.concord.ios.certserver")

    private init() {}

    func startServing(certificate: ConcordMitmCertificateInfo) async throws -> URL {
        guard let derData = Self.pemToDER(certificate.pem), !derData.isEmpty else {
            throw NSError(
                domain: "app.concord.ios.certserver",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "CA 证书 PEM 内容无效，无法编码为系统描述文件"]
            )
        }

        await beginBackgroundKeepAlive()

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.stopInternal(keepBackgroundTask: true)
                self.currentCertInfo = certificate
                self.currentDER = derData

                do {
                    let params = NWParameters.tcp
                    params.acceptLocalOnly = true
                    let nwListener = try NWListener(using: params, on: .any)
                    var resumed = false

                    nwListener.newConnectionHandler = { [weak self] conn in
                        self?.handleConnection(conn)
                    }

                    nwListener.stateUpdateHandler = { [weak self] state in
                        switch state {
                        case .ready:
                            guard !resumed else { return }
                            resumed = true
                            if let assignedPort = nwListener.port?.rawValue, assignedPort > 0 {
                                self?.activePort = assignedPort
                                continuation.resume(returning: assignedPort)
                            } else {
                                continuation.resume(throwing: URLError(.cannotConnectToHost))
                                self?.stopInternal(keepBackgroundTask: false)
                            }
                        case .failed(let err):
                            if !resumed {
                                resumed = true
                                continuation.resume(throwing: err)
                            }
                            self?.stopInternal(keepBackgroundTask: false)
                        case .cancelled:
                            if !resumed {
                                resumed = true
                                continuation.resume(throwing: CancellationError())
                            }
                        default:
                            break
                        }
                    }

                    self.listener = nwListener
                    nwListener.start(queue: self.queue)

                    let stopTask = DispatchWorkItem { [weak self] in
                        self?.stopInternal(keepBackgroundTask: false)
                    }
                    self.autoStopWorkItem = stopTask
                    self.queue.asyncAfter(deadline: .now() + 180, execute: stopTask)
                } catch {
                    self.stopInternal(keepBackgroundTask: false)
                    continuation.resume(throwing: error)
                }
            }
        }

        guard let url = URL(string: "http://127.0.0.1:\(port)/concord-mitm-ca.mobileconfig") else {
            throw URLError(.badURL)
        }
        return url
    }

    @MainActor
    private func beginBackgroundKeepAlive() {
        endBackgroundKeepAlive()
        bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "ConcordCertProfileServer") { [weak self] in
            self?.queue.async {
                self?.stopInternal(keepBackgroundTask: false)
            }
        }
    }

    @MainActor
    private func endBackgroundKeepAlive() {
        if bgTaskId != .invalid {
            let old = bgTaskId
            bgTaskId = .invalid
            UIApplication.shared.endBackgroundTask(old)
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        readHTTPHeader(on: connection, accumulated: Data())
    }

    private func readHTTPHeader(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }
            var buffer = accumulated
            if let chunk, !chunk.isEmpty {
                buffer.append(chunk)
            }
            let marker = Data("\r\n\r\n".utf8)
            if buffer.range(of: marker) == nil && !isComplete && buffer.count < 16384 {
                self.readHTTPHeader(on: connection, accumulated: buffer)
                return
            }

            let reqText = String(data: buffer, encoding: .utf8) ?? ""
            let firstLine = reqText.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let method = parts.first.map(String.init)?.uppercased() ?? "GET"
            let rawPath = parts.count > 1 ? String(parts[1]) : "/"
            let cleanPath = rawPath.split(separator: "?").first.map(String.init) ?? "/"
            let isHead = (method == "HEAD")

            guard let cert = self.currentCertInfo, let derData = self.currentDER else {
                self.sendHTTPResponse(
                    on: connection,
                    status: "404 Not Found",
                    contentType: "text/plain; charset=utf-8",
                    body: Data("MITM CA not generated".utf8),
                    headOnly: isHead,
                    didServeProfile: false
                )
                return
            }

            if cleanPath == "/concord-ca.crt" {
                self.sendHTTPResponse(
                    on: connection,
                    status: "200 OK",
                    contentType: "application/x-x509-ca-cert",
                    body: derData,
                    headOnly: isHead,
                    didServeProfile: true
                )
            } else if cleanPath == "/concord-mitm-ca.mobileconfig" || cleanPath == "/" {
                let mobileconfig = Self.buildMobileConfig(for: cert, derData: derData)
                self.sendHTTPResponse(
                    on: connection,
                    status: "200 OK",
                    contentType: "application/x-apple-aspen-config",
                    body: mobileconfig,
                    headOnly: isHead,
                    didServeProfile: !isHead
                )
            } else {
                self.sendHTTPResponse(
                    on: connection,
                    status: "404 Not Found",
                    contentType: "text/plain; charset=utf-8",
                    body: Data("Not Found".utf8),
                    headOnly: isHead,
                    didServeProfile: false
                )
            }
        }
    }

    private func sendHTTPResponse(
        on connection: NWConnection,
        status: String,
        contentType: String,
        body: Data,
        headOnly: Bool,
        didServeProfile: Bool
    ) {
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "Connection: close\r\n\r\n"

        var payload = Data(header.utf8)
        if !headOnly {
            payload.append(body)
        }
        connection.send(content: payload, completion: .contentProcessed { [weak self] _ in
            connection.cancel()
            if didServeProfile {
                // Keep server alive briefly in case Safari makes a follow-up fetch, then release background task.
                self?.queue.asyncAfter(deadline: .now() + 8.0) { [weak self] in
                    Task { @MainActor in
                        self?.endBackgroundKeepAlive()
                    }
                }
            }
        })
    }

    private func stopInternal(keepBackgroundTask: Bool) {
        autoStopWorkItem?.cancel()
        autoStopWorkItem = nil
        listener?.cancel()
        listener = nil
        activePort = 0
        if !keepBackgroundTask {
            Task { @MainActor [weak self] in
                self?.endBackgroundKeepAlive()
            }
        }
    }

    static func pemToDER(_ pem: String) -> Data? {
        let base64Body = pem
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("-----") }
            .joined()
        guard !base64Body.isEmpty else { return nil }
        return Data(base64Encoded: base64Body)
    }

    static func buildMobileConfig(for cert: ConcordMitmCertificateInfo, derData: Data) -> Data {
        let certBase64 = derData.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        let hexOnly = cert.fingerprint.filter(\.isHexDigit)
        let shortFP = String((hexOnly.isEmpty ? "CONCORDCA" : hexOnly).prefix(16)).uppercased()
        let certUUID = deterministicUUID(seed: "cert-\(cert.fingerprint)")
        let profileUUID = deterministicUUID(seed: "profile-\(cert.fingerprint)")

        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>PayloadContent</key>
            <array>
                <dict>
                    <key>PayloadCertificateFileName</key>
                    <string>Concord-MITM-CA.cer</string>
                    <key>PayloadContent</key>
                    <data>
        \(certBase64)
                    </data>
                    <key>PayloadDescription</key>
                    <string>用于 Concord 本地 HTTPS MITM 解密与 Surge 模块重写的根证书</string>
                    <key>PayloadDisplayName</key>
                    <string>\(xmlEscape(cert.subject))</string>
                    <key>PayloadIdentifier</key>
                    <string>app.concord.ios.mitm.ca.\(shortFP)</string>
                    <key>PayloadType</key>
                    <string>com.apple.security.root</string>
                    <key>PayloadUUID</key>
                    <string>\(certUUID)</string>
                    <key>PayloadVersion</key>
                    <integer>1</integer>
                </dict>
            </array>
            <key>PayloadDescription</key>
            <string>安装后请前往「设置 → 通用 → 关于本机 → 证书信任设置」开启针对 \(xmlEscape(cert.subject)) 的完全信任。</string>
            <key>PayloadDisplayName</key>
            <string>Concord MITM Root CA (\(shortFP.prefix(8)))</string>
            <key>PayloadIdentifier</key>
            <string>app.concord.ios.mitm.profile.\(shortFP)</string>
            <key>PayloadOrganization</key>
            <string>Concord iOS</string>
            <key>PayloadRemovalDisallowed</key>
            <false/>
            <key>PayloadType</key>
            <string>Configuration</string>
            <key>PayloadUUID</key>
            <string>\(profileUUID)</string>
            <key>PayloadVersion</key>
            <integer>1</integer>
        </dict>
        </plist>
        """
        return Data(xml.utf8)
    }

    private static func xmlEscape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func deterministicUUID(seed: String) -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let utf8 = Array(seed.utf8)
        for (idx, b) in utf8.enumerated() {
            bytes[idx % 16] = bytes[idx % 16] &+ b &+ UInt8((idx * 31) & 0xFF)
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return String(
            format: "%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5],
            bytes[6], bytes[7],
            bytes[8], bytes[9],
            bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        )
    }
}
