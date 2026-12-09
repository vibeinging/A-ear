import CryptoKit
import Foundation

/// Parsed semantic version supporting tags like `v0.1.0`, `1.0`, and `0.2.1-beta.1`.
public struct SemanticVersion: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public var major: Int
    public var minor: Int
    public var patch: Int
    public var prerelease: String?

    public init(major: Int, minor: Int = 0, patch: Int = 0, prerelease: String? = nil) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        self.prerelease = prerelease
    }

    public init?(parsing raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        // Strip build metadata (+...) if present.
        if let plusIdx = trimmed.firstIndex(of: "+") {
            trimmed = String(trimmed[..<plusIdx])
        }

        let corePart: String
        let prereleasePart: String?
        if let dashIdx = trimmed.firstIndex(of: "-") {
            corePart = String(trimmed[..<dashIdx])
            let pre = String(trimmed[trimmed.index(after: dashIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            prereleasePart = pre.isEmpty ? nil : pre
        } else {
            corePart = trimmed
            prereleasePart = nil
        }

        let parts = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 3 else { return nil }

        var nums: [Int] = []
        for part in parts {
            guard !part.isEmpty, let n = Int(part), n >= 0 else { return nil }
            nums.append(n)
        }

        self.major = nums[0]
        self.minor = nums.count > 1 ? nums[1] : 0
        self.patch = nums.count > 2 ? nums[2] : 0
        self.prerelease = prereleasePart
    }

    public var description: String {
        let base = "\(major).\(minor).\(patch)"
        if let prerelease, !prerelease.isEmpty {
            return "\(base)-\(prerelease)"
        }
        return base
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return false
        case (_?, nil):
            // Prerelease < stable release of the same major.minor.patch.
            return true
        case (nil, _?):
            return false
        case (let l?, let r?):
            return comparePrerelease(l, r)
        }
    }

    private static func comparePrerelease(_ lhs: String, _ rhs: String) -> Bool {
        let lParts = lhs.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let rParts = rhs.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        for (l, r) in zip(lParts, rParts) {
            if l == r { continue }
            switch (Int(l), Int(r)) {
            case (let li?, let ri?):
                return li < ri
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return l < r
            }
        }
        return lParts.count < rParts.count
    }
}

/// Metadata for a published GitHub Release containing a macOS `.dmg` installer.
public struct GitHubReleaseInfo: Equatable, Sendable {
    public var tagName: String
    public var version: SemanticVersion
    public var title: String
    public var notes: String
    public var htmlURL: URL
    public var publishedAt: String?
    public var dmgAssetName: String
    public var dmgDownloadURL: URL
    public var dmgByteCount: Int64
    public var sha256DownloadURL: URL?

    public init(
        tagName: String,
        version: SemanticVersion,
        title: String,
        notes: String,
        htmlURL: URL,
        publishedAt: String? = nil,
        dmgAssetName: String,
        dmgDownloadURL: URL,
        dmgByteCount: Int64,
        sha256DownloadURL: URL? = nil
    ) {
        self.tagName = tagName
        self.version = version
        self.title = title
        self.notes = notes
        self.htmlURL = htmlURL
        self.publishedAt = publishedAt
        self.dmgAssetName = dmgAssetName
        self.dmgDownloadURL = dmgDownloadURL
        self.dmgByteCount = dmgByteCount
        self.sha256DownloadURL = sha256DownloadURL
    }
}

public enum UpdateCheckResult: Equatable, Sendable {
    case upToDate(current: SemanticVersion, latest: SemanticVersion)
    case updateAvailable(GitHubReleaseInfo)
}

public enum ReleaseUpdateError: Error, LocalizedError, Equatable {
    case invalidRepository(String)
    case httpError(Int, String)
    case invalidResponse(String)
    case noDMGAsset(String)
    case untrustedDownloadHost(String)
    case checksumMismatch(expected: String, actual: String)
    case signatureVerificationFailed(String)
    case installFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidRepository(let repo):
            return "更新仓库配置无效：\(repo)"
        case .httpError(let code, let message):
            let snippet = message.trimmingCharacters(in: .whitespacesAndNewlines).prefix(180)
            if code == 404 {
                return "GitHub 仓库暂未发布任何 Release 版本"
            }
            return "GitHub 更新接口返回 HTTP \(code)：\(snippet)"
        case .invalidResponse(let detail):
            return "无法解析版本信息：\(detail)"
        case .noDMGAsset(let tag):
            return "版本 \(tag) 未附带 macOS DMG 安装包"
        case .untrustedDownloadHost(let host):
            return "拒绝从非 GitHub 官方域名下载更新：\(host)"
        case .checksumMismatch(let expected, let actual):
            return "安装包 SHA-256 校验失败（期望 \(expected.prefix(12))…，实际 \(actual.prefix(12))…）"
        case .signatureVerificationFailed(let detail):
            return "新版本代码签名校验未通过：\(detail)"
        case .installFailed(let detail):
            return "安装新版本失败：\(detail)"
        }
    }
}

/// Checks GitHub Releases for newer signed DMG builds and verifies SHA-256 checksums.
public enum ReleaseUpdateChecker {
    public static let defaultRepository = "vibeinging/A-ear"

    public static let trustedDownloadHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "uploads.github.com",
    ]

    public static func isTrustedGitHubURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return trustedDownloadHosts.contains(host)
    }

    public static func validatedRepository(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            throw ReleaseUpdateError.invalidRepository(raw)
        }
        let owner = String(parts[0])
        let name = String(parts[1])
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard !owner.isEmpty, !name.isEmpty,
              owner.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              name.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw ReleaseUpdateError.invalidRepository(raw)
        }
        return "\(owner)/\(name)"
    }

    public static func fetchLatest(
        repository: String = defaultRepository,
        currentVersion: String,
        transport: LLMHTTPTransport = URLSessionLLMTransport()
    ) async throws -> UpdateCheckResult {
        let repo = try validatedRepository(repository)
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else {
            throw ReleaseUpdateError.invalidRepository(repository)
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("A-ear/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, http) = try await transport.send(request)
        guard (200...299).contains(http.statusCode) else {
            throw ReleaseUpdateError.httpError(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        return try parseLatestRelease(from: data, currentVersion: currentVersion)
    }

    public static var currentArchitecture: String {
        #if arch(x86_64)
        return "x86_64"
        #elseif arch(arm64)
        return "arm64"
        #else
        return "universal"
        #endif
    }

    public static func parseLatestRelease(
        from data: Data,
        currentVersion: String,
        preferredArchitecture: String? = nil
    ) throws -> UpdateCheckResult {
        guard let current = SemanticVersion(parsing: currentVersion) else {
            throw ReleaseUpdateError.invalidResponse("当前版本号格式无效：\(currentVersion)")
        }
        guard let payload = try? JSONDecoder().decode(GitHubReleasePayload.self, from: data) else {
            throw ReleaseUpdateError.invalidResponse("JSON 结构无效")
        }
        if payload.draft == true {
            throw ReleaseUpdateError.invalidResponse("最新发布为草稿状态")
        }
        guard let latestVersion = SemanticVersion(parsing: payload.tag_name) else {
            throw ReleaseUpdateError.invalidResponse("无法识别版本标签 \(payload.tag_name)")
        }
        guard let htmlURL = URL(string: payload.html_url), isTrustedGitHubURL(htmlURL) else {
            throw ReleaseUpdateError.untrustedDownloadHost(URL(string: payload.html_url)?.host ?? payload.html_url)
        }

        let arch = (preferredArchitecture ?? currentArchitecture).lowercased()
        let dmgAssets = payload.assets.filter { $0.name.lowercased().hasSuffix(".dmg") }
        let isIntelDMG: (GitHubReleasePayload.Asset) -> Bool = { asset in
            let lower = asset.name.lowercased()
            return lower.contains("intel") || lower.contains("x86_64") || lower.contains("x64")
        }
        let isArm64DMG: (GitHubReleasePayload.Asset) -> Bool = { asset in
            let lower = asset.name.lowercased()
            return lower.contains("arm64") || lower.contains("apple-silicon")
        }
        let isUniversalDMG: (GitHubReleasePayload.Asset) -> Bool = { asset in
            !isIntelDMG(asset) && !isArm64DMG(asset)
        }
        let prefersAearPrefix: ([GitHubReleasePayload.Asset]) -> GitHubReleasePayload.Asset? = { list in
            list.first { $0.name.lowercased().hasPrefix("a-ear-") } ?? list.first
        }

        let dmgAsset: GitHubReleasePayload.Asset?
        if arch == "x86_64" || arch == "intel" {
            dmgAsset = prefersAearPrefix(dmgAssets.filter(isIntelDMG))
                ?? prefersAearPrefix(dmgAssets.filter(isUniversalDMG))
                ?? prefersAearPrefix(dmgAssets)
        } else if arch == "arm64" {
            dmgAsset = prefersAearPrefix(dmgAssets.filter(isArm64DMG))
                ?? prefersAearPrefix(dmgAssets.filter(isUniversalDMG))
                ?? prefersAearPrefix(dmgAssets)
        } else {
            dmgAsset = prefersAearPrefix(dmgAssets.filter(isUniversalDMG))
                ?? prefersAearPrefix(dmgAssets)
        }

        guard let dmgAsset else {
            throw ReleaseUpdateError.noDMGAsset(payload.tag_name)
        }
        guard let dmgURL = URL(string: dmgAsset.browser_download_url) else {
            throw ReleaseUpdateError.invalidResponse("DMG 下载地址无效")
        }
        guard isTrustedGitHubURL(dmgURL) else {
            throw ReleaseUpdateError.untrustedDownloadHost(dmgURL.host ?? dmgAsset.browser_download_url)
        }

        // Look for matching `<dmg>.sha256` or fallback `.sha256` asset.
        let exactSHAName = "\(dmgAsset.name).sha256".lowercased()
        let shaAsset = payload.assets.first { $0.name.lowercased() == exactSHAName }
            ?? payload.assets.first { $0.name.lowercased().hasSuffix(".sha256") }

        var shaURL: URL?
        if let shaAsset {
            guard let parsedSHAURL = URL(string: shaAsset.browser_download_url) else {
                throw ReleaseUpdateError.invalidResponse("SHA-256 校验文件地址无效")
            }
            guard isTrustedGitHubURL(parsedSHAURL) else {
                throw ReleaseUpdateError.untrustedDownloadHost(parsedSHAURL.host ?? shaAsset.browser_download_url)
            }
            shaURL = parsedSHAURL
        }

        if latestVersion <= current {
            return .upToDate(current: current, latest: latestVersion)
        }

        let cleanTitle = (payload.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let info = GitHubReleaseInfo(
            tagName: payload.tag_name,
            version: latestVersion,
            title: cleanTitle.isEmpty ? payload.tag_name : cleanTitle,
            notes: (payload.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            htmlURL: htmlURL,
            publishedAt: payload.published_at,
            dmgAssetName: dmgAsset.name,
            dmgDownloadURL: dmgURL,
            dmgByteCount: dmgAsset.size,
            sha256DownloadURL: shaURL
        )
        return .updateAvailable(info)
    }

    /// Streams `fileURL` into SHA-256 and checks whether it matches the first 64-hex token in `expectedText`.
    /// Throws `ReleaseUpdateError.invalidResponse` if no 64-hex digest is found in `expectedText`,
    /// or returns `false` on digest mismatch.
    public static func verifySHA256(fileURL: URL, expectedText: String) throws -> Bool {
        guard let expectedHex = extractSHA256Hex(from: expectedText) else {
            throw ReleaseUpdateError.invalidResponse("SHA-256 校验文件格式无效")
        }
        let actualHex = try computeSHA256Hex(fileURL: fileURL)
        return actualHex == expectedHex
    }

    public static func computeSHA256Hex(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 1 << 20)
            guard !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func extractSHA256Hex(from text: String) -> String? {
        let hexChars = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        for token in text.components(separatedBy: .whitespacesAndNewlines) where token.count == 64 {
            if token.unicodeScalars.allSatisfy({ hexChars.contains($0) }) {
                return token.lowercased()
            }
        }
        return nil
    }

    private struct GitHubReleasePayload: Decodable {
        struct Asset: Decodable {
            var name: String
            var browser_download_url: String
            var size: Int64
        }
        var tag_name: String
        var name: String?
        var body: String?
        var html_url: String
        var draft: Bool?
        var published_at: String?
        var assets: [Asset]
    }
}
