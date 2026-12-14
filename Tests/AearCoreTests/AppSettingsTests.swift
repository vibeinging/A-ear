import XCTest
@testable import AearCore

final class AppSettingsTests: XCTestCase {
    private func decode(_ json: String) -> AppSettings? {
        try? JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
    }

    func testDefaultsRoundTrip() throws {
        let defaults = AppSettings()
        let data = try JSONEncoder().encode(defaults)

        XCTAssertEqual(decode(String(decoding: data, as: UTF8.self)), defaults)
        XCTAssertTrue(defaults.deleteSilentAudio, "silent audio cleanup is enabled by default to avoid filling disk on empty nights/weekends")
    }

    func testSettingsFromAnEarlierBuildKeepTheirValues() {
        let settings = decode(#"{"startAtLogin":true,"retention":{"days":7}}"#)

        XCTAssertEqual(settings?.startAtLogin, true)
        XCTAssertEqual(settings?.retention.days, 7)
        XCTAssertEqual(settings?.deleteSilentAudio, true)
        XCTAssertEqual(settings?.startRecordingAtLaunch, true)
        XCTAssertNil(settings?.storageLocation)
    }

    func testOneUnreadableValueLeavesTheOthersAlone() {
        let settings = decode(#"{"retention":"坏掉了","startRecordingAtLaunch":false,"chunkSeconds":600}"#)

        XCTAssertEqual(settings?.startRecordingAtLaunch, false)
        XCTAssertEqual(settings?.chunkSeconds, 600)
        XCTAssertEqual(settings?.retention, RetentionPolicy(days: 30))
    }

    func testRecordingModeRoundTripAndBackwardDefault() throws {
        let legacy = decode(#"{"startAtLogin":false}"#)
        XCTAssertEqual(legacy?.recordingMode, .continuous)

        var updated = AppSettings()
        updated.recordingMode = .meetingsOnly
        let data = try JSONEncoder().encode(updated)
        XCTAssertEqual(decode(String(decoding: data, as: UTF8.self))?.recordingMode, .meetingsOnly)
    }

    func testPauseOnScreenLockRoundTripAndLegacyDefault() throws {
        let defaults = AppSettings()
        XCTAssertFalse(defaults.pauseOnScreenLock)

        let legacy = decode(#"{"startAtLogin":true}"#)
        XCTAssertEqual(legacy?.pauseOnScreenLock, false)

        var updated = AppSettings()
        updated.pauseOnScreenLock = true
        let data = try JSONEncoder().encode(updated)
        XCTAssertEqual(decode(String(decoding: data, as: UTF8.self))?.pauseOnScreenLock, true)
    }

    func testMobileSyncDefaultsToOffForMacFirstSetup() throws {
        let defaults = AppSettings()
        XCTAssertFalse(defaults.lanSyncEnabled)
        XCTAssertFalse(defaults.iCloudInboxEnabled)

        var enabled = AppSettings()
        enabled.lanSyncEnabled = true
        enabled.iCloudInboxEnabled = true
        let data = try JSONEncoder().encode(enabled)
        let decoded = decode(String(decoding: data, as: UTF8.self))
        XCTAssertEqual(decoded?.lanSyncEnabled, true)
        XCTAssertEqual(decoded?.iCloudInboxEnabled, true)
    }
}
