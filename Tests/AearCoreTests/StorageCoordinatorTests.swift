import XCTest
@testable import AearCore

final class StorageCoordinatorTests: AearTestCase {
    private var external: URL { scratch.appendingPathComponent("External", isDirectory: true) }
    private var probing: FakeProbing!
    private var events: EventBox<StorageEvent>!

    override func setUpWithError() throws {
        try super.setUpWithError()
        try StorageLayout.ensureDirectory(external)
        probing = FakeProbing()
        events = EventBox()
    }

    private func makeCoordinator(
        _ primary: StorageLocation, stagingLimit: Int64 = .gibibyte, diskGuard: DiskGuard = DiskGuard()
    ) -> StorageCoordinator {
        let coordinator = StorageCoordinator(primary: primary, stagingLimitBytes: stagingLimit, diskGuard: diskGuard, probing: probing)
        coordinator.onEvent = { [events] in events?.push($0) }
        return coordinator
    }

    private func externalLocation() throws -> (StorageLocation, URL) {
        let location = try StorageLocation.folder(url: external)
        return (location, location.resolve()!)
    }

    func testExternalLocationIsUsedWhileItIsThere() throws {
        let (location, root) = try externalLocation()
        let coordinator = makeCoordinator(location)

        let status = coordinator.refresh()
        XCTAssertEqual(status.route, .primary(root))
        XCTAssertNil(status.primaryProblem)
        XCTAssertEqual(status.primaryName, "<volume> / \(root.lastPathComponent)".replacingOccurrences(of: "<volume>", with: volumeName(of: root)))
        XCTAssertEqual(coordinator.dayDirectory(forMS: ms(hour: 14, minute: 30)), StorageLayout.dayDirectory(root: root, day: "2026-12-04"))
        // The first look is not a change.
        XCTAssertTrue(events.items.isEmpty)
    }

    private func volumeName(of url: URL) -> String {
        (try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName ?? ""
    }

    func testUnpluggedDriveSendsChunksToStagingUntilItIsBack() throws {
        let (location, root) = try externalLocation()
        let coordinator = makeCoordinator(location)
        coordinator.refresh()

        probing.hidden.insert(root.path)
        let status = coordinator.refresh()
        XCTAssertEqual(status.route, .staging)
        XCTAssertEqual(status.primaryProblem, "存储位置不可用")
        XCTAssertEqual(coordinator.dayDirectory(forMS: ms(hour: 14, minute: 30)), StorageLayout.dayDirectory(root: StorageLayout.stagingDirectory, day: "2026-12-04"))
        XCTAssertEqual(events.items.count, 1)
        guard case .fellBackToStaging(let reason) = events.items[0] else { return XCTFail("expected a fallback, got \(events.items[0])") }
        XCTAssertEqual(reason, "存储位置不可用")

        // Nothing changes while nothing changes.
        coordinator.refresh()
        XCTAssertEqual(events.items.count, 1)

        probing.hidden.removeAll()
        XCTAssertEqual(coordinator.refresh().route, .primary(root))
        XCTAssertEqual(events.items.count, 2)
        XCTAssertEqual(events.items[1], .returnedToPrimary(root))
    }

    func testDriveUnpluggedSinceTheLastLookIsNoticedAtTheNextChunk() throws {
        let (location, root) = try externalLocation()
        let coordinator = makeCoordinator(location)
        XCTAssertEqual(coordinator.refresh().route, .primary(root))

        // No refresh() in between: the chunk about to start must not go to the drive.
        probing.hidden.insert(root.path)
        let directory = coordinator.dayDirectory(forMS: ms(hour: 14, minute: 30))
        XCTAssertEqual(directory, StorageLayout.dayDirectory(root: StorageLayout.stagingDirectory, day: "2026-12-04"))
        XCTAssertEqual(coordinator.current.route, .staging)
        XCTAssertEqual(events.items.count, 1)
    }

    func testStayingWhereRecordingsAreIsNotNews() throws {
        let (location, root) = try externalLocation()
        let coordinator = makeCoordinator(location)
        XCTAssertEqual(coordinator.refresh().route, .primary(root))

        // refresh() runs every few minutes; a drive that simply stays put must stay quiet.
        coordinator.refresh()
        coordinator.refresh()
        XCTAssertTrue(events.items.isEmpty)

        probing.hidden.insert(root.path)
        coordinator.refresh()
        XCTAssertEqual(events.items.count, 1)

        probing.hidden.removeAll()
        coordinator.refresh()
        XCTAssertEqual(events.items.count, 2)
        XCTAssertEqual(events.items[1], .returnedToPrimary(root))
        // Back on the drive, further looks add nothing.
        coordinator.refresh()
        XCTAssertEqual(events.items.count, 2)
    }

    func testRecordingPausesWhenStagingIsFullAndTheDriveIsStillGone() throws {
        let (location, root) = try externalLocation()
        try writeFile(StorageLayout.dayDirectory(root: StorageLayout.stagingDirectory, day: "2026-12-04").appendingPathComponent("140000.caf"), bytes: 2_000_000)
        probing.hidden.insert(root.path)
        let coordinator = makeCoordinator(location, stagingLimit: 1_000_000)

        let status = coordinator.refresh()
        XCTAssertEqual(status.stagingBytes, 2_000_000)
        guard case .paused(let reason) = status.route else { return XCTFail("expected a pause, got \(status.route)") }
        XCTAssertTrue(reason.contains("暂存区已满"), reason)
        XCTAssertTrue(reason.contains("存储位置不可用"), reason)
        XCTAssertNil(coordinator.dayDirectory(forMS: ms(hour: 14, minute: 30)), "no directory: the recorder stops asking")
        XCTAssertEqual(events.items.count, 1)
        guard case .paused = events.items[0] else { return XCTFail("expected a pause event, got \(events.items[0])") }
    }

    func testRecordingResumesIntoStagingWhenRoomIsMade() throws {
        let (location, root) = try externalLocation()
        try writeFile(StorageLayout.dayDirectory(root: StorageLayout.stagingDirectory, day: "2026-12-04").appendingPathComponent("140000.caf"), bytes: 2_000_000)
        probing.hidden.insert(root.path)
        let coordinator = makeCoordinator(location, stagingLimit: 1_000_000)
        guard case .paused = coordinator.refresh().route else { return XCTFail("expected a pause") }

        try FileManager.default.removeItem(at: StorageLayout.stagingDirectory.appendingPathComponent("2026-12-04/140000.caf"))
        XCTAssertEqual(coordinator.refresh().route, .staging)
        XCTAssertEqual(events.items.map(Self.name), ["paused", "resumed", "fellBack"])
    }

    private static func name(_ event: StorageEvent) -> String {
        switch event {
        case .paused: return "paused"
        case .resumed: return "resumed"
        case .fellBackToStaging: return "fellBack"
        case .returnedToPrimary: return "returned"
        }
    }

    func testRecordingPausesWhenTheInternalDiskIsNearlyFull() throws {
        let (location, root) = try externalLocation()
        probing.hidden.insert(root.path)
        probing.free[scratch.lastPathComponent] = 512 * .kibibyte
        let coordinator = makeCoordinator(location)

        let status = coordinator.refresh()
        guard case .paused(let reason) = status.route else { return XCTFail("expected a pause, got \(status.route)") }
        XCTAssertTrue(reason.contains("暂存盘只剩"), reason)
    }

    func testRecordingPausesWhenTheDriveItselfIsNearlyFull() throws {
        let (location, root) = try externalLocation()
        probing.free[root.lastPathComponent] = 0
        let coordinator = makeCoordinator(location)

        let status = coordinator.refresh()
        guard case .paused(let reason) = status.route else { return XCTFail("expected a pause, got \(status.route)") }
        XCTAssertTrue(reason.contains("低于 1 GB"), reason)
        XCTAssertEqual(status.primaryProblem, reason)
        XCTAssertEqual(coordinator.dayDirectory(forMS: ms(hour: 14, minute: 30)), nil)
        XCTAssertEqual(events.items, [.paused(reason)])
    }

    func testLowSpaceIsStillRecorded() throws {
        let (location, root) = try externalLocation()
        probing.free[root.lastPathComponent] = 2 * .gibibyte
        let coordinator = makeCoordinator(location)
        XCTAssertEqual(coordinator.refresh().route, .primary(root))
    }

    func testReadOnlyDriveIsTreatedAsGone() throws {
        let (location, root) = try externalLocation()
        probing.readOnly.insert(root.path)
        let coordinator = makeCoordinator(location)

        let status = coordinator.refresh()
        XCTAssertEqual(status.route, .staging)
        XCTAssertEqual(status.primaryProblem, "存储位置不能写入（只读，或没有写入权限）")
    }

    func testDefaultFolderIsTheDefaultAndGetsItsFolder() throws {
        let coordinator = makeCoordinator(.defaultFolder)
        let status = coordinator.refresh()
        XCTAssertEqual(status.route, .primary(StorageLayout.defaultRecordingsDirectory))
        XCTAssertEqual(status.primaryName, "默认位置")
        XCTAssertTrue(FileManager.default.fileExists(atPath: StorageLayout.defaultRecordingsDirectory.path))
        XCTAssertTrue(events.items.isEmpty)
    }

    func testSettingsChangeIsReportedAsAFirstLook() throws {
        let (location, root) = try externalLocation()
        let coordinator = makeCoordinator(location)
        XCTAssertEqual(coordinator.refresh().route, .primary(root))
        XCTAssertEqual(events.items.count, 0)

        coordinator.update(primary: .defaultFolder, stagingLimitBytes: .gibibyte, diskGuard: DiskGuard())
        XCTAssertEqual(coordinator.refresh().route, .primary(StorageLayout.defaultRecordingsDirectory))
        XCTAssertTrue(events.items.isEmpty, "switching location on purpose is not an outage")
    }

    func testFolderDeletedBeforeTheFirstLook() throws {
        let (location, _) = try externalLocation()
        let coordinator = makeCoordinator(location)
        try? FileManager.default.removeItem(at: external)

        let status = coordinator.refresh()
        XCTAssertEqual(status.route, .staging)
        XCTAssertEqual(status.primaryProblem, "存储位置不可用")
    }
}
