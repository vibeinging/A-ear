import XCTest
@testable import AearCore

final class DayTimeTests: XCTestCase {
    private let shanghai = TimeZone(identifier: "Asia/Shanghai")!
    private let losAngeles = TimeZone(identifier: "America/Los_Angeles")!

    func testDayKeyFollowsTheGivenZone() {
        let epoch = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(DayTime.dayKey(for: epoch, timeZone: shanghai), "1970-01-01")
        XCTAssertEqual(DayTime.dayKey(for: epoch, timeZone: losAngeles), "1969-12-31")
        XCTAssertEqual(DayTime.dayKey(forMS: 0, timeZone: shanghai), "1970-01-01")
    }

    func testClockStrings() {
        XCTAssertEqual(DayTime.clockString(forMS: 0, timeZone: shanghai), "08:00:00")
        XCTAssertEqual(DayTime.clockString(forOffsetMS: 3_723_000), "01:02:03")
        XCTAssertEqual(DayTime.clockString(forOffsetMS: 90_061_000), "25:01:01")
        XCTAssertEqual(DayTime.chunkFileStem(forMS: 0, timeZone: shanghai), "080000")
    }

    func testDurationString() {
        XCTAssertEqual(DayTime.durationString(ms: 3_723_000), "1:02:03")
        XCTAssertEqual(DayTime.durationString(ms: 42_000), "0:00:42")
        XCTAssertEqual(DayTime.durationString(ms: 5_400_000), "1:30:00")
    }
}

final class StorageLayoutTests: XCTestCase {
    func testEnsureDirectoryIsPrivate() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aear-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("nested", isDirectory: true)
        try StorageLayout.ensureDirectory(url)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testDayDirectoryIsNestedUnderRoot() {
        let root = URL(fileURLWithPath: "/Volumes/Example/A-ear", isDirectory: true)
        XCTAssertEqual(StorageLayout.dayDirectory(root: root, day: "2026-12-04").path, "/Volumes/Example/A-ear/2026-12-04")
    }
}

final class AearClockTests: XCTestCase {
    func testFixedClockDoesNotMove() {
        let instant = Date(timeIntervalSince1970: 1_000)
        let clock = FixedClock(instant)
        XCTAssertEqual(clock.now(), instant)
        XCTAssertEqual(clock.now(), instant)
    }
}
