import os
import XCTest
@testable import BananaBlitz

final class AppStateTests: XCTestCase {

    /// UserDefaults keys we touch from these tests. Cleared in setUp/tearDown
    /// so each test starts from defaults regardless of run order.
    private static let userDefaultsKeysToClear: [String] = [
        StorageKey.hasCompletedOnboarding,
        StorageKey.onboardingStep,
        StorageKey.selectedLevelRaw,
        StorageKey.scheduleIntervalRaw,
        StorageKey.notificationStyleRaw,
        StorageKey.isPaused,
        StorageKey.showMenuBarStatus,
        StorageKey.menuBarIconStyleRaw,
        StorageKey.enableKeyboardShortcut,
        StorageKey.globalStrategyRaw,
    ]

    private var tempURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()

        // Unique JSON file per test so persisted history can't bleed between
        // tests via the default Application Support location.
        tempURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bananablitz-state-\(UUID().uuidString).json")

        // Clear any UserDefaults state left by previous tests or by the real
        // app running on this machine.
        clearUserDefaults()
    }

    override func tearDownWithError() throws {
        if let url = tempURL {
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
            // Remove any `*.corrupt-*` backups left by the corrupt-load test.
            let dir = url.deletingLastPathComponent()
            let prefix = url.lastPathComponent + ".corrupt-"
            if let siblings = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
                for name in siblings where name.hasPrefix(prefix) {
                    try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
                }
            }
        }
        tempURL = nil
        clearUserDefaults()
        try super.tearDownWithError()
    }

    private func clearUserDefaults() {
        for key in Self.userDefaultsKeysToClear {
            LaunchConfiguration.defaults.removeObject(forKey: key)
        }
    }

    /// Convenience factory: every test gets an `AppState` whose JSON
    /// persistence is isolated to its own temporary file.
    private func makeState() -> AppState {
        AppState(persistenceURL: tempURL)
    }

    // MARK: - Tests

    func test_setDefaultTargets_basic() {
        let state = makeState()
        state.setDefaultTargets(for: .basic)
        XCTAssertEqual(state.enabledTargetIDs.count, PrivacyTarget.targets(for: .basic).count)
        XCTAssertTrue(state.enabledTargetIDs.contains("ad-privacy"))
        XCTAssertFalse(state.enabledTargetIDs.contains("biome"))
    }

    func test_setDefaultTargets_paranoidIncludesAll() {
        let state = makeState()
        state.setDefaultTargets(for: .paranoid)
        XCTAssertEqual(state.enabledTargetIDs.count, PrivacyTarget.allTargets.count)
    }

    func test_toggleTarget_flipsMembership() {
        let state = makeState()
        let target = PrivacyTarget.basicTargets[0]

        XCTAssertFalse(state.isTargetEnabled(target))
        state.toggleTarget(target)
        XCTAssertTrue(state.isTargetEnabled(target))
        state.toggleTarget(target)
        XCTAssertFalse(state.isTargetEnabled(target))
    }

    func test_addResult_capsHistoryAt200() {
        let state = makeState()
        for _ in 0..<250 {
            let result = CleaningResult(
                targetID: "ad-privacy",
                strategy: .wipeContents,
                bytesReclaimed: 1,
                success: true
            )
            state.addResult(result)
        }
        XCTAssertEqual(state.cleaningHistory.count, 200)
    }

    func test_addResult_failureDoesNotIncrementTotalsOrLastDate() {
        let state = makeState()
        state.addResult(CleaningResult(
            targetID: "ad-privacy",
            strategy: .wipeContents,
            bytesReclaimed: 999,
            success: false,
            error: "boom"
        ))
        XCTAssertEqual(state.totalBytesReclaimed, 0)
        XCTAssertNil(state.lastCleanDate)
    }

    func test_snapshotCleaningJobs_reflectsEnabledTargetsAndStrategies() {
        let state = makeState()
        state.setDefaultTargets(for: .basic)
        let target = PrivacyTarget.basicTargets[0]
        state.setStrategy(.replaceWithFile, for: target)

        let jobs = state.snapshotCleaningJobs()
        XCTAssertFalse(jobs.isEmpty)
        let job = jobs.first(where: { $0.target.id == target.id })
        XCTAssertNotNil(job)
        XCTAssertEqual(job?.strategy, .replaceWithFile)
    }

    func test_resetAll_clearsState() {
        let state = makeState()
        state.setDefaultTargets(for: .strong)
        state.totalBytesReclaimed = 12_345
        state.hasCompletedOnboarding = true
        state.selectedLevel = .paranoid
        state.scheduleInterval = .oneHour
        state.notificationStyle = .detailed
        state.isPaused = true
        state.allowAggressiveScheduledClean = true
        state.globalStrategy = .replaceWithFile
        state.lastManualCleanOutcome = ManualCleanOutcome(results: [])

        state.resetAll()

        XCTAssertFalse(state.hasCompletedOnboarding)
        XCTAssertTrue(state.enabledTargetIDs.isEmpty)
        XCTAssertTrue(state.targetStrategies.isEmpty)
        XCTAssertEqual(state.totalBytesReclaimed, 0)
        XCTAssertNil(state.lastCleanDate)
        XCTAssertNil(state.lastManualCleanOutcome)
        XCTAssertEqual(state.selectedLevel, .strong)
        XCTAssertEqual(state.scheduleInterval, .fourHours)
        XCTAssertEqual(state.notificationStyle, .summary)
        XCTAssertFalse(state.isPaused)
        XCTAssertFalse(state.allowAggressiveScheduledClean)
        XCTAssertEqual(state.globalStrategy, .wipeContents)
    }

    func test_load_preservesUnreadableStateInsteadOfDestroyingIt() throws {
        // A file that exists but won't decode as PersistedData.
        let garbage = Data("this is not valid PersistedData json".utf8)
        try garbage.write(to: tempURL)

        // Loading falls back to defaults without crashing...
        let state = makeState()
        XCTAssertTrue(state.enabledTargetIDs.isEmpty)
        XCTAssertEqual(state.totalBytesReclaimed, 0)

        // ...and preserves the original bytes in a sibling backup.
        let dir = tempURL.deletingLastPathComponent()
        let backups = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix(tempURL.lastPathComponent + ".corrupt-") }
        XCTAssertEqual(backups.count, 1, "expected exactly one corrupt-state backup")
        let backupURL = dir.appendingPathComponent(backups[0])
        XCTAssertEqual(try Data(contentsOf: backupURL), garbage,
                       "original bytes must be preserved, not destroyed")

        // A subsequent save writes fresh state to the live path and leaves the
        // preserved backup untouched — the original data-loss bug is gone.
        state.setDefaultTargets(for: .basic)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempURL.path))
        XCTAssertEqual(try Data(contentsOf: backupURL), garbage)
    }

    func test_load_blocksSaveWhenPriorStateIsUnreadable() throws {
        // A path that exists but can't be read as a state file (here: a
        // directory). loadPersistedData must not crash, and a later save must
        // NOT replace it — overwriting an un-preserved file would silently
        // destroy whatever is there.
        try FileManager.default.createDirectory(at: tempURL, withIntermediateDirectories: true)

        let state = makeState()
        XCTAssertTrue(state.enabledTargetIDs.isEmpty)

        state.setDefaultTargets(for: .basic) // triggers savePersistedData

        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempURL.path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue, "save must be blocked; the unreadable path must be left intact")
    }

    func test_cleaningMutex_isExclusive() {
        let state = makeState()
        XCTAssertTrue(state.beginCleaningIfIdle(), "first acquire should succeed")
        XCTAssertTrue(state.isCurrentlyCleaning)
        XCTAssertFalse(state.beginCleaningIfIdle(), "second acquire must fail while in flight")
        state.endCleaning()
        XCTAssertFalse(state.isCurrentlyCleaning)
        XCTAssertTrue(state.beginCleaningIfIdle(), "acquire should succeed again after release")
        state.endCleaning()
    }

    func test_persistence_roundTripsAcrossInstances() {
        // Demonstrates the injection: persistedData written by one instance
        // is visible to a fresh instance pointing at the same URL.
        do {
            let writer = makeState()
            writer.setDefaultTargets(for: .basic)
            writer.addResult(CleaningResult(
                targetID: "ad-privacy",
                strategy: .wipeContents,
                bytesReclaimed: 4096,
                success: true
            ))
        }
        let reader = makeState()
        XCTAssertTrue(reader.enabledTargetIDs.contains("ad-privacy"))
        XCTAssertEqual(reader.totalBytesReclaimed, 4096)
        XCTAssertNotNil(reader.lastCleanDate)
    }

    func test_load_toleratesHistoryWrittenBeforeNoteExisted() throws {
        // A state file from a build that predates `CleaningResult.note`.
        let legacy = """
        {"enabledTargetIDs":["ad-privacy"],"targetStrategies":{},"cleaningHistory":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","targetID":"ad-privacy","strategy":"wipeContents","timestamp":0,"bytesReclaimed":10,"success":true,"error":null}],"lastCleanDate":0,"totalBytesReclaimed":10}
        """
        try Data(legacy.utf8).write(to: tempURL)

        let state = makeState()

        XCTAssertEqual(state.cleaningHistory.count, 1)
        XCTAssertNil(state.cleaningHistory[0].note)
        XCTAssertEqual(state.totalBytesReclaimed, 10)
    }

    func test_applyScanSummary_recordsPresence() {
        let state = makeState()
        state.applyScanSummary(ScanSummary(sizes: ["a": 1], lockStates: ["a": false], presence: ["a": false]))
        XCTAssertEqual(state.targetPresence["a"], false)
    }

    func test_addResults_batchesNewestFirstAndCapsAt200() {
        let state = makeState()
        let baseDate = Date(timeIntervalSince1970: 1_000)
        let batch = (0..<250).map { idx in
            CleaningResult(
                targetID: "t-\(idx)",
                strategy: .wipeContents,
                timestamp: baseDate.addingTimeInterval(Double(idx)),
                bytesReclaimed: 10,
                success: idx % 2 == 0
            )
        }

        state.addResults(batch)

        XCTAssertEqual(state.cleaningHistory.count, 200)
        XCTAssertEqual(state.cleaningHistory.first?.targetID, "t-249", "newest item must be at index 0")
        XCTAssertEqual(state.cleaningHistory.last?.targetID, "t-50")
        XCTAssertEqual(state.totalBytesReclaimed, 125 * 10, "only successful results count")
        XCTAssertEqual(state.lastCleanDate, baseDate.addingTimeInterval(248))
    }

    func test_setTargets_updatesBatchMembership() {
        let state = makeState()
        let batch = PrivacyTarget.targetsInLevel(.basic)

        state.setTargets(batch, enabled: true)
        XCTAssertEqual(state.enabledTargetIDs, Set(batch.map(\.id)))

        state.setTargets(batch, enabled: false)
        XCTAssertTrue(state.enabledTargetIDs.isEmpty)
    }

    func test_applyTargetStates_patchesOnlySpecifiedTargets() {
        let state = makeState()
        state.applyScanSummary(ScanSummary(
            sizes: ["a": 500, "b": 900],
            lockStates: ["a": false, "b": false],
            presence: ["a": true, "b": true]
        ))

        state.applyTargetStates([
            "a": TargetPostCleanState(size: 0, isLocked: true, exists: true)
        ])

        XCTAssertEqual(state.scanResults["a"], 0)
        XCTAssertEqual(state.lockStates["a"], true)
        XCTAssertEqual(state.targetPresence["a"], true)
        XCTAssertEqual(state.scanResults["b"], 900, "untouched targets must remain intact")
    }

    func test_asyncPersistence_coalescesAndFlushesLatestSnapshot() {
        let writer = AppState(persistenceURL: tempURL, persistAsynchronously: true)
        writer.setDefaultTargets(for: .basic)
        writer.addResults([
            CleaningResult(targetID: "ad-privacy", strategy: .wipeContents, bytesReclaimed: 1024, success: true),
            CleaningResult(targetID: "ams-engagement", strategy: .wipeContents, bytesReclaimed: 2048, success: true),
        ])
        writer.flushPersistence()

        let reader = makeState()
        XCTAssertEqual(reader.totalBytesReclaimed, 3072)
        XCTAssertEqual(reader.cleaningHistory.count, 2)
        XCTAssertEqual(reader.cleaningHistory.first?.targetID, "ams-engagement")
    }

    func test_observablePreferences_persistAcrossInstancesAndTrackPerProperty() {
        let suiteName = "AppStateTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let writer = AppState(persistenceURL: tempURL, defaults: defaults)
        writer.hasCompletedOnboarding = true
        writer.scheduleInterval = .twoHours
        writer.showMenuBarStatus = false
        writer.enableKeyboardShortcut = true
        writer.allowAggressiveScheduledClean = true
        writer.notificationStyle = .detailed

        let reader = AppState(persistenceURL: tempURL, defaults: defaults)
        XCTAssertTrue(reader.hasCompletedOnboarding)
        XCTAssertEqual(reader.scheduleInterval, .twoHours)
        XCTAssertFalse(reader.showMenuBarStatus)
        XCTAssertTrue(reader.enableKeyboardShortcut)
        XCTAssertTrue(reader.allowAggressiveScheduledClean)
        XCTAssertEqual(reader.notificationStyle, .detailed)

        // Verify per-property Observation tracking: mutating an unrelated
        // property does NOT fire the change handler for `isPaused`.
        let observedPausedChange = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = reader.isPaused
        } onChange: {
            observedPausedChange.withLock { $0 = true }
        }
        reader.fullDiskAccessGranted = true
        XCTAssertFalse(observedPausedChange.withLock { $0 }, "unrelated property write must not invalidate isPaused observers")

        reader.isPaused = true
        XCTAssertTrue(observedPausedChange.withLock { $0 }, "mutating isPaused must notify its observer")
    }

    func test_observablePreferences_coerceStringTypedDefaultsLikeUserDefaults() {
        let suiteName = "AppStateTests-coerce-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Simulates launch args (`-isPaused YES`) or `defaults write ... 1`.
        defaults.set("YES", forKey: StorageKey.isPaused)
        defaults.set("0", forKey: StorageKey.showMenuBarStatus)
        defaults.set("1", forKey: StorageKey.enableKeyboardShortcut)
        defaults.set("3600", forKey: StorageKey.scheduleIntervalRaw)

        let state = AppState(persistenceURL: tempURL, defaults: defaults)
        XCTAssertTrue(state.isPaused)
        XCTAssertFalse(state.showMenuBarStatus)
        XCTAssertTrue(state.enableKeyboardShortcut)
        XCTAssertEqual(state.scheduleInterval, .oneHour)
    }

    func test_observablePreferences_malformedValuesFallBackToDefaults() {
        let suiteName = "AppStateTests-malformed-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("not-a-number", forKey: StorageKey.scheduleIntervalRaw)
        defaults.set("maybe", forKey: StorageKey.showMenuBarStatus)

        let state = AppState(persistenceURL: tempURL, defaults: defaults)
        XCTAssertEqual(state.scheduleInterval, .fourHours, "malformed interval must not silently become .manual (0)")
        XCTAssertTrue(state.showMenuBarStatus, "malformed bool must fall back to its default")
    }

    func test_strategyFor_fallsBackWhenStoredStrategyIsUnsupported() throws {
        let keyboard = try XCTUnwrap(PrivacyTarget.allTargets.first { $0.id == "keyboard-profiling" })
        XCTAssertEqual(keyboard.supportedStrategies, [.deleteDatabases])

        let state = AppState(persistenceURL: tempURL)
        state.targetStrategies[keyboard.id] = .replaceWithFile

        XCTAssertEqual(state.strategyFor(keyboard), .deleteDatabases,
                       "unsupported persisted strategy must fall back to target.defaultStrategy")
    }
}
