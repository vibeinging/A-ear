import AearCore
import Foundation
import Network
import Security

/// Discovers only the user's paired Mac A-ear on the local Wi-Fi via Bonjour (`_aear._tcp`
/// filtered by pairing fingerprint `A-ear-XXXX`) and uploads Watch/iPhone audio chunks over a
/// mutually authenticated TLS-PSK + HMAC-SHA256 connection. Zero cloud servers.
///
/// If no pairing code is configured, or Mac is offline, `offloadToMac` returns `false` immediately
/// so iPhone falls back to local on-device offline transcription.
@MainActor
final class LanMacClient: ObservableObject {
    static let bonjourType = "_aear._tcp"

    @Published private(set) var isPaired = false
    @Published private(set) var fingerprint: String?
    @Published private(set) var isMacOnline = false
    @Published private(set) var isMacRecording = false
    @Published private(set) var macName: String?
    @Published private(set) var offloadedCount = 0

    var onMacBecameOnline: (() -> Void)?
    var onMacRecordingChanged: ((Bool) -> Void)?

    private let queue = DispatchQueue(label: "com.four.aear.ios.lan-client", qos: .utility)
    private var browser: NWBrowser?
    private var activeEndpoint: NWEndpoint?
    private var pairingCode: String?
    private var healthTimer: Timer?

    init() {
        if let stored = KeychainSecret.load(account: LanSecurity.keychainAccount),
           let normalized = LanSecurity.normalizePairingCode(stored) {
            applyPairing(normalized, persist: false)
        }
    }

    @discardableResult
    func savePairingCode(_ raw: String) -> Bool {
        guard let normalized = LanSecurity.normalizePairingCode(raw) else { return false }
        applyPairing(normalized, persist: true)
        return true
    }

    func unpair() {
        KeychainSecret.delete(account: LanSecurity.keychainAccount)
        pairingCode = nil
        isPaired = false
        fingerprint = nil
        activeEndpoint = nil
        macName = nil
        isMacOnline = false
        setMacRecording(false)
        healthTimer?.invalidate()
        healthTimer = nil
        browser?.cancel()
        browser = nil
    }

    private func applyPairing(_ normalized: String, persist: Bool) {
        if persist {
            KeychainSecret.save(normalized, account: LanSecurity.keychainAccount)
        }
        pairingCode = normalized
        isPaired = true
        fingerprint = LanSecurity.fingerprint(for: normalized)
        startBrowsing()
    }

    func startBrowsing() {
        browser?.cancel()
        browser = nil
        activeEndpoint = nil
        macName = nil
        isMacOnline = false

        guard let code = pairingCode else { return }
        let expectedServiceName = LanSecurity.serviceName(for: code)

        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: Self.bonjourType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            // Only match the exact anonymized service name derived from our pairing key.
            let matched = results.first { result in
                if case .service(let name, _, _, _) = result.endpoint {
                    return name == expectedServiceName
                }
                return false
            }
            let endpoint = matched?.endpoint
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasOnline = self.isMacOnline
                self.activeEndpoint = endpoint
                self.macName = endpoint != nil ? expectedServiceName : nil
                self.isMacOnline = endpoint != nil
                if endpoint != nil {
                    if !wasOnline {
                        self.startHealthPolling()
                        self.onMacBecameOnline?()
                    }
                    await self.refreshMacHealth()
                } else {
                    self.healthTimer?.invalidate()
                    self.healthTimer = nil
                    self.setMacRecording(false)
                }
            }
        }
        b.start(queue: queue)
        browser = b
    }

    /// Uploads a local audio file to the paired online Mac over TLS-PSK + HMAC-SHA256.
    /// Returns `true` if Mac acknowledged receipt (`200 OK`); returns `false` if unpaired,
    /// Mac is offline, or verification/transfer fails so iPhone falls back to local transcription.
    func offloadToMac(fileURL: URL, startMS: Int64, durationMS: Int64, deviceName: String) async -> Bool {
        guard let code = pairingCode,
              let endpoint = activeEndpoint,
              let fileData = try? Data(contentsOf: fileURL),
              !fileData.isEmpty,
              fileData.count <= LanSecurity.maxUploadBytes else {
            return false
        }

        let ext = (fileURL.pathExtension.isEmpty ? "m4a" : fileURL.pathExtension).lowercased()
        guard LanSecurity.isValidAudio(data: fileData, fileExtension: ext) else { return false }

        let encodedDevice = deviceName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "AppleWatch"
        let timestamp = String(Int64(Date().timeIntervalSince1970))
        let nonce = Self.randomNonceHex()
        let startMSStr = String(startMS)
        let durationMSStr = String(max(durationMS, 1_000))
        let signature = LanSecurity.signRequest(
            pairingCode: code,
            method: "POST",
            path: "/upload",
            timestamp: timestamp,
            nonce: nonce,
            startMS: startMSStr,
            durationMS: durationMSStr,
            fileExt: ext,
            body: fileData
        )

        var request = Data()
        let headers = [
            "POST /upload HTTP/1.1",
            "Host: aear.local",
            "Content-Type: application/octet-stream",
            "Content-Length: \(fileData.count)",
            "X-Start-MS: \(startMSStr)",
            "X-Duration-MS: \(durationMSStr)",
            "X-Device: \(encodedDevice)",
            "X-File-Ext: \(ext)",
            "X-Timestamp: \(timestamp)",
            "X-Nonce: \(nonce)",
            "X-Signature: \(signature)",
            "Connection: close",
            "",
            "",
        ].joined(separator: "\r\n")
        request.append(Data(headers.utf8))
        request.append(fileData)

        let ok = await sendTLSHTTP(request, to: endpoint, pairingCode: code)
        if ok { offloadedCount += 1 }
        return ok
    }

    func refreshMacHealth() async {
        guard let code = pairingCode, let endpoint = activeEndpoint else {
            setMacRecording(false)
            return
        }
        let req = Data("GET /health HTTP/1.1\r\nHost: aear.local\r\nConnection: close\r\n\r\n".utf8)
        guard let response = await sendTLSHTTPResponse(req, to: endpoint, pairingCode: code) else {
            return
        }
        let rec = response.contains("\"recording\":true")
        setMacRecording(rec)
    }

    private func startHealthPolling() {
        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshMacHealth()
            }
        }
    }

    private func setMacRecording(_ recording: Bool) {
        guard isMacRecording != recording else { return }
        isMacRecording = recording
        onMacRecordingChanged?(recording)
    }

    private func sendTLSHTTP(_ payload: Data, to endpoint: NWEndpoint, pairingCode: String) async -> Bool {
        guard let text = await sendTLSHTTPResponse(payload, to: endpoint, pairingCode: pairingCode) else {
            return false
        }
        return text.contains("200 OK")
    }

    private func sendTLSHTTPResponse(_ payload: Data, to endpoint: NWEndpoint, pairingCode: String) async -> String? {
        let queue = queue
        return await withCheckedContinuation { continuation in
            let params = LanSecurity.makeTLSParameters(pairingCode: pairingCode)
            let conn = NWConnection(to: endpoint, using: params)
            let lock = NSLock()
            var finished = false
            func finish(_ text: String?) {
                lock.lock()
                if finished { lock.unlock(); return }
                finished = true
                lock.unlock()
                conn.cancel()
                continuation.resume(returning: text)
            }

            // 10-second timeout so iPhone falls back promptly if Mac went to sleep.
            queue.asyncAfter(deadline: .now() + 10) { finish(nil) }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: payload, completion: .contentProcessed { sendErr in
                        if sendErr != nil { finish(nil); return }
                        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, recvErr in
                            if recvErr != nil { finish(nil); return }
                            finish(data.map { String(decoding: $0, as: UTF8.self) })
                        }
                    })
                case .failed, .cancelled:
                    finish(nil)
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
    }

    private static func randomNonceHex() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
