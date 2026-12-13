import XCTest
@testable import BananaBlitz

/// Covers the unattended-run strategy sanitiser. Scheduled cleans have no
/// confirmation gate, so the destructive "Lock with Immutable File" strategy
/// must be downgraded to a plain wipe unless the user has explicitly opted in.
final class SchedulerServiceTests: XCTestCase {

    private var tempURL: URL!

    private static let userDefaultsKeysToClear: [String] = [
        StorageKey.selectedLevelRaw,
        StorageKey.scheduleIntervalRaw,
        StorageKey.notificationStyleRaw,
        StorageKey.isPaused,
        StorageKey.globalStrategyRaw,
        StorageKey.allowAggressiveScheduledClean,
    ]

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bananablitz-sched-\(UUID().uuidString).json")
        clearUserDefaults()
    }

    override func tearDownWithError() throws {
        if let url = tempURL {
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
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

    private func makeTarget(_ id: String, strategies: [CleaningStrategy]) -> PrivacyTarget {
        PrivacyTarget(
            id: id,
            name: id,
            description: "",
            path: "~/Library/\(id)",
            level: .basic,
            sideEffect: "",
            supportedStrategies: strategies,
            defaultStrategy: strategies.first ?? .wipeContents,
            isSpecificFile: false
        )
    }

    func test_sanitiseForUnattendedRun_downgradesAggressiveWhenNotAllowed() {
        let jobs = [
            CleaningJob(target: makeTarget("a", strategies: [.wipeContents, .replaceWithFile]),
                        strategy: .replaceWithFile),
            CleaningJob(target: makeTarget("b", strategies: [.wipeContents]),
                        strategy: .wipeContents),
            CleaningJob(target: makeTarget("c", strategies: [.deleteDatabases]),
                        strategy: .deleteDatabases),
        ]

        let safe = SchedulerService.sanitiseForUnattendedRun(jobs, allowAggressive: false)

        XCTAssertEqual(safe.count, 3)
        XCTAssertEqual(safe[0].strategy, .wipeContents, "aggressive lock must be downgraded")
        XCTAssertEqual(safe[1].strategy, .wipeContents)
        XCTAssertEqual(safe[2].strategy, .deleteDatabases, "non-aggressive strategies unchanged")
        XCTAssertEqual(safe.map(\.target.id), ["a", "b", "c"], "targets preserved 1:1 and in order")
    }

    func test_sanitiseForUnattendedRun_passesThroughWhenAllowed() {
        let jobs = [
            CleaningJob(target: makeTarget("a", strategies: [.wipeContents, .replaceWithFile]),
                        strategy: .replaceWithFile),
        ]
        let kept = SchedulerService.sanitiseForUnattendedRun(jobs, allowAggressive: true)
        XCTAssertEqual(kept[0].strategy, .replaceWithFile, "opt-in keeps the aggressive strategy")
    }

    /// The downgrade is only valid if every `replaceWithFile`-capable target
    /// also supports `wipeContents`. Enforce that invariant across the registry
    /// so a future target can't silently make the downgrade pick an
    /// unsupported strategy.
    func test_everyAggressiveTargetAlsoSupportsWipe() {
        for target in PrivacyTarget.allTargets where target.supportedStrategies.contains(.replaceWithFile) {
            XCTAssertTrue(
                target.supportedStrategies.contains(.wipeContents),
                "\(target.id) supports replaceWithFile but not wipeContents — unattended downgrade would be invalid"
            )
        }
    }

    // MARK: - Wiring (snapshot -> sanitise -> flag) used by performScheduledClean

    func test_unattendedJobs_downgradesAggressiveWhenFlagOff() {
        let state = AppState(persistenceURL: tempURL)
        state.setDefaultTargets(for: .basic)
        let t = PrivacyTarget.basicTargets[0]
        state.setStrategy(.replaceWithFile, for: t)
        state.allowAggressiveScheduledClean = false

        let jobs = SchedulerService.unattendedJobs(for: state)
        let job = jobs.first { $0.target.id == t.id }
        XCTAssertEqual(job?.strategy, .wipeContents, "scheduled run must downgrade the lock by default")
    }

    func test_unattendedJobs_keepsAggressiveWhenFlagOn() {
        let state = AppState(persistenceURL: tempURL)
        state.setDefaultTargets(for: .basic)
        let t = PrivacyTarget.basicTargets[0]
        state.setStrategy(.replaceWithFile, for: t)
        state.allowAggressiveScheduledClean = true

        let jobs = SchedulerService.unattendedJobs(for: state)
        let job = jobs.first { $0.target.id == t.id }
        XCTAssertEqual(job?.strategy, .replaceWithFile, "opt-in keeps the lock on schedule")
    }

    // MARK: - Mutex not leaked on the empty-workload path

    func test_performScheduledClean_emptyWorkloadDoesNotLeakMutex() {
        let scheduler = SchedulerService()
        let state = AppState(persistenceURL: tempURL) // no enabled targets
        scheduler.attachStateForTesting(state)

        scheduler.performScheduledClean()

        XCTAssertFalse(state.isCurrentlyCleaning, "empty workload must not acquire the mutex")
        XCTAssertTrue(state.beginCleaningIfIdle(), "mutex must remain acquirable")
        state.endCleaning()
    }

    /// Drives the *real* async clean→complete path (with a spy back-end and a
    /// silent all-success workload, so no UNUserNotificationCenter call fires)
    /// and asserts the mutex is released and results recorded on completion —
    /// the failure mode centralizing the mutex risked (a stuck-true flag would
    /// block every future clean forever).
    func test_performScheduledClean_releasesMutexAndRecordsResultsOnCompletion() {
        let spy = SpyCleaner()
        let scheduler = SchedulerService(cleaner: spy)
        let state = AppState(persistenceURL: tempURL)
        state.setDefaultTargets(for: .basic)
        state.notificationStyle = .silent // avoid notification delivery in the test bundle
        scheduler.attachStateForTesting(state)

        let released = expectation(description: "mutex released after completion")
        func poll() {
            if !state.isCurrentlyCleaning {
                released.fulfill()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: poll)
            }
        }

        scheduler.performScheduledClean()
        XCTAssertTrue(state.isCurrentlyCleaning, "mutex should be held while the clean runs")
        poll()
        wait(for: [released], timeout: 5)

        XCTAssertFalse(state.isCurrentlyCleaning, "mutex must be released after a completed run")
        XCTAssertEqual(state.cleaningHistory.count, PrivacyTarget.basicTargets.count,
                       "every job's result should be recorded")
        XCTAssertNotNil(scheduler.nextCleanDate, "next clean date should be set after a run")
        XCTAssertEqual(spy.receivedJobCount, PrivacyTarget.basicTargets.count)
    }

    // MARK: - Catch-up runs only for a *missed* fire

    func test_catchUp_doesNotRunWhenNeverCleaned() {
        let spy = SpyCleaner()
        let scheduler = SchedulerService(cleaner: spy)
        let state = AppState(persistenceURL: tempURL)
        state.setDefaultTargets(for: .basic)
        state.notificationStyle = .silent
        scheduler.attachStateForTesting(state)
        XCTAssertNil(state.lastCleanDate, "precondition: never cleaned")

        scheduler.catchUpIfOverdue()

        XCTAssertFalse(state.isCurrentlyCleaning, "a never-cleaned install must not start an unattended clean")
        XCTAssertEqual(spy.receivedJobCount, 0)
    }

    func test_catchUp_runsWhenAFireWasMissed() {
        let spy = SpyCleaner()
        let scheduler = SchedulerService(cleaner: spy)
        let state = AppState(persistenceURL: tempURL)
        state.setDefaultTargets(for: .basic)
        state.notificationStyle = .silent
        state.lastCleanDate = Date().addingTimeInterval(-2 * state.scheduleInterval.rawValue)
        scheduler.attachStateForTesting(state)

        let released = expectation(description: "catch-up clean completed")
        func poll() {
            if !state.isCurrentlyCleaning {
                released.fulfill()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: poll)
            }
        }

        scheduler.catchUpIfOverdue()
        XCTAssertTrue(state.isCurrentlyCleaning, "an overdue install must catch up immediately")
        poll()
        wait(for: [released], timeout: 5)

        XCTAssertEqual(spy.receivedJobCount, PrivacyTarget.basicTargets.count)
    }

    // MARK: - Launch bootstrap gating

    func test_shouldBootstrap_requiresCompletedOnboardingAndNonUnitTestHost() {
        XCTAssertTrue(BananaBlitzApp.shouldBootstrap(hasCompletedOnboarding: true, isRunningUnitTests: false))
        XCTAssertFalse(BananaBlitzApp.shouldBootstrap(hasCompletedOnboarding: false, isRunningUnitTests: false))
        XCTAssertFalse(BananaBlitzApp.shouldBootstrap(hasCompletedOnboarding: true, isRunningUnitTests: true))
        XCTAssertFalse(BananaBlitzApp.shouldBootstrap(hasCompletedOnboarding: false, isRunningUnitTests: true))
    }

    func test_prepareCompletedLaunch_honoursPersistedEmptyTargetsWithoutReDefaulting() {
        // Persist an explicit empty target selection (user unchecked every target).
        do {
            let writer = AppState(persistenceURL: tempURL)
            writer.setDefaultTargets(for: .basic)
            writer.setTargets(PrivacyTarget.targetsInLevel(.basic), enabled: false)
        }

        let spy = SpyCleaner()
        let scheduler = SchedulerService(cleaner: spy)
        let state = AppState(persistenceURL: tempURL)
        state.notificationStyle = .silent
        state.lastCleanDate = Date().addingTimeInterval(-2 * state.scheduleInterval.rawValue)
        XCTAssertTrue(state.didLoadPersistedState)
        XCTAssertTrue(state.enabledTargetIDs.isEmpty)

        BananaBlitzApp.prepareCompletedLaunch(appState: state, scheduler: scheduler)
        defer { scheduler.stop() }

        XCTAssertFalse(state.isCurrentlyCleaning, "catch-up must not run when user disabled every target")
        XCTAssertEqual(spy.receivedJobCount, 0)
        XCTAssertTrue(state.enabledTargetIDs.isEmpty, "persisted empty selection must stay empty")
    }

    func test_prepareCompletedLaunch_pausesScheduleWhenStateFailedToLoad() throws {
        try Data("not-valid-json".utf8).write(to: tempURL)

        let spy = SpyCleaner()
        let scheduler = SchedulerService(cleaner: spy)
        let state = AppState(persistenceURL: tempURL)
        state.notificationStyle = .silent
        XCTAssertTrue(state.didFailToLoadPersistedState)

        BananaBlitzApp.prepareCompletedLaunch(appState: state, scheduler: scheduler)
        defer { scheduler.stop() }
        state.flushPersistence()

        XCTAssertTrue(state.isPaused, "corrupt state load must pause unattended scheduling")
        XCTAssertFalse(scheduler.isActive)
        XCTAssertTrue(state.enabledTargetIDs.isEmpty, "corrupt state load must not re-enable defaults")

        // Second launch after corrupt file was backed up must still keep targets empty
        // rather than treating the missing file as a fresh install and enabling defaults.
        let secondScheduler = SchedulerService(cleaner: SpyCleaner())
        let secondState = AppState(persistenceURL: tempURL)
        secondState.notificationStyle = .silent
        BananaBlitzApp.prepareCompletedLaunch(appState: secondState, scheduler: secondScheduler)
        defer { secondScheduler.stop() }

        XCTAssertTrue(secondState.didLoadPersistedState)
        XCTAssertTrue(secondState.enabledTargetIDs.isEmpty,
                      "second launch after corrupt state recovery must not re-enable default targets")
    }

    func test_nextFireDate_preservesRemainingTimeAcrossWakeAndRelaunch() {
        let now = Date(timeIntervalSince1970: 100_000)
        let interval = ScheduleInterval.twentyFourHours.rawValue
        let lastClean = now.addingTimeInterval(-23 * 3600) // cleaned 23h ago

        let next = SchedulerService.nextFireDate(
            interval: interval,
            lastCleanDate: lastClean,
            existingNextCleanDate: nil,
            now: now
        )
        XCTAssertEqual(next.timeIntervalSince(now), 3600, accuracy: 0.01,
                       "should fire in remaining 1h, not push out a full 24h")

        // Overdue lastCleanDate falls back to now + interval (catch-up handles immediate fire).
        let overdue = SchedulerService.nextFireDate(
            interval: interval,
            lastCleanDate: now.addingTimeInterval(-30 * 3600),
            existingNextCleanDate: nil,
            now: now
        )
        XCTAssertEqual(overdue.timeIntervalSince(now), interval, accuracy: 0.01)

        // When never cleaned, a valid future existingNextCleanDate is preserved on wake.
        let preserved = SchedulerService.nextFireDate(
            interval: ScheduleInterval.fourHours.rawValue,
            lastCleanDate: nil,
            existingNextCleanDate: now.addingTimeInterval(1800),
            now: now
        )
        XCTAssertEqual(preserved.timeIntervalSince(now), 1800, accuracy: 0.01)
    }

    func test_updateSchedule_intervalChangeWhenNeverCleanedRecomputesFromNow() {
        let scheduler = SchedulerService(cleaner: SpyCleaner())
        let state = AppState(persistenceURL: tempURL)
        state.scheduleInterval = .oneHour
        state.lastCleanDate = nil
        scheduler.attachStateForTesting(state)
        defer { scheduler.stop() }

        scheduler.updateSchedule()
        let oneHourDate = try! XCTUnwrap(scheduler.nextCleanDate)
        XCTAssertEqual(oneHourDate.timeIntervalSinceNow, ScheduleInterval.oneHour.rawValue, accuracy: 5)

        // Wake preserves existing fire date when never cleaned.
        scheduler.updateSchedule(preserveExistingIfNeverCleaned: true)
        XCTAssertEqual(scheduler.nextCleanDate, oneHourDate)

        // Changing interval from 1h → 24h must NOT keep the old 1h fire date.
        state.scheduleInterval = .twentyFourHours
        scheduler.updateSchedule()
        let twentyFourHourDate = try! XCTUnwrap(scheduler.nextCleanDate)
        XCTAssertEqual(twentyFourHourDate.timeIntervalSinceNow, ScheduleInterval.twentyFourHours.rawValue, accuracy: 5,
                       "lengthening interval on a never-cleaned install must push nextCleanDate out to 24h")
    }

    func test_performScheduledClean_emptyTargetsAdvancesNextCleanDate() {
        let spy = SpyCleaner()
        let scheduler = SchedulerService(cleaner: spy)
        let state = AppState(persistenceURL: tempURL)
        state.scheduleInterval = .oneHour
        state.enabledTargetIDs = []
        scheduler.attachStateForTesting(state)
        defer { scheduler.stop() }

        scheduler.updateSchedule()
        // Simulate timer firing with a past nextCleanDate.
        scheduler.nextCleanDate = Date().addingTimeInterval(-10)
        XCTAssertEqual(scheduler.timeUntilNextClean, "Imminent")

        scheduler.performScheduledClean()

        XCTAssertEqual(spy.receivedJobCount, 0)
        let updated = try! XCTUnwrap(scheduler.nextCleanDate)
        XCTAssertGreaterThan(updated.timeIntervalSinceNow, 3500,
                             "empty-target fire must advance nextCleanDate instead of sticking on Imminent")
    }

    func test_performManualClean_rearmsScheduleFromCompletion() {
        let spy = SpyCleaner()
        let scheduler = SchedulerService(cleaner: spy)
        let state = AppState(persistenceURL: tempURL)
        state.setDefaultTargets(for: .basic)
        state.scheduleInterval = .fourHours
        // Last clean was 3h50m ago, so schedule would fire in ~10m.
        state.lastCleanDate = Date().addingTimeInterval(-(3 * 3600 + 50 * 60))
        scheduler.attachStateForTesting(state)
        defer { scheduler.stop() }

        scheduler.updateSchedule()
        let beforeManual = try! XCTUnwrap(scheduler.nextCleanDate)
        XCTAssertLessThan(beforeManual.timeIntervalSinceNow, 15 * 60)

        let done = expectation(description: "manual clean finished")
        scheduler.performManualClean { _ in done.fulfill() }
        wait(for: [done], timeout: 5)

        let afterManual = try! XCTUnwrap(scheduler.nextCleanDate)
        XCTAssertEqual(afterManual.timeIntervalSinceNow, ScheduleInterval.fourHours.rawValue, accuracy: 5,
                       "manual clean must re-arm the timer for a full interval from now")
    }

    func test_dryRunPresentation_intersectsReviewedJobsWithCurrentlyEnabledTargets() {
        let basic = PrivacyTarget.basicTargets
        XCTAssertGreaterThanOrEqual(basic.count, 2)
        let reports = basic.map {
            DryRunReport(target: $0, strategy: .wipeContents, bytesAtRisk: 0, itemsAtRisk: 0, action: "Empty")
        }
        let presentation = DryRunPresentation(reports: reports)

        // User unchecks the first target while Confirm Blitz is open.
        let stillEnabled = Set(basic.dropFirst().map(\.id))
        let filtered = presentation.jobs(enabledTargetIDs: stillEnabled)

        XCTAssertEqual(filtered.count, basic.count - 1)
        XCTAssertFalse(filtered.contains { $0.target.id == basic[0].id },
                       "target disabled while Confirm Blitz was open must not run")
    }

    func test_performManualClean_executesReviewedJobsRatherThanFreshSnapshot() {
        let spy = SpyCleaner()
        let scheduler = SchedulerService(cleaner: spy)
        let state = AppState(persistenceURL: tempURL)
        state.setDefaultTargets(for: .basic)
        scheduler.attachStateForTesting(state)

        // Snapshot previewed plan (wipeContents), then mutate AppState to Lock
        // while the confirmation window is open.
        let reviewedJobs = state.snapshotCleaningJobs()
        let first = PrivacyTarget.basicTargets[0]
        state.setStrategy(.replaceWithFile, for: first)

        let done = expectation(description: "manual clean finished")
        scheduler.performManualClean(jobs: reviewedJobs) { results in
            XCTAssertEqual(results.count, reviewedJobs.count)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        XCTAssertEqual(spy.receivedStrategies[first.id], .wipeContents,
                       "must run the reviewed wipe strategy, not the unreviewed Lock mutation")
    }

    func test_prepareCompletedLaunch_runsCatchUpWhenOverdueWithEnabledTargets() {
        let spy = SpyCleaner()
        let scheduler = SchedulerService(cleaner: spy)
        let state = AppState(persistenceURL: tempURL)
        state.setDefaultTargets(for: .basic)
        state.notificationStyle = .silent
        state.lastCleanDate = Date().addingTimeInterval(-2 * state.scheduleInterval.rawValue)

        let released = expectation(description: "launch catch-up completed")
        func poll() {
            if !state.isCurrentlyCleaning {
                released.fulfill()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: poll)
            }
        }

        BananaBlitzApp.prepareCompletedLaunch(appState: state, scheduler: scheduler)
        defer { scheduler.stop() }
        XCTAssertTrue(state.isCurrentlyCleaning)
        poll()
        wait(for: [released], timeout: 5)

        XCTAssertEqual(spy.receivedJobCount, PrivacyTarget.basicTargets.count)
    }

    func test_prepareCompletedLaunch_skipsReconfigureWhenAlreadyConfigured() {
        let spy = SpyCleaner()
        let scheduler = SchedulerService(cleaner: spy)
        let state = AppState(persistenceURL: tempURL)
        state.setDefaultTargets(for: .basic)
        state.notificationStyle = .silent

        scheduler.configure(with: state)
        defer { scheduler.stop() }
        let fixedNextClean = Date().addingTimeInterval(600)
        scheduler.nextCleanDate = fixedNextClean

        // Simulates first popover open after `finishOnboarding()` already called `configure`.
        BananaBlitzApp.prepareCompletedLaunch(appState: state, scheduler: scheduler)

        XCTAssertEqual(scheduler.nextCleanDate, fixedNextClean,
                       "already-configured scheduler must not push nextCleanDate forward")
    }

    func test_stop_detachesStateSoUpdateScheduleCannotReArmMidOnboarding() {
        let scheduler = SchedulerService(cleaner: SpyCleaner())
        let state = AppState(persistenceURL: tempURL)
        state.notificationStyle = .silent

        scheduler.configure(with: state)
        XCTAssertTrue(scheduler.isConfigured)
        XCTAssertTrue(scheduler.isActive)

        scheduler.stop()
        XCTAssertFalse(scheduler.isConfigured)
        XCTAssertFalse(scheduler.isActive)

        scheduler.updateSchedule()
        XCTAssertFalse(scheduler.isActive, "updateSchedule must remain dormant after stop() until reconfigured")
    }
}

/// Records the jobs it was handed and returns all-success results without
/// touching the filesystem.
private final class SpyCleaner: CleaningEngine {
    var receivedJobCount = 0
    var receivedStrategies: [String: CleaningStrategy] = [:]
    func cleanAll(jobs: [CleaningJob]) -> [CleaningResult] {
        receivedJobCount = jobs.count
        receivedStrategies = Dictionary(uniqueKeysWithValues: jobs.map { ($0.target.id, $0.strategy) })
        return jobs.map {
            CleaningResult(targetID: $0.target.id, strategy: $0.strategy, bytesReclaimed: 0, success: true)
        }
    }
}
