import CryptoKit
import Foundation
import Network
import Security

/// Cryptographic & validation primitives for local-network (LAN) audio offloading between
/// iPhone/Watch and Mac. Zero cloud servers.
///
/// Security model (Defense in Depth):
/// 1. Transport layer: TLS-PSK (`TLS_PSK_WITH_AES_256_GCM_SHA384`) using a 256-bit key derived
///    from a user pairing code stored only in the device Keychain. Provides BOTH encryption on the
///    wire AND mutual authentication (rogue clients cannot connect to Mac; spoofed `_aear._tcp`
///    servers on public Wi-Fi cannot receive audio from iPhone).
/// 2. Application layer: HMAC-SHA256 request signing over metadata + SHA-256(body), timestamp window
///    (±120 s), and nonce replay cache.
/// 3. Input validation: strict audio extension allowlist (`m4a`/`wav`/`caf`), audio file magic-byte
///    inspection, 32 MB body cap, 8 KB header cap, and anonymized Bonjour fingerprint (`A-ear-XXXX`).
public enum LanSecurity {
    public static let keychainAccount = "lan_sync_pairing_code_v1"
    public static let pskIdentity = "aear-lan-psk-v1"
    public static let maxUploadBytes = 32 * 1024 * 1024 // 32 MB (~2+ hours of 24kbps AAC)
    public static let maxHeaderBytes = 8 * 1024
    public static let maxClockSkewSeconds: Int64 = 120
    public static let allowedExtensions: Set<String> = ["m4a", "wav", "caf"]

    /// Generates a fresh 128-bit random pairing code formatted as `AEAR-XXXX-XXXX-XXXX-XXXX-XXXX-XXXX-XXXX-XXXX`
    /// (32 uppercase hex chars = 128 bits of entropy).
    public static func generatePairingCode() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let hex = bytes.map { String(format: "%02X", $0) }.joined()
        var groups: [String] = ["AEAR"]
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 4, limitedBy: hex.endIndex) ?? hex.endIndex
            groups.append(String(hex[idx..<next]))
            idx = next
        }
        return groups.joined(separator: "-")
    }

    /// URI encoded inside Mac's pairing QR code so iPhone can scan & pair in one tap.
    public static func pairingURI(for pairingCode: String) -> String {
        "aear://pair?code=\(pairingCode)"
    }

    /// Normalizes user-entered pairing codes or scanned `aear://pair?code=...` URIs.
    /// Returns canonical `AEAR-XXXX-...` form or `nil` if invalid.
    public static func normalizePairingCode(_ raw: String) -> String? {
        var source = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: source),
           url.scheme?.lowercased() == "aear",
           let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let codeParam = comps.queryItems?.first(where: { $0.name == "code" })?.value {
            source = codeParam
        }
        let cleaned = source
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
        let hex: String
        if cleaned.hasPrefix("AEAR") {
            hex = String(cleaned.dropFirst(4))
        } else {
            hex = cleaned
        }
        guard hex.count == 32, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        var groups: [String] = ["AEAR"]
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 4, limitedBy: hex.endIndex) ?? hex.endIndex
            groups.append(String(hex[idx..<next]))
            idx = next
        }
        return groups.joined(separator: "-")
    }

    /// Loads the pairing code from Keychain, or generates and persists a new one (Mac side).
    public static func loadOrCreatePairingCode() -> String {
        if let existing = KeychainSecret.load(account: keychainAccount),
           let normalized = normalizePairingCode(existing) {
            return normalized
        }
        let fresh = generatePairingCode()
        KeychainSecret.save(fresh, account: keychainAccount)
        return fresh
    }

    /// Derives a 256-bit pre-shared key (PSK) for TLS from the pairing code.
    public static func derivePSK(from pairingCode: String) -> Data {
        let input = Data("aear-tls-psk-v1:\(pairingCode)".utf8)
        return Data(SHA256.hash(data: input))
    }

    /// Derives an independent 256-bit HMAC key for application-layer request signing.
    public static func deriveHMACKey(from pairingCode: String) -> SymmetricKey {
        let input = Data("aear-http-hmac-v1:\(pairingCode)".utf8)
        return SymmetricKey(data: Data(SHA256.hash(data: input)))
    }

    /// Short 4-hex-char public fingerprint derived from the pairing code so Bonjour advertises
    /// `A-ear-XXXX` instead of leaking the Mac's hostname, and iPhone only connects to its own Mac.
    public static func fingerprint(for pairingCode: String) -> String {
        let digest = SHA256.hash(data: Data("aear-bonjour-fp-v1:\(pairingCode)".utf8))
        return digest.prefix(2).map { String(format: "%02X", $0) }.joined()
    }

    public static func serviceName(for pairingCode: String) -> String {
        "A-ear-\(fingerprint(for: pairingCode))"
    }

    /// Builds `NWParameters` configured with TLS-PSK (`TLS_PSK_WITH_AES_256_GCM_SHA384`).
    public static func makeTLSParameters(pairingCode: String) -> NWParameters {
        let tlsOptions = NWProtocolTLS.Options()
        let secOptions = tlsOptions.securityProtocolOptions
        let pskBytes = derivePSK(from: pairingCode)
        let pskDispatch = pskBytes.withUnsafeBytes { DispatchData(bytes: $0) }
        let idDispatch = Data(pskIdentity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }

        sec_protocol_options_add_pre_shared_key(secOptions, pskDispatch as __DispatchData, idDispatch as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(
            secOptions,
            tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_256_GCM_SHA384))!
        )
        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(secOptions, .TLSv12)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.enableKeepalive = true
        tcpOptions.connectionTimeout = 10

        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        params.includePeerToPeer = true
        return params
    }

    /// Computes lowercase hex HMAC-SHA256 signature over request metadata and body digest.
    public static func signRequest(
        pairingCode: String,
        method: String,
        path: String,
        timestamp: String,
        nonce: String,
        startMS: String,
        durationMS: String,
        fileExt: String,
        body: Data
    ) -> String {
        let bodyHash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let canonical = [method, path, timestamp, nonce, startMS, durationMS, fileExt, bodyHash].joined(separator: "\n")
        let key = deriveHMACKey(from: pairingCode)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(canonical.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    /// Constant-time comparison of two hex signature strings.
    public static func verifySignature(_ provided: String, expected: String) -> Bool {
        let a = Array(provided.lowercased().utf8)
        let b = Array(expected.lowercased().utf8)
        guard a.count == b.count, !a.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    /// Validates that the file extension is allowlisted and the payload starts with valid audio
    /// container magic bytes (rejects scripts, binaries, or arbitrary non-audio payloads).
    public static func isValidAudio(data: Data, fileExtension: String) -> Bool {
        let ext = fileExtension.lowercased()
        guard allowedExtensions.contains(ext), data.count >= 12 else { return false }
        switch ext {
        case "m4a":
            // ISO Base Media File Format: bytes 4..7 == "ftyp"
            return data[4] == 0x66 && data[5] == 0x74 && data[6] == 0x79 && data[7] == 0x70
        case "caf":
            // Apple Core Audio Format: bytes 0..3 == "caff"
            return data[0] == 0x63 && data[1] == 0x61 && data[2] == 0x66 && data[3] == 0x66
        case "wav":
            // RIFF WAVE: bytes 0..3 == "RIFF" and 8..11 == "WAVE"
            return data[0] == 0x52 && data[1] == 0x49 && data[2] == 0x46 && data[3] == 0x46
                && data[8] == 0x57 && data[9] == 0x41 && data[10] == 0x56 && data[11] == 0x45
        default:
            return false
        }
    }
}

/// Decides whether an incoming Watch/iPhone chunk uploaded over LAN should be indexed on Mac,
/// ignored as an idempotent re-upload, or skipped because Mac already recorded the same time span.
public enum LanChunkDeduplicator {
    public enum Decision: Equatable, Sendable {
        case accept
        case duplicate(existingID: Int64?)
        case overlapped(coverageRatio: Double)
    }

    public static func evaluate(
        startMS: Int64,
        durationMS: Int64,
        deviceName: String,
        existingChunks: [ChunkRecord],
        overlapThreshold: Double = 0.60
    ) -> Decision {
        let dur = max(durationMS, 1)
        let endMS = startMS + dur

        // 1. Idempotent retry from the same device (e.g. network hiccup or catch-up retry).
        for chunk in existingChunks {
            if chunk.deviceName == deviceName,
               abs(chunk.startMS - startMS) <= 2_000,
               abs(chunk.durationMS - dur) <= 5_000 {
                return .duplicate(existingID: chunk.id)
            }
        }

        // 2. Union of intervals already recorded on Mac overlapping [startMS, endMS].
        var intervals: [(Int64, Int64)] = []
        for chunk in existingChunks {
            let cStart = max(startMS, chunk.startMS)
            let cEnd = min(endMS, chunk.startMS + max(chunk.durationMS, 0))
            if cEnd > cStart {
                intervals.append((cStart, cEnd))
            }
        }
        guard !intervals.isEmpty else { return .accept }

        intervals.sort { $0.0 < $1.0 }
        var coveredMS: Int64 = 0
        var curStart = intervals[0].0
        var curEnd = intervals[0].1
        for (s, e) in intervals.dropFirst() {
            if s <= curEnd {
                curEnd = max(curEnd, e)
            } else {
                coveredMS += (curEnd - curStart)
                curStart = s
                curEnd = e
            }
        }
        coveredMS += (curEnd - curStart)

        let ratio = Double(coveredMS) / Double(dur)
        if ratio >= overlapThreshold {
            return .overlapped(coverageRatio: ratio)
        }
        return .accept
    }
}
