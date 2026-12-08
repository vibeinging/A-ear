import AearCore
import Foundation
import Network

/// Hardened local-network HTTPS-over-TLS-PSK server advertised via Bonjour (`_aear._tcp`) so only
/// the user's paired iPhone/Watch can offload audio chunks directly to this Mac over local Wi-Fi.
///
/// Security controls:
/// - Transport: TLS-PSK (`TLS_PSK_WITH_AES_256_GCM_SHA384`) mutual authentication & encryption.
/// - Privacy: Bonjour advertises an anonymized fingerprint (`A-ear-XXXX`), never the Mac hostname.
/// - Auth & anti-replay: HMAC-SHA256 signature over metadata + SHA-256(body), ±120 s timestamp
///   window, and in-memory nonce replay cache.
/// - DoS & injection defense: max 4 concurrent connections, 15 s connection timeout, 8 KB header
///   limit, 32 MB body limit, strict audio extension allowlist (`m4a`/`wav`/`caf`), and audio
///   container magic-byte validation.
public final class LanSyncServer: @unchecked Sendable {
    public static let bonjourType = "_aear._tcp"

    public struct IncomingChunk: Sendable {
        public var fileURL: URL
        public var startMS: Int64
        public var durationMS: Int64
        public var day: String
        public var deviceName: String
        public var byteCount: Int64

        public init(fileURL: URL, startMS: Int64, durationMS: Int64, day: String, deviceName: String, byteCount: Int64) {
            self.fileURL = fileURL
            self.startMS = startMS
            self.durationMS = durationMS
            self.day = day
            self.deviceName = deviceName
            self.byteCount = byteCount
        }
    }

    private let queue = DispatchQueue(label: "com.four.aear.lan-sync", qos: .utility)
    private let destinationRoot: @Sendable (Int64) -> URL
    private let isRecordingProvider: @Sendable () -> Bool
    private let onChunk: @Sendable (IncomingChunk) -> Void
    private let pairingCode: String
    private let advertiseBonjour: Bool
    private var listener: NWListener?
    private var activeConnections = 0
    private let maxConcurrentConnections = 4
    private var seenNonces: [String: Int64] = [:]

    public private(set) var listeningPort: UInt16?

    public init(
        pairingCode: String,
        advertiseBonjour: Bool = true,
        isRecordingProvider: @escaping @Sendable () -> Bool = { false },
        destinationRoot: @escaping @Sendable (Int64) -> URL,
        onChunk: @escaping @Sendable (IncomingChunk) -> Void
    ) {
        self.pairingCode = pairingCode
        self.advertiseBonjour = advertiseBonjour
        self.isRecordingProvider = isRecordingProvider
        self.destinationRoot = destinationRoot
        self.onChunk = onChunk
    }

    public func start(onReady: (@Sendable (UInt16) -> Void)? = nil) {
        stop()
        let params = LanSecurity.makeTLSParameters(pairingCode: pairingCode)
        guard let listener = try? NWListener(using: params) else { return }
        if advertiseBonjour {
            listener.service = NWListener.Service(
                name: LanSecurity.serviceName(for: pairingCode),
                type: Self.bonjourType
            )
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            if case .ready = state, let port = listener?.port?.rawValue {
                self?.listeningPort = port
                onReady?(port)
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        listeningPort = nil
    }

    // MARK: - Hardened HTTP/1.1 over TLS-PSK

    private func handleConnection(_ connection: NWConnection) {
        guard activeConnections < maxConcurrentConnections else {
            connection.cancel()
            return
        }
        activeConnections += 1

        var closed = false
        let closeOnce: () -> Void = { [weak self] in
            guard !closed else { return }
            closed = true
            connection.cancel()
            self?.activeConnections = max(0, (self?.activeConnections ?? 1) - 1)
        }

        // 15-second hard deadline per connection prevents slowloris / stalled sockets.
        let timeout = DispatchWorkItem { closeOnce() }
        queue.asyncAfter(deadline: .now() + 15, execute: timeout)

        connection.stateUpdateHandler = { state in
            if case .failed = state {
                timeout.cancel()
                closeOnce()
            } else if case .cancelled = state {
                timeout.cancel()
                closeOnce()
            }
        }

        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data(), timeout: timeout, closeOnce: closeOnce)
    }

    private func receiveRequest(
        on connection: NWConnection,
        buffer: Data,
        timeout: DispatchWorkItem,
        closeOnce: @escaping () -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else {
                timeout.cancel()
                closeOnce()
                return
            }
            if error != nil {
                timeout.cancel()
                closeOnce()
                return
            }

            var acc = buffer
            if let data, !data.isEmpty {
                acc.append(data)
            }

            // Hard cap before header parsing to prevent memory exhaustion.
            if acc.count > LanSecurity.maxHeaderBytes + LanSecurity.maxUploadBytes {
                self.sendResponse(connection, status: "413 Payload Too Large", body: Data(#"{"ok":false}"#.utf8), timeout: timeout, closeOnce: closeOnce)
                return
            }

            let separator = Data("\r\n\r\n".utf8)
            if let headerRange = acc.range(of: separator) {
                if headerRange.lowerBound > LanSecurity.maxHeaderBytes {
                    self.sendResponse(connection, status: "431 Request Header Fields Too Large", body: Data(#"{"ok":false}"#.utf8), timeout: timeout, closeOnce: closeOnce)
                    return
                }
                let headerData = acc[..<headerRange.lowerBound]
                let headerText = String(decoding: headerData, as: UTF8.self)
                let lines = headerText.components(separatedBy: "\r\n")
                let requestLine = lines.first ?? ""
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[key] = val
                    }
                }
                let contentLength = Int(headers["content-length"] ?? "0") ?? -1
                if contentLength < 0 || contentLength > LanSecurity.maxUploadBytes {
                    self.sendResponse(connection, status: "413 Payload Too Large", body: Data(#"{"ok":false}"#.utf8), timeout: timeout, closeOnce: closeOnce)
                    return
                }

                let bodyStart = headerRange.upperBound
                let bodyLength = acc.count - bodyStart
                if bodyLength >= contentLength {
                    let body = acc[bodyStart..<(bodyStart + contentLength)]
                    self.dispatch(
                        requestLine: requestLine,
                        headers: headers,
                        body: Data(body),
                        connection: connection,
                        timeout: timeout,
                        closeOnce: closeOnce
                    )
                    return
                }
            } else if acc.count > LanSecurity.maxHeaderBytes {
                self.sendResponse(connection, status: "431 Request Header Fields Too Large", body: Data(#"{"ok":false}"#.utf8), timeout: timeout, closeOnce: closeOnce)
                return
            }

            if isComplete {
                timeout.cancel()
                closeOnce()
            } else {
                self.receiveRequest(on: connection, buffer: acc, timeout: timeout, closeOnce: closeOnce)
            }
        }
    }

    private func dispatch(
        requestLine: String,
        headers: [String: String],
        body: Data,
        connection: NWConnection,
        timeout: DispatchWorkItem,
        closeOnce: @escaping () -> Void
    ) {
        let parts = requestLine.split(separator: " ")
        let method = parts.first.map(String.init) ?? ""
        let path = parts.dropFirst().first.map(String.init) ?? ""

        // Minimal authenticated health probe (already protected by TLS-PSK).
        if method == "GET", path == "/health" {
            let rec = isRecordingProvider() ? "true" : "false"
            sendResponse(connection, status: "200 OK", body: Data(#"{"ok":true,"recording":\#(rec)}"#.utf8), timeout: timeout, closeOnce: closeOnce)
            return
        }

        if method == "POST", path == "/upload" {
            guard !body.isEmpty, body.count <= LanSecurity.maxUploadBytes else {
                sendResponse(connection, status: "413 Payload Too Large", body: Data(#"{"ok":false,"error":"size"}"#.utf8), timeout: timeout, closeOnce: closeOnce)
                return
            }

            // 1. Verify timestamp window, nonce uniqueness, and HMAC-SHA256 signature.
            let tsStr = headers["x-timestamp"] ?? ""
            let nonce = headers["x-nonce"] ?? ""
            let sig = headers["x-signature"] ?? ""
            let startMSStr = headers["x-start-ms"] ?? ""
            let durationMSStr = headers["x-duration-ms"] ?? ""
            let extRaw = (headers["x-file-ext"] ?? "").lowercased()

            guard let ts = Int64(tsStr),
                  nonce.count >= 16, nonce.count <= 64,
                  let startMS = Int64(startMSStr),
                  let rawDurationMS = Int64(durationMSStr) else {
                sendResponse(connection, status: "401 Unauthorized", body: Data(#"{"ok":false,"error":"headers"}"#.utf8), timeout: timeout, closeOnce: closeOnce)
                return
            }

            let nowSec = Int64(Date().timeIntervalSince1970)
            guard abs(nowSec - ts) <= LanSecurity.maxClockSkewSeconds else {
                sendResponse(connection, status: "401 Unauthorized", body: Data(#"{"ok":false,"error":"timestamp"}"#.utf8), timeout: timeout, closeOnce: closeOnce)
                return
            }

            pruneNonces(nowSec: nowSec)
            guard seenNonces[nonce] == nil else {
                sendResponse(connection, status: "401 Unauthorized", body: Data(#"{"ok":false,"error":"replay"}"#.utf8), timeout: timeout, closeOnce: closeOnce)
                return
            }

            let expectedSig = LanSecurity.signRequest(
                pairingCode: pairingCode,
                method: method,
                path: path,
                timestamp: tsStr,
                nonce: nonce,
                startMS: startMSStr,
                durationMS: durationMSStr,
                fileExt: extRaw,
                body: body
            )
            guard LanSecurity.verifySignature(sig, expected: expectedSig) else {
                sendResponse(connection, status: "401 Unauthorized", body: Data(#"{"ok":false,"error":"signature"}"#.utf8), timeout: timeout, closeOnce: closeOnce)
                return
            }
            seenNonces[nonce] = nowSec

            // 2. Validate allowlisted audio extension + container magic bytes.
            guard LanSecurity.isValidAudio(data: body, fileExtension: extRaw) else {
                sendResponse(connection, status: "415 Unsupported Media Type", body: Data(#"{"ok":false,"error":"audio_format"}"#.utf8), timeout: timeout, closeOnce: closeOnce)
                return
            }

            // 3. Derive storage path strictly from server-side DayTime (never trust client path).
            let durationMS = max(rawDurationMS, 1_000)
            let day = DayTime.dayKey(forMS: startMS)
            let rawDevice = headers["x-device"]?.removingPercentEncoding ?? "Apple Watch"
            let cleanDevice = String(rawDevice.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint && $0.value >= 0x20 }.prefix(64))
            let deviceName = cleanDevice.isEmpty ? "Apple Watch" : cleanDevice

            let folder = destinationRoot(startMS)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let stem = DayTime.chunkFileStem(forMS: startMS)
                var url = folder.appendingPathComponent("\(stem).\(extRaw)")
                var suffix = 1
                while FileManager.default.fileExists(atPath: url.path) {
                    url = folder.appendingPathComponent("\(stem)-\(suffix).\(extRaw)")
                    suffix += 1
                }
                try body.write(to: url, options: .atomic)
                onChunk(IncomingChunk(
                    fileURL: url,
                    startMS: startMS,
                    durationMS: durationMS,
                    day: day,
                    deviceName: deviceName,
                    byteCount: Int64(body.count)
                ))
                sendResponse(connection, status: "200 OK", body: Data(#"{"ok":true}"#.utf8), timeout: timeout, closeOnce: closeOnce)
            } catch {
                sendResponse(connection, status: "500 Internal Server Error", body: Data(#"{"ok":false}"#.utf8), timeout: timeout, closeOnce: closeOnce)
            }
            return
        }

        sendResponse(connection, status: "404 Not Found", body: Data(#"{"ok":false}"#.utf8), timeout: timeout, closeOnce: closeOnce)
    }

    private func pruneNonces(nowSec: Int64) {
        let cutoff = nowSec - (LanSecurity.maxClockSkewSeconds * 2)
        seenNonces = seenNonces.filter { $0.value >= cutoff }
    }

    private func sendResponse(
        _ connection: NWConnection,
        status: String,
        body: Data,
        timeout: DispatchWorkItem,
        closeOnce: @escaping () -> Void
    ) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in
            timeout.cancel()
            closeOnce()
        })
    }
}
