import AearCore
import AppKit
import Foundation

/// Coordinates GitHub Releases update checks, SHA-256 & code-signature verification,
/// and atomic self-replacement of the macOS `.app` bundle.
@MainActor
final class AppUpdateController: ObservableObject {
    enum State: Equatable {
        case idle
        case checking
        case upToDate(checkedAt: Date)
        case available(GitHubReleaseInfo)
        case downloading(GitHubReleaseInfo, progress: Double)
        case installing(GitHubReleaseInfo, step: String)
        case error(String)
    }

    @Published private(set) var state: State = .idle
    @Published var pendingOpenUpdateTab = false
    @Published private(set) var dismissedTag: String? = UserDefaults.standard.string(forKey: "aear.dismissedUpdateTag")

    private let lastCheckKey = "aear.lastUpdateCheckMS"
    private let dismissedTagKey = "aear.dismissedUpdateTag"
    private let checkIntervalMS: Int64 = 6 * 60 * 60 * 1000
    private var activeTask: Task<Void, Never>?
    private var periodicTimer: Timer?

    var currentVersion: String {
        let raw = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "0.1.0" : trimmed
    }

    var repository: String {
        let raw = Bundle.main.infoDictionary?["AearUpdateRepository"] as? String
            ?? ReleaseUpdateChecker.defaultRepository
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? ReleaseUpdateChecker.defaultRepository : trimmed
    }

    var releasesPageURL: URL {
        let safeRepo = (try? ReleaseUpdateChecker.validatedRepository(repository))
            ?? ReleaseUpdateChecker.defaultRepository
        return URL(string: "https://github.com/\(safeRepo)/releases")
            ?? URL(string: "https://github.com/vibeinging/A-ear/releases")!
    }

    var availableRelease: GitHubReleaseInfo? {
        if case .available(let info) = state { return info }
        return nil
    }

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .installing:
            return true
        default:
            return false
        }
    }

    func startPeriodicChecks() {
        checkOnLaunchIfNeeded()
        periodicTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.check(silent: true)
            }
        }
        timer.tolerance = 600
        periodicTimer = timer
    }

    func checkOnLaunchIfNeeded() {
        let lastMS = Int64(UserDefaults.standard.double(forKey: lastCheckKey))
        let nowMS = DayTime.nowMS()
        guard lastMS == 0 || (nowMS - lastMS) >= checkIntervalMS else { return }
        check(silent: true)
    }

    func dismissBanner(for tagName: String) {
        dismissedTag = tagName
        UserDefaults.standard.set(tagName, forKey: dismissedTagKey)
    }

    func checkNow() {
        dismissedTag = nil
        UserDefaults.standard.removeObject(forKey: dismissedTagKey)
        check(silent: false)
    }

    private func check(silent: Bool) {
        guard !isBusy else { return }
        if !silent {
            state = .checking
        }
        let repo = repository
        let version = currentVersion
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await ReleaseUpdateChecker.fetchLatest(repository: repo, currentVersion: version)
                UserDefaults.standard.set(Double(DayTime.nowMS()), forKey: self.lastCheckKey)
                switch result {
                case .updateAvailable(let info):
                    self.state = .available(info)
                case .upToDate:
                    if !silent {
                        self.state = .upToDate(checkedAt: Date())
                    }
                }
            } catch {
                if !silent {
                    self.state = .error(error.localizedDescription)
                }
            }
        }
    }

    func downloadAndInstall(_ release: GitHubReleaseInfo) {
        guard !isBusy else { return }
        state = .downloading(release, progress: 0)

        activeTask = Task { [weak self] in
            guard let self else { return }
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("aear-update-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let dmgURL = try await self.downloadDMG(release: release, into: tempDir)

                if let shaURL = release.sha256DownloadURL {
                    self.state = .installing(release, step: "正在校验 SHA-256 完整性…")
                    let (shaData, shaResp) = try await URLSession.shared.data(from: shaURL)
                    if let http = shaResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        throw ReleaseUpdateError.httpError(http.statusCode, "下载 SHA-256 校验文件失败")
                    }
                    let expectedText = String(decoding: shaData, as: UTF8.self)
                    let valid = try ReleaseUpdateChecker.verifySHA256(fileURL: dmgURL, expectedText: expectedText)
                    if !valid {
                        let expectedHex = ReleaseUpdateChecker.extractSHA256Hex(from: expectedText) ?? ""
                        let actualHex = (try? ReleaseUpdateChecker.computeSHA256Hex(fileURL: dmgURL)) ?? ""
                        throw ReleaseUpdateError.checksumMismatch(expected: expectedHex, actual: actualHex)
                    }
                }

                self.state = .installing(release, step: "正在挂载安装包并校验签名…")
                let currentBundleURL = Bundle.main.bundleURL
                let currentParent = currentBundleURL.deletingLastPathComponent()
                let isWritableAppBundle = currentBundleURL.pathExtension.lowercased() == "app"
                    && !currentBundleURL.path.hasPrefix("/Volumes/")
                    && FileManager.default.isWritableFile(atPath: currentParent.path)

                let mountPoint = try await Task.detached(priority: .userInitiated) {
                    try Self.attachDMG(dmgURL)
                }.value

                var stagingBundleURL: URL?
                var didDetach = false
                defer {
                    if !didDetach {
                        Self.detachDMG(mountPoint)
                    }
                    if stagingBundleURL == nil {
                        try? FileManager.default.removeItem(at: tempDir)
                    }
                }

                let newAppURL = try Self.findAppBundle(in: mountPoint)
                try await Task.detached(priority: .userInitiated) {
                    try Self.verifyCodeSignature(newAppURL: newAppURL, currentAppURL: currentBundleURL)
                }.value

                guard isWritableAppBundle else {
                    let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                        ?? tempDir
                    let destDMG = downloads.appendingPathComponent(release.dmgAssetName)
                    try? FileManager.default.removeItem(at: destDMG)
                    try FileManager.default.copyItem(at: dmgURL, to: destDMG)
                    Self.detachDMG(mountPoint)
                    didDetach = true
                    try? FileManager.default.removeItem(at: tempDir)
                    NSWorkspace.shared.activateFileViewerSelecting([destDMG])
                    self.state = .error("当前位置不可直接覆盖更新（请勿从只读磁盘镜像运行）。已将新版安装包保存到「下载」目录，请手动拖入「应用程序」。")
                    return
                }

                self.state = .installing(release, step: "正在准备替换并重启 A-ear…")
                let staged = currentParent.appendingPathComponent(".A-ear-update-\(UUID().uuidString).app", isDirectory: true)
                stagingBundleURL = staged
                try await Task.detached(priority: .userInitiated) {
                    try Self.runProcess("/usr/bin/ditto", arguments: [newAppURL.path, staged.path])
                }.value

                // Explicitly eject the DMG before terminating so Finder doesn't keep an extra volume mounted.
                Self.detachDMG(mountPoint)
                didDetach = true

                try Self.launchSelfReplaceHelper(
                    parentPID: ProcessInfo.processInfo.processIdentifier,
                    currentAppURL: currentBundleURL,
                    stagedAppURL: staged,
                    tempDir: tempDir
                )
                NSApp.terminate(nil)
            } catch {
                try? FileManager.default.removeItem(at: tempDir)
                self.state = .error(error.localizedDescription)
            }
        }
    }

    // MARK: - Download & Verification Helpers

    private func downloadDMG(release: GitHubReleaseInfo, into directory: URL) async throws -> URL {
        let safeFileName = (release.dmgAssetName as NSString).lastPathComponent
        let destination = directory.appendingPathComponent(safeFileName.isEmpty ? "A-ear-update.dmg" : safeFileName)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        var request = URLRequest(url: release.dmgDownloadURL, timeoutInterval: 300)
        request.setValue("A-ear/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ReleaseUpdateError.invalidResponse("下载响应无效")
        }
        guard (200...299).contains(http.statusCode) else {
            throw ReleaseUpdateError.httpError(http.statusCode, "下载安装包失败")
        }
        if let finalURL = http.url, !ReleaseUpdateChecker.isTrustedGitHubURL(finalURL) {
            throw ReleaseUpdateError.untrustedDownloadHost(finalURL.host ?? finalURL.absoluteString)
        }

        let expectedTotal = response.expectedContentLength > 0 ? response.expectedContentLength : release.dmgByteCount
        var received: Int64 = 0
        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)
        var lastReportedProgress = -0.1

        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 64 * 1024 {
                try handle.write(contentsOf: buffer)
                received += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                if expectedTotal > 0 {
                    let progress = min(Double(received) / Double(expectedTotal), 1.0)
                    if progress - lastReportedProgress >= 0.02 {
                        lastReportedProgress = progress
                        self.state = .downloading(release, progress: progress)
                    }
                }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            received += Int64(buffer.count)
        }
        self.state = .downloading(release, progress: 1.0)
        return destination
    }

    private nonisolated static func attachDMG(_ dmgURL: URL) throws -> URL {
        let output = try runProcessWithOutput(
            "/usr/bin/hdiutil",
            arguments: ["attach", dmgURL.path, "-nobrowse", "-readonly", "-plist"]
        )
        guard let plist = try PropertyListSerialization.propertyList(from: output, options: [], format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]] else {
            throw ReleaseUpdateError.installFailed("无法解析 DMG 挂载信息")
        }
        for entity in entities {
            if let path = entity["mount-point"] as? String, !path.isEmpty {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        throw ReleaseUpdateError.installFailed("DMG 未包含可访问的挂载点")
    }

    private nonisolated static func detachDMG(_ mountPoint: URL) {
        try? runProcess("/usr/bin/hdiutil", arguments: ["detach", mountPoint.path, "-quiet"])
    }

    private nonisolated static func findAppBundle(in mountPoint: URL) throws -> URL {
        let exact = mountPoint.appendingPathComponent("A-ear.app", isDirectory: true)
        if FileManager.default.fileExists(atPath: exact.path) {
            return exact
        }
        let items = (try? FileManager.default.contentsOfDirectory(at: mountPoint, includingPropertiesForKeys: nil)) ?? []
        if let firstApp = items.first(where: { $0.pathExtension.lowercased() == "app" }) {
            return firstApp
        }
        throw ReleaseUpdateError.installFailed("安装包内未找到 A-ear.app")
    }

    private nonisolated static func verifyCodeSignature(newAppURL: URL, currentAppURL: URL) throws {
        do {
            try runProcess("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", newAppURL.path])
        } catch {
            throw ReleaseUpdateError.signatureVerificationFailed("新版本严格签名验证未通过")
        }

        if let currentTeam = readTeamIdentifier(for: currentAppURL),
           currentTeam != "not set",
           let newTeam = readTeamIdentifier(for: newAppURL),
           newTeam != currentTeam {
            throw ReleaseUpdateError.signatureVerificationFailed("开发者 TeamID 不一致（期望 \(currentTeam)，实际 \(newTeam)）")
        }
    }

    private nonisolated static func readTeamIdentifier(for bundleURL: URL) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        proc.arguments = ["-dv", bundleURL.path]
        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = Pipe()
        do {
            try proc.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }
            let text = String(decoding: errData, as: UTF8.self)
            for line in text.split(separator: "\n") {
                if line.hasPrefix("TeamIdentifier=") {
                    return String(line.dropFirst("TeamIdentifier=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        } catch {
            return nil
        }
        return nil
    }

    private nonisolated static func launchSelfReplaceHelper(
        parentPID: Int32,
        currentAppURL: URL,
        stagedAppURL: URL,
        tempDir: URL
    ) throws {
        let backupURL = currentAppURL.deletingLastPathComponent()
            .appendingPathComponent(".A-ear-backup-\(UUID().uuidString).app", isDirectory: true)
        let script = """
        PID="$1"
        CUR="$2"
        STAGED="$3"
        BACKUP="$4"
        TMPDIR="$5"

        while /bin/kill -0 "$PID" 2>/dev/null; do
          /bin/sleep 0.2
        done

        /bin/rm -rf "$BACKUP"
        if [ -e "$CUR" ]; then
          /bin/mv "$CUR" "$BACKUP" || exit 1
        fi
        if /bin/mv "$STAGED" "$CUR"; then
          /bin/rm -rf "$BACKUP"
          /bin/rm -rf "$TMPDIR"
          /usr/bin/open "$CUR"
        else
          if [ -e "$BACKUP" ]; then
            /bin/mv "$BACKUP" "$CUR"
          fi
          /bin/rm -rf "$TMPDIR"
          exit 1
        fi
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            "-c",
            script,
            "aear-updater",
            String(parentPID),
            currentAppURL.path,
            stagedAppURL.path,
            backupURL.path,
            tempDir.path,
        ]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }

    @discardableResult
    private nonisolated static func runProcess(_ executable: String, arguments: [String]) throws -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ReleaseUpdateError.installFailed(msg.isEmpty ? "命令退出码 \(proc.terminationStatus)" : msg)
        }
        return proc.terminationStatus
    }

    private nonisolated static func runProcessWithOutput(_ executable: String, arguments: [String]) throws -> Data {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ReleaseUpdateError.installFailed(msg.isEmpty ? "命令退出码 \(proc.terminationStatus)" : msg)
        }
        return outData
    }
}
