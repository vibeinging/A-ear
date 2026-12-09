import AearCore
import CryptoKit
import Foundation
import XCTest

final class ReleaseUpdaterTests: XCTestCase {
    func testSemanticVersionParsesAndComparesCorrectly() {
        let v010 = SemanticVersion(parsing: "v0.1.0")
        let v020 = SemanticVersion(parsing: "0.2.0")
        let v10 = SemanticVersion(parsing: "1.0")
        let v100 = SemanticVersion(parsing: "1.0.0")
        let v020Beta = SemanticVersion(parsing: "0.2.0-beta.1")
        let v020Beta2 = SemanticVersion(parsing: "v0.2.0-beta.2")

        XCTAssertNotNil(v010)
        XCTAssertNotNil(v020)
        XCTAssertNotNil(v10)
        XCTAssertNotNil(v020Beta)
        XCTAssertEqual(v10, v100)
        XCTAssertLessThan(v010!, v020!)
        XCTAssertLessThan(v020Beta!, v020!)
        XCTAssertLessThan(v020Beta!, v020Beta2!)
        XCTAssertNil(SemanticVersion(parsing: ""))
        XCTAssertNil(SemanticVersion(parsing: "abc"))
    }

    func testParseLatestReleaseReturnsUpdateAvailableWithSHA256() throws {
        let json = """
        {
          "tag_name": "v0.2.0",
          "name": "A-ear v0.2.0",
          "body": "- 新增桌面悬浮待办\\n- 修复声纹路径",
          "html_url": "https://github.com/vibeinging/A-ear/releases/tag/v0.2.0",
          "draft": false,
          "published_at": "2026-12-08T10:00:00Z",
          "assets": [
            {
              "name": "A-ear-0.2.0.dmg",
              "browser_download_url": "https://github.com/vibeinging/A-ear/releases/download/v0.2.0/A-ear-0.2.0.dmg",
              "size": 11534336
            },
            {
              "name": "A-ear-0.2.0.dmg.sha256",
              "browser_download_url": "https://objects.githubusercontent.com/github-production-release-asset/A-ear-0.2.0.dmg.sha256",
              "size": 84
            }
          ]
        }
        """

        let result = try ReleaseUpdateChecker.parseLatestRelease(from: Data(json.utf8), currentVersion: "0.1.0")
        guard case .updateAvailable(let info) = result else {
            return XCTFail("Expected .updateAvailable")
        }
        XCTAssertEqual(info.tagName, "v0.2.0")
        XCTAssertEqual(info.version, SemanticVersion(major: 0, minor: 2, patch: 0))
        XCTAssertEqual(info.dmgAssetName, "A-ear-0.2.0.dmg")
        XCTAssertEqual(info.dmgByteCount, 11_534_336)
        XCTAssertNotNil(info.sha256DownloadURL)
        XCTAssertTrue(info.notes.contains("新增桌面悬浮待办"))
    }

    func testParseLatestReleaseReturnsUpToDateWhenVersionMatchesOrOlder() throws {
        let json = """
        {
          "tag_name": "v0.1.0",
          "name": "A-ear v0.1.0",
          "body": "Initial release",
          "html_url": "https://github.com/vibeinging/A-ear/releases/tag/v0.1.0",
          "draft": false,
          "assets": [
            {
              "name": "A-ear-0.1.0.dmg",
              "browser_download_url": "https://github.com/vibeinging/A-ear/releases/download/v0.1.0/A-ear-0.1.0.dmg",
              "size": 11000000
            }
          ]
        }
        """
        let same = try ReleaseUpdateChecker.parseLatestRelease(from: Data(json.utf8), currentVersion: "0.1.0")
        XCTAssertEqual(
            same,
            .upToDate(
                current: SemanticVersion(major: 0, minor: 1, patch: 0),
                latest: SemanticVersion(major: 0, minor: 1, patch: 0)
            )
        )

        let newerLocal = try ReleaseUpdateChecker.parseLatestRelease(from: Data(json.utf8), currentVersion: "0.2.0")
        XCTAssertEqual(
            newerLocal,
            .upToDate(
                current: SemanticVersion(major: 0, minor: 2, patch: 0),
                latest: SemanticVersion(major: 0, minor: 1, patch: 0)
            )
        )
    }

    func testParseLatestReleaseRejectsDraftMissingDMGAndUntrustedHosts() {
        let draftJSON = """
        {
          "tag_name": "v0.2.0",
          "html_url": "https://github.com/vibeinging/A-ear/releases/tag/v0.2.0",
          "draft": true,
          "assets": []
        }
        """
        XCTAssertThrowsError(try ReleaseUpdateChecker.parseLatestRelease(from: Data(draftJSON.utf8), currentVersion: "0.1.0"))

        let noDmgJSON = """
        {
          "tag_name": "v0.2.0",
          "html_url": "https://github.com/vibeinging/A-ear/releases/tag/v0.2.0",
          "draft": false,
          "assets": [
            {
              "name": "notes.txt",
              "browser_download_url": "https://github.com/vibeinging/A-ear/releases/download/v0.2.0/notes.txt",
              "size": 12
            }
          ]
        }
        """
        XCTAssertThrowsError(try ReleaseUpdateChecker.parseLatestRelease(from: Data(noDmgJSON.utf8), currentVersion: "0.1.0")) { error in
            XCTAssertEqual(error as? ReleaseUpdateError, .noDMGAsset("v0.2.0"))
        }

        let untrustedJSON = """
        {
          "tag_name": "v0.2.0",
          "html_url": "https://github.com/vibeinging/A-ear/releases/tag/v0.2.0",
          "draft": false,
          "assets": [
            {
              "name": "A-ear-0.2.0.dmg",
              "browser_download_url": "https://evil.example.com/A-ear-0.2.0.dmg",
              "size": 100
            }
          ]
        }
        """
        XCTAssertThrowsError(try ReleaseUpdateChecker.parseLatestRelease(from: Data(untrustedJSON.utf8), currentVersion: "0.1.0")) { error in
            XCTAssertEqual(error as? ReleaseUpdateError, .untrustedDownloadHost("evil.example.com"))
        }
    }

    func testVerifySHA256MatchesShasumFormatAndDetectsMismatch() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("aear-sha-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("A-ear-0.2.0.dmg")
        let payload = Data("hello a-ear release archive".utf8)
        try payload.write(to: fileURL)

        let expectedHex = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let shasumLine = "\(expectedHex)  A-ear-0.2.0.dmg\n"

        XCTAssertTrue(try ReleaseUpdateChecker.verifySHA256(fileURL: fileURL, expectedText: shasumLine))
        XCTAssertTrue(try ReleaseUpdateChecker.verifySHA256(fileURL: fileURL, expectedText: expectedHex.uppercased()))

        let wrongHex = String(repeating: "0", count: 64)
        XCTAssertFalse(try ReleaseUpdateChecker.verifySHA256(fileURL: fileURL, expectedText: "\(wrongHex)  A-ear-0.2.0.dmg"))
    }

    func testParseLatestReleaseSelectsDMGByArchitecture() throws {
        // Intel DMG is listed BEFORE universal DMG (matching ASCII order '-' < '.')
        let json = """
        {
          "tag_name": "v0.1.3",
          "name": "A-ear v0.1.3",
          "html_url": "https://github.com/vibeinging/A-ear/releases/tag/v0.1.3",
          "draft": false,
          "assets": [
            {
              "name": "A-ear-0.1.3-intel-x86_64.dmg",
              "browser_download_url": "https://github.com/vibeinging/A-ear/releases/download/v0.1.3/A-ear-0.1.3-intel-x86_64.dmg",
              "size": 8000000
            },
            {
              "name": "A-ear-0.1.3-intel-x86_64.dmg.sha256",
              "browser_download_url": "https://github.com/vibeinging/A-ear/releases/download/v0.1.3/A-ear-0.1.3-intel-x86_64.dmg.sha256",
              "size": 95
            },
            {
              "name": "A-ear-0.1.3.dmg",
              "browser_download_url": "https://github.com/vibeinging/A-ear/releases/download/v0.1.3/A-ear-0.1.3.dmg",
              "size": 12000000
            },
            {
              "name": "A-ear-0.1.3.dmg.sha256",
              "browser_download_url": "https://github.com/vibeinging/A-ear/releases/download/v0.1.3/A-ear-0.1.3.dmg.sha256",
              "size": 82
            }
          ]
        }
        """
        let data = Data(json.utf8)

        let armResult = try ReleaseUpdateChecker.parseLatestRelease(from: data, currentVersion: "0.1.2", preferredArchitecture: "arm64")
        guard case .updateAvailable(let armInfo) = armResult else {
            return XCTFail("Expected updateAvailable for arm64")
        }
        XCTAssertEqual(armInfo.dmgAssetName, "A-ear-0.1.3.dmg")
        XCTAssertEqual(armInfo.sha256DownloadURL?.lastPathComponent, "A-ear-0.1.3.dmg.sha256")

        let intelResult = try ReleaseUpdateChecker.parseLatestRelease(from: data, currentVersion: "0.1.2", preferredArchitecture: "x86_64")
        guard case .updateAvailable(let intelInfo) = intelResult else {
            return XCTFail("Expected updateAvailable for x86_64")
        }
        XCTAssertEqual(intelInfo.dmgAssetName, "A-ear-0.1.3-intel-x86_64.dmg")
        XCTAssertEqual(intelInfo.sha256DownloadURL?.lastPathComponent, "A-ear-0.1.3-intel-x86_64.dmg.sha256")
    }
}
