import Foundation
import Observation
import UserNotifications
import AppKit
import SwiftUI

/// Manages periodic automated cleaning based on user-configured schedule.
///
/// Hardened against three real-world failure modes the Timer-only version had:
///   1. Sleep — `Timer.scheduledTimer` doesn't fire while the Mac is asleep.
///      We re-check on `NSWorkspace.didWakeNotification`.
///   2. Relaunch — if the app quits or restarts after the scheduled fire,
///      `lastCleanDate` is compared against `Date()` on `configure(with:)`
///      and an immediate catch-up clean runs if a fire was missed. An install
///      that has never cleaned is not "overdue"; it waits for its first
///      scheduled fire.
///   3. Paused-mid-fire — `performScheduledClean` re-checks `isPaused` at
///      fire time, in case the user paused between schedule and timer fire.
@Observable
final class SchedulerService {
    var nextCleanDate: Date?
    var isActive: Bool = false
    /// True once `configure(with:)` has attached state and armed the scheduler,
    /// cleared by `stop()`. Lets launch/popover bootstrap skip redundant
    /// re-configuration after onboarding already configured the scheduler.
    @ObservationIgnored private(set) var isConfigured: Bool = false

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private weak var appState: AppState?
    private let cleaner: CleaningEngine
    private let log = AppLog.scheduler

    @ObservationIgnored private var wakeObserver: NSObjectProtocol?

    /// `cleaner` is injectable so tests can drive the real clean/complete/
    /// release path with a spy back-end. Production uses the shared cleaner.
    init(cleaner: CleaningEngine = PrivacyCleaner.shared) {
        self.cleaner = cleaner
    }

    deinit {
        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    // MARK: - Configuration

    /// Wire up with the app state and start scheduling.
    func configure(with state: AppState) {
        self.appState = state
        self.isConfigured = true
        requestNotificationPermission()
        installWakeObserver()
        catchUpIfOverdue()
        updateSchedule()
    }

    /// Test seam: attach state without installing observers or requesting
    /// notification permission (the latter is unavailable in a logic-test
    /// bundle). Not used in production — production goes through `configure`.
    func attachStateForTesting(_ state: AppState) {
        self.appState = state
    }

    /// Compute the next fire date without resetting progress on wake or relaunch:
    /// uses `lastCleanDate + interval` when still in the future, or preserves a
    /// valid future `existingNextCleanDate` when no clean has run yet.
    static func nextFireDate(
        interval: TimeInterval,
        lastCleanDate: Date?,
        existingNextCleanDate: Date?,
        now: Date = Date()
    ) -> Date {
        let maxDate = now.addingTimeInterval(interval)
        if let last = lastCleanDate {
            let due = last.addingTimeInterval(interval)
            if due > now && due <= maxDate {
                return due
            }
            return maxDate
        }
        if let existing = existingNextCleanDate, existing > now && existing <= maxDate {
            return existing
        }
        return maxDate
    }

    /// Rebuild the timer based on current app state settings.
    ///
    /// Pass `preserveExistingIfNeverCleaned: true` only on system wake so a
    /// never-cleaned install keeps its remaining countdown across sleep, while
    /// explicit interval changes (e.g. 1h → 24h) immediately recompute from now.
    func updateSchedule(preserveExistingIfNeverCleaned: Bool = false) {
        dispatchPrecondition(condition: .onQueue(.main))
        timer?.invalidate()
        timer = nil

        guard let state = appState, !state.isPaused else {
            isActive = false
            nextCleanDate = nil
            return
        }

        let interval = state.scheduleInterval
        guard interval != .manual else {
            isActive = false
            nextCleanDate = nil
            return
        }

        let fireDate = Self.nextFireDate(
            interval: interval.rawValue,
            lastCleanDate: state.lastCleanDate,
            existingNextCleanDate: preserveExistingIfNeverCleaned ? nextCleanDate : nil
        )
        isActive = true
        nextCleanDate = fireDate

        let scheduled = Timer(fire: fireDate, interval: interval.rawValue, repeats: true) { [weak self] _ in
            self?.performScheduledClean()
        }
        // Allow macOS to coalesce timer wakeups (10% of interval, capped at 5 min)
        // so this always-running menu bar utility stays energy-efficient.
        scheduled.tolerance = min(interval.rawValue * 0.1, 300)
        // Allow the timer to fire even while the run loop is in tracking mode.
        RunLoop.main.add(scheduled, forMode: .common)
        timer = scheduled
    }

    /// Stop all scheduled cleaning and detach state so wake events or
    /// onboarding pickers cannot re-arm the schedule before onboarding finishes.
    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        timer?.invalidate()
        timer = nil
        isActive = false
        nextCleanDate = nil
        isConfigured = false
        appState = nil
    }

    // MARK: - Catch-up

    /// If a scheduled fire was missed (sleep, relaunch, etc.), run immediately.
    ///
    /// Only a *missed* fire counts. With no `lastCleanDate` there is nothing to
    /// be overdue from — running here would start an unattended clean the
    /// moment onboarding finishes (and on every launch until one succeeds),
    /// which the user may have deliberately skipped. Internal rather than
    /// private so the rule is unit-testable.
    func catchUpIfOverdue() {
        guard let state = appState, !state.isPaused else { return }
        let interval = state.scheduleInterval.rawValue
        guard interval > 0 else { return }

        guard let last = state.lastCleanDate else {
            log.debug("Catch-up skipped: no previous clean to be overdue from")
            return
        }
        let elapsed = Date().timeIntervalSince(last)
        guard elapsed >= interval else { return }

        log.info("Catch-up clean: last=\(last, privacy: .public), elapsed=\(elapsed)s, interval=\(interval)s")
        performScheduledClean()
    }

    // MARK: - Wake Observer

    private func installWakeObserver() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.log.debug("System woke — re-checking schedule")
            self?.catchUpIfOverdue()
            self?.updateSchedule(preserveExistingIfNeverCleaned: true)
        }
    }

    // MARK: - Cleaning

    /// Execute a scheduled clean of all enabled targets.
    /// Called on the main thread (from the run-loop timer).
    func performScheduledClean() {
        guard let state = appState else { return }
        // Re-check pause state at fire time — user may have paused after the
        // timer was scheduled.
        guard !state.isPaused else {
            log.debug("Scheduled fire skipped: paused")
            return
        }

        // Snapshot the workload on the main thread before going to background.
        // Unattended runs have no confirmation gate, so downgrade the
        // destructive "Lock with Immutable File" strategy to a non-destructive
        // wipe unless the user has explicitly opted in.
        let jobs = Self.unattendedJobs(for: state)
        guard !jobs.isEmpty else {
            log.debug("Scheduled fire skipped: no enabled targets")
            if isActive {
                // Advance the displayed countdown rather than leaving it stuck
                // in the past ("Imminent") while the user has all targets off.
                updateSchedule()
            }
            return
        }

        guard beginCleaning(state: state, source: "scheduled") else {
            // Another clean is in flight; keep the displayed countdown honest
            // for the next opportunity rather than leaving it in the past.
            nextCleanDate = Date().addingTimeInterval(state.scheduleInterval.rawValue)
            return
        }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let detailed = self.cleaner.cleanAllDetailed(jobs: jobs)
            let results = detailed.map(\.result)
            let stateUpdates = Self.postCleanStateUpdates(from: detailed)

            DispatchQueue.main.async {
                state.addResults(results)
                self.finishCleaning(state: state)
                if !stateUpdates.isEmpty {
                    state.applyTargetStates(stateUpdates)
                } else {
                    self.refreshScanCache(for: state)
                }
                if self.isActive {
                    self.updateSchedule()
                } else if self.appState != nil, !state.isPaused, state.scheduleInterval != .manual {
                    self.nextCleanDate = Date().addingTimeInterval(state.scheduleInterval.rawValue)
                } else {
                    self.nextCleanDate = nil
                }

                let failures = results.filter { !$0.success }
                if !failures.isEmpty {
                    // Even in `.silent` mode, surface failures — silent
                    // success is fine, but silent failure for a privacy
                    // tool is worse than an unwanted notification.
                    self.sendFailureNotification(failures: failures)
                } else if state.notificationStyle != .silent {
                    self.sendCleanNotification(results: results, state: state)
                }
            }
        }
    }

    /// Execute a manual "Blitz Now" clean.
    ///
    /// Pass `jobs` to execute the exact plan shown in the confirmation window
    /// rather than re-snapshotting `AppState`.
    ///
    /// `completion` receives an empty array both when nothing was cleaned *and*
    /// when the run was skipped because another clean is already in flight, so
    /// callers that need to distinguish "skipped" should pre-check
    /// `AppState.isCurrentlyCleaning` (as the menu bar does).
    func performManualClean(
        jobs explicitJobs: [CleaningJob]? = nil,
        completion: @escaping ([CleaningResult]) -> Void
    ) {
        guard let state = appState else {
            completion([])
            return
        }

        // Use the reviewed plan when supplied, otherwise snapshot on main.
        let jobs = explicitJobs ?? state.snapshotCleaningJobs()
        guard !jobs.isEmpty else {
            completion([])
            return
        }

        guard beginCleaning(state: state, source: "manual") else {
            completion([])
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let detailed = self.cleaner.cleanAllDetailed(jobs: jobs)
            let results = detailed.map(\.result)
            let stateUpdates = Self.postCleanStateUpdates(from: detailed)

            DispatchQueue.main.async {
                state.addResults(results)
                self.finishCleaning(state: state)
                if !stateUpdates.isEmpty {
                    state.applyTargetStates(stateUpdates)
                } else {
                    self.refreshScanCache(for: state)
                }

                if self.isActive {
                    // Re-arm the actual timer (not just `nextCleanDate`) so
                    // the next unattended clean matches the displayed countdown.
                    self.updateSchedule()
                }

                completion(results)
            }
        }
    }

    /// "Blitz Now" from the confirmation window: run the reviewed `jobs`, then
    /// record the outcome on `AppState` for the popover. A skipped run (another
    /// clean in flight) leaves the previous outcome untouched.
    func performManualCleanRecordingOutcome(jobs: [CleaningJob]? = nil) {
        performManualClean(jobs: jobs) { [weak self] results in
            guard !results.isEmpty, let state = self?.appState else { return }
            state.lastManualCleanOutcome = ManualCleanOutcome(results: results)
        }
    }

    private func beginCleaning(state: AppState, source: String) -> Bool {
        // `AppState.isCurrentlyCleaning` is the single source of truth for the
        // mutex, shared with the onboarding first-run clean.
        guard state.beginCleaningIfIdle() else {
            log.debug("\(source, privacy: .public) clean skipped: another clean is already running")
            return false
        }
        return true
    }

    private func finishCleaning(state: AppState) {
        state.endCleaning()
    }

    private static func postCleanStateUpdates(
        from detailed: [DetailedCleaningResult]
    ) -> [String: TargetPostCleanState] {
        var updates: [String: TargetPostCleanState] = [:]
        updates.reserveCapacity(detailed.count)
        for item in detailed {
            if let state = item.postCleanState {
                updates[item.result.targetID] = state
            }
        }
        return updates
    }

    /// The popover and the Targets tab show cached sizes. Refresh them after
    /// a clean so they stop reporting the bytes that were just removed.
    func refreshScanCache(for state: AppState) {
        DispatchQueue.global(qos: .utility).async {
            let summary = TargetScanner.shared.summariseAll()
            DispatchQueue.main.async {
                state.applyScanSummary(summary)
            }
        }
    }

    /// The jobs an unattended run will actually execute: the current workload
    /// snapshot with aggressive locks downgraded unless the user opted in.
    /// Extracted so the snapshot→sanitise→flag wiring is unit-testable without
    /// driving the async clean. **Main-thread only** (reads observable UI state).
    static func unattendedJobs(for state: AppState) -> [CleaningJob] {
        sanitiseForUnattendedRun(
            state.snapshotCleaningJobs(),
            allowAggressive: state.allowAggressiveScheduledClean
        )
    }

    /// Coerce the destructive `replaceWithFile` ("Lock with Immutable File")
    /// strategy down to a non-destructive `wipeContents` for unattended
    /// (scheduled / catch-up / wake) runs, unless the user has opted in.
    /// Every `replaceWithFile`-capable target also supports `wipeContents`,
    /// so the downgrade is always a valid strategy for the target.
    static func sanitiseForUnattendedRun(_ jobs: [CleaningJob], allowAggressive: Bool) -> [CleaningJob] {
        guard !allowAggressive else { return jobs }
        return jobs.map { job in
            guard job.strategy.isAggressive else { return job }
            return CleaningJob(target: job.target, strategy: .wipeContents)
        }
    }

    // MARK: - Notifications

    private func requestNotificationPermission() {
        // The system permission alert would block UI tests and is unavailable in logic tests.
        guard !LaunchConfiguration.isUITesting && !LaunchConfiguration.isRunningUnitTests else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] _, error in
            if let error = error {
                self?.log.error("Notification authorisation failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func sendCleanNotification(results: [CleaningResult], state: AppState) {
        let content = UNMutableNotificationContent()
        content.title = "🍌 BananaBlitz"
        content.sound = .default

        let totalBytes = results.reduce(Int64(0)) { $0 + $1.bytesReclaimed }
        let successCount = results.filter(\.success).count
        let failCount = results.count - successCount

        switch state.notificationStyle {
        case .silent:
            return
        case .summary:
            let skippedCount = results.filter { $0.note != nil }.count
            let cleanedCount = successCount - skippedCount
            var body = "Cleaned \(cleanedCount) target\(cleanedCount == 1 ? "" : "s")"
            body += " · \(totalBytes.formattedBytes) reclaimed"
            if skippedCount > 0 {
                body += " · \(skippedCount) locked, skipped"
            }
            if failCount > 0 {
                body += " · \(failCount) failed"
            }
            content.body = body
        case .detailed:
            let lines = results.prefix(10).map { result in
                let name = result.targetName
                let mark = result.note != nil ? "🔒" : (result.success ? "✓" : "✗")
                return "\(mark) \(name) (\(result.bytesReclaimed.formattedBytes))"
            }
            content.body = lines.joined(separator: "\n")
        }

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            if let error = error {
                self?.log.error("Failed to deliver notification: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Always-on alert when a scheduled clean has at least one failure.
    /// Bypasses `notificationStyle` — silent failure is unacceptable for a
    /// privacy tool the user trusts to keep things empty.
    private func sendFailureNotification(failures: [CleaningResult]) {
        let content = UNMutableNotificationContent()
        content.title = "🍌 BananaBlitz — clean failed"
        content.sound = .default
        let names = failures.prefix(3).map { $0.targetName }.joined(separator: ", ")
        let suffix = failures.count > 3 ? " and \(failures.count - 3) more" : ""
        var body = "Could not clean: \(names)\(suffix)."
        if let reason = failures.first?.error, !reason.isEmpty {
            body += " \(reason)"
        }
        body += " Open BananaBlitz to investigate."
        content.body = body

        let request = UNNotificationRequest(
            identifier: "bananablitz.failure.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            if let error = error {
                self?.log.error("Failed to deliver failure notification: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Time Formatting

    /// Human-readable string for time until next clean.
    var timeUntilNextClean: String? {
        guard let next = nextCleanDate else { return nil }
        let interval = next.timeIntervalSinceNow
        guard interval > 0 else { return "Imminent" }

        let hours = Int(interval) / 3600
        let minutes = (Int(interval) % 3600) / 60

        if hours > 0 {
            return "in \(hours)h \(minutes)m"
        } else {
            return "in \(minutes)m"
        }
    }
}
