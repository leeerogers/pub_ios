import Foundation
import Network

/// Ephemeral loopback HTTP server (`127.0.0.1:<ephemeral>`) that serves an Apple `.mobileconfig`
/// Root Certificate profile so Safari can trigger iOS's native one-tap "Profile Downloaded" installation prompt.
final class LocalCertServer {
    static let shared = LocalCertServer()

    private var listener: NWListener?
    private var activePort: UInt16 = 0
    private var currentCertInfo: ConcordMitmCertificateInfo?
    private var autoStopWorkItem: DispatchWorkItem?
    private let queue = DispatchQueue(label: "app.concord.ios.certserver")

    private init() {}

    func startServing(certificate: ConcordMitmCertificateInfo) async throws -> URL {
        currentCertInfo = certificate

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.stopInternal()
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
                            if !resumed, let assignedPort = nwListener.port?.rawValue, assignedPort > 0 {
                                resumed = true
                                self?.activePort = assignedPort
                                continuation.resume(returning: assignedPort)
                            }
                        case .failed(let err):
                            if !resumed {
                                resumed = true
                                continuation.resume(throwing: err)
                            }
                            self?.stopInternal()
                        default:
                            break
                        }
                    }

                    self.listener = nwListener
                    nwListener.start(queue: self.queue)

                    let stopTask = DispatchWorkItem { [weak self] in
                        self?.stopInternal()
                    }
                    self.autoStopWorkItem = stopTask
                    self.queue.asyncAfter(deadline: .now() + 180, execute: stopTask)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        guard let url = URL(string: "http://127.0.0.1:\(port)/concord-mitm-ca.mobileconfig") else {
            throw URLError(.badURL)
        }
        return url
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self else {
                connection.cancel()
                return
            }
            let reqText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let firstLine = reqText.components(separatedBy: "\r\n").first ?? ""

            guard let cert = self.currentCertInfo else {
                self.sendHTTPResponse(
                    on: connection,
                    status: "404 Not Found",
                    contentType: "text/plain; charset=utf-8",
                    filename: nil,
                    body: Data("MITM CA not generated".utf8)
                )
                return
            }

            if firstLine.contains("/concord-ca.crt") {
                let derOrPem = Self.pemToDER(cert.pem) ?? Data(cert.pem.utf8)
                self.sendHTTPResponse(
                    on: connection,
                    status: "200 OK",
                    contentType: "application/x-x509-ca-cert",
                    filename: "Concord-MITM-CA.crt",
                    body: derOrPem
                )
            } else {
                let mobileconfig = Self.buildMobileConfig(for: cert)
                self.sendHTTPResponse(
                    on: connection,
                    status: "200 OK",
                    contentType: "application/x-apple-aspen-config",
                    filename: "Concord-MITM-CA.mobileconfig",
                    body: mobileconfig
                )
            }
        }
    }

    private func sendHTTPResponse(
        on connection: NWConnection,
        status: String,
        contentType: String,
        filename: String?,
        body: Data
    ) {
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        if let filename {
            header += "Content-Disposition: attachment; filename=\"\(filename)\"\r\n"
        }
        header += "Content-Length: \(body.count)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "Connection: close\r\n\r\n"

        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func stopInternal() {
        autoStopWorkItem?.cancel()
        autoStopWorkItem = nil
        listener?.cancel()
        listener = nil
        activePort = 0
    }

    static func pemToDER(_ pem: String) -> Data? {
        let base64Body = pem
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("-----") }
            .joined()
        return Data(base64Encoded: base64Body)
    }

    static func buildMobileConfig(for cert: ConcordMitmCertificateInfo) -> Data {
        let derData = pemToDER(cert.pem) ?? Data(cert.pem.utf8)
        let certBase64 = derData.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        let shortFP = String(cert.fingerprint.prefix(16)).uppercased()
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
