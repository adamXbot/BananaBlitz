import AppKit
import Observation
import SwiftUI

// MARK: - Supporting Enums

/// How notifications are displayed after auto-cleaning.
enum NotificationStyle: String, CaseIterable, Codable, Identifiable {
    case silent
    case summary
    case detailed

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .silent:   return "Silent"
        case .summary:  return "Summary"
        case .detailed: return "Detailed"
        }
    }

    /// What each choice does, for the ⓘ popover in Settings.
    var detail: String {
        switch self {
        case .silent:   return "Silent shows nothing after a successful automatic clean."
        case .summary:  return "Summary sends one notification with the number of targets cleaned and the bytes reclaimed."
        case .detailed: return "Detailed lists each target and its result."
        }
    }

    var icon: String {
        switch self {
        case .silent:   return "bell.slash"
        case .summary:  return "bell.badge"
        case .detailed: return "bell.badge.fill"
        }
    }
}

/// How frequently targets are automatically cleaned.
enum ScheduleInterval: Double, CaseIterable, Codable, Identifiable {
    case oneHour        = 3600
    case twoHours       = 7200
    case fourHours      = 14400
    case eightHours     = 28800
    case twelveHours    = 43200
    case twentyFourHours = 86400
    case manual         = 0

    var id: Double { rawValue }

    var displayName: String {
        switch self {
        case .oneHour:         return "Every hour"
        case .twoHours:        return "Every 2 hours"
        case .fourHours:       return "Every 4 hours"
        case .eightHours:      return "Every 8 hours"
        case .twelveHours:     return "Every 12 hours"
        case .twentyFourHours: return "Every 24 hours"
        case .manual:          return "Manual only"
        }
    }
}

// MARK: - Manual clean outcome

/// Summary of one manual blitz, shown inline in the popover.
struct ManualCleanOutcome: Equatable {
    let succeeded: Int
    let failed: Int
    /// Successful results that touched nothing because the target is locked.
    let skipped: Int
    let bytes: Int64

    init(results: [CleaningResult]) {
        succeeded = results.filter(\.success).count
        failed = results.count - succeeded
        skipped = results.filter { $0.note != nil }.count
        bytes = results.reduce(Int64(0)) { $0 + $1.bytesReclaimed }
    }
}

// MARK: - App State

/// Central observable state for the entire application.
/// Uses Swift's `@Observable` (macOS 14+) for per-property view tracking.
/// Simple preferences load once from `UserDefaults` at init and sync on write
/// (external `defaults write` changes apply on next launch); complex data
/// persists via JSON.
@Observable
final class AppState {

    // MARK: Simple Preferences (UserDefaults-backed)

    var hasCompletedOnboarding: Bool {
        didSet {
            if hasCompletedOnboarding != oldValue {
                defaults.set(hasCompletedOnboarding, forKey: StorageKey.hasCompletedOnboarding)
            }
        }
    }

    var selectedLevelRaw: String {
        didSet {
            if selectedLevelRaw != oldValue {
                defaults.set(selectedLevelRaw, forKey: StorageKey.selectedLevelRaw)
            }
        }
    }

    var scheduleIntervalRaw: Double {
        didSet {
            if scheduleIntervalRaw != oldValue {
                defaults.set(scheduleIntervalRaw, forKey: StorageKey.scheduleIntervalRaw)
            }
        }
    }

    var notificationStyleRaw: String {
        didSet {
            if notificationStyleRaw != oldValue {
                defaults.set(notificationStyleRaw, forKey: StorageKey.notificationStyleRaw)
            }
        }
    }

    var isPaused: Bool {
        didSet {
            if isPaused != oldValue {
                defaults.set(isPaused, forKey: StorageKey.isPaused)
            }
        }
    }

    var showMenuBarStatus: Bool {
        didSet {
            if showMenuBarStatus != oldValue {
                defaults.set(showMenuBarStatus, forKey: StorageKey.showMenuBarStatus)
            }
        }
    }

    var enableKeyboardShortcut: Bool {
        didSet {
            if enableKeyboardShortcut != oldValue {
                defaults.set(enableKeyboardShortcut, forKey: StorageKey.enableKeyboardShortcut)
            }
        }
    }

    var globalStrategyRaw: String {
        didSet {
            if globalStrategyRaw != oldValue {
                defaults.set(globalStrategyRaw, forKey: StorageKey.globalStrategyRaw)
            }
        }
    }

    /// Opt-in: allow unattended scheduled/catch-up cleans to run the destructive
    /// "Lock with Immutable File" strategy. Off by default — scheduled cleans
    /// have no confirmation gate, so by default any aggressive strategy is
    /// downgraded to a non-destructive wipe for unattended runs. See
    /// `SchedulerService.sanitiseForUnattendedRun`.
    var allowAggressiveScheduledClean: Bool {
        didSet {
            if allowAggressiveScheduledClean != oldValue {
                defaults.set(allowAggressiveScheduledClean, forKey: StorageKey.allowAggressiveScheduledClean)
            }
        }
    }

    // MARK: Tracked State

    var enabledTargetIDs: Set<String> = []
    var targetStrategies: [String: CleaningStrategy] = [:]
    var cleaningHistory: [CleaningResult] = []
    var lastCleanDate: Date?
    var isCurrentlyCleaning: Bool = false
    var totalBytesReclaimed: Int64 = 0

    /// Cached scan results — `targetID → bytes on disk`. Refreshed by the
    /// scheduler bootstrap and onboarding. Read freely from view bodies.
    var scanResults: [String: Int64] = [:]

    /// Cached lock states — `targetID → isLocked`. Refreshed alongside
    /// `scanResults` so view bodies don't have to hit the filesystem.
    var lockStates: [String: Bool] = [:]

    /// Cached presence — `targetID → path exists on this Mac`. Refreshed with
    /// `scanResults` so the Targets tab can say "not present" instead of
    /// showing an empty row.
    var targetPresence: [String: Bool] = [:]

    /// Result of the most recent "Blitz Now", shown inline in the popover.
    /// Lives here rather than in the popover's own state because the popover
    /// closes while the confirmation window is up.
    var lastManualCleanOutcome: ManualCleanOutcome?

    /// Cached Full Disk Access status. Refreshed via a `.task` poller in views
    /// that need it; never call `PermissionChecker.hasFullDiskAccess()` from
    /// inside a view body.
    var fullDiskAccessGranted: Bool = false

    // MARK: Computed Accessors

    var selectedLevel: CleaningLevel {
        get { CleaningLevel(rawValue: selectedLevelRaw) ?? .strong }
        set { selectedLevelRaw = newValue.rawValue }
    }

    var scheduleInterval: ScheduleInterval {
        get { ScheduleInterval(rawValue: scheduleIntervalRaw) ?? .fourHours }
        set { scheduleIntervalRaw = newValue.rawValue }
    }

    var notificationStyle: NotificationStyle {
        get { NotificationStyle(rawValue: notificationStyleRaw) ?? .summary }
        set { notificationStyleRaw = newValue.rawValue }
    }

    var globalStrategy: CleaningStrategy {
        get { CleaningStrategy(rawValue: globalStrategyRaw) ?? .wipeContents }
        set {
            globalStrategyRaw = newValue.rawValue
            var updated = targetStrategies
            for target in PrivacyTarget.allTargets where target.supportedStrategies.contains(newValue) {
                updated[target.id] = newValue
            }
            if updated != targetStrategies {
                targetStrategies = updated
            }
            savePersistedData()
        }
    }

    /// The currently enabled targets based on user selection.
    var enabledTargets: [PrivacyTarget] {
        PrivacyTarget.allTargets.filter { enabledTargetIDs.contains($0.id) }
    }

    /// Total size across all scanned targets (bytes).
    var totalScannedSize: Int64 {
        scanResults.values.reduce(0, +)
    }

    /// Shared abbreviated relative formatter so view bodies don't allocate a
    /// fresh ICU formatter on every render. Main-actor/main-thread use only.
    static let abbreviatedRelativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    /// Format a timestamp relative to `now` at minute granularity (no 1 Hz ticking).
    static func relativeTimeString(for date: Date, relativeTo now: Date = Date(), justNow: String = "Just now") -> String {
        if now.timeIntervalSince(date) < 60 { return justNow }
        return abbreviatedRelativeFormatter.localizedString(for: date, relativeTo: now)
    }

    /// Status label for the menu bar.
    var statusSummary: String {
        statusSummary(relativeTo: Date())
    }

    func statusSummary(relativeTo now: Date) -> String {
        guard let last = lastCleanDate else { return "Never cleaned" }
        // The relative formatter says "in 0 secs" for the first moments.
        if now.timeIntervalSince(last) < 60 { return "Cleaned just now" }
        return "Cleaned \(Self.abbreviatedRelativeFormatter.localizedString(for: last, relativeTo: now))"
    }

    // MARK: Init

    /// `persistenceURL` is overridable for tests so each test can use a
    /// unique temporary file and runs don't share state. Production callers
    /// pass nothing — `AppState.defaultPersistenceURL` resolves to
    /// `~/Library/Application Support/BananaBlitz/state.json`.
    ///
    /// `persistAsynchronously` defaults to `true` in production (moving JSON
    /// encoding and atomic disk writes off the main thread) and `false` under
    /// XCTest so synchronous round-trip assertions see writes immediately.
    init(
        persistenceURL: URL? = AppState.defaultPersistenceURL,
        defaults: UserDefaults = LaunchConfiguration.defaults,
        persistAsynchronously: Bool = (ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil)
    ) {
        self.defaults = defaults
        self.persistenceURL = persistenceURL
        self.persistAsynchronously = persistAsynchronously

        self.hasCompletedOnboarding = Self.readBool(forKey: StorageKey.hasCompletedOnboarding, default: false, from: defaults)
        self.selectedLevelRaw = defaults.string(forKey: StorageKey.selectedLevelRaw) ?? CleaningLevel.strong.rawValue
        self.scheduleIntervalRaw = Self.readDouble(
            forKey: StorageKey.scheduleIntervalRaw,
            default: ScheduleInterval.fourHours.rawValue,
            from: defaults
        )
        self.notificationStyleRaw = defaults.string(forKey: StorageKey.notificationStyleRaw) ?? NotificationStyle.summary.rawValue
        self.isPaused = Self.readBool(forKey: StorageKey.isPaused, default: false, from: defaults)
        self.showMenuBarStatus = Self.readBool(forKey: StorageKey.showMenuBarStatus, default: true, from: defaults)
        self.enableKeyboardShortcut = Self.readBool(forKey: StorageKey.enableKeyboardShortcut, default: false, from: defaults)
        self.globalStrategyRaw = defaults.string(forKey: StorageKey.globalStrategyRaw) ?? CleaningStrategy.wipeContents.rawValue
        self.allowAggressiveScheduledClean = Self.readBool(forKey: StorageKey.allowAggressiveScheduledClean, default: false, from: defaults)

        persistenceQueue.setSpecific(key: persistenceQueueKey, value: true)
        loadPersistedData()

        if persistAsynchronously {
            terminationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.flushPersistence()
            }
        }
    }

    deinit {
        if let observer = terminationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        flushPersistence()
    }

    // MARK: Actions

    /// Pre-select targets based on the chosen cleaning level.
    func setDefaultTargets(for level: CleaningLevel) {
        let targets = PrivacyTarget.targets(for: level)
        enabledTargetIDs = Set(targets.map(\.id))

        var updatedStrategies = targetStrategies
        for target in PrivacyTarget.allTargets where updatedStrategies[target.id] == nil {
            updatedStrategies[target.id] = target.defaultStrategy
        }
        if updatedStrategies != targetStrategies {
            targetStrategies = updatedStrategies
        }
        savePersistedData()
    }

    func isTargetEnabled(_ target: PrivacyTarget) -> Bool {
        enabledTargetIDs.contains(target.id)
    }

    func toggleTarget(_ target: PrivacyTarget) {
        if enabledTargetIDs.contains(target.id) {
            enabledTargetIDs.remove(target.id)
        } else {
            enabledTargetIDs.insert(target.id)
        }
        savePersistedData()
    }

    /// Enable or disable a batch of targets in one publish and one persisted write.
    func setTargets(_ targets: [PrivacyTarget], enabled: Bool) {
        var updated = enabledTargetIDs
        for target in targets {
            if enabled {
                updated.insert(target.id)
            } else {
                updated.remove(target.id)
            }
        }
        guard updated != enabledTargetIDs else { return }
        enabledTargetIDs = updated
        savePersistedData()
    }

    func strategyFor(_ target: PrivacyTarget) -> CleaningStrategy {
        if let saved = targetStrategies[target.id], target.supportedStrategies.contains(saved) {
            return saved
        }
        return target.defaultStrategy
    }

    func setStrategy(_ strategy: CleaningStrategy, for target: PrivacyTarget) {
        targetStrategies[target.id] = strategy
        savePersistedData()
    }

    func addResult(_ result: CleaningResult) {
        addResults([result])
    }

    /// Record a batch of cleaning results with a single history update and a
    /// single persistence write, preserving newest-first order (matching
    /// calling `addResult` in sequence).
    func addResults(_ results: [CleaningResult]) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !results.isEmpty else { return }

        let historyLimit = 200
        var updatedHistory: [CleaningResult] = []
        updatedHistory.reserveCapacity(min(historyLimit, results.count + cleaningHistory.count))
        updatedHistory.append(contentsOf: results.reversed().prefix(historyLimit))
        let remaining = historyLimit - updatedHistory.count
        if remaining > 0 {
            updatedHistory.append(contentsOf: cleaningHistory.prefix(remaining))
        }
        cleaningHistory = updatedHistory

        var reclaimedDelta: Int64 = 0
        var latestSuccessTimestamp: Date?
        for result in results where result.success {
            reclaimedDelta += result.bytesReclaimed
            latestSuccessTimestamp = result.timestamp
        }
        if reclaimedDelta > 0 {
            totalBytesReclaimed += reclaimedDelta
        }
        if let latestSuccessTimestamp {
            lastCleanDate = latestSuccessTimestamp
        }

        savePersistedData()
    }

    /// Acquire the single "a clean is running" mutex. Both the scheduler and
    /// the onboarding first-run clean must call this before starting work so
    /// two cleans can never operate on the same `~/Library` paths
    /// concurrently. Returns `false` if a clean is already in flight.
    /// **Main-thread only** (mutates observable UI state).
    func beginCleaningIfIdle() -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !isCurrentlyCleaning else { return false }
        isCurrentlyCleaning = true
        return true
    }

    /// Release the clean mutex acquired by `beginCleaningIfIdle()`.
    /// **Main-thread only.**
    func endCleaning() {
        dispatchPrecondition(condition: .onQueue(.main))
        isCurrentlyCleaning = false
    }

    /// Build a snapshot of the current cleaning workload. **Must be called on
    /// the main thread** before dispatching to a background queue, so the
    /// background work never reads mutable observable state off-main.
    func snapshotCleaningJobs() -> [CleaningJob] {
        dispatchPrecondition(condition: .onQueue(.main))
        return enabledTargets.map { target in
            CleaningJob(target: target, strategy: strategyFor(target))
        }
    }

    /// Persist a fresh scan summary.
    func applyScanSummary(_ summary: ScanSummary) {
        dispatchPrecondition(condition: .onQueue(.main))
        scanResults = summary.sizes
        lockStates = summary.lockStates
        targetPresence = summary.presence
    }

    /// Incrementally patch cached sizes, lock states, and presence for targets
    /// that were just cleaned, avoiding a full 26-target disk re-scan.
    func applyTargetStates(_ updates: [String: TargetPostCleanState]) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !updates.isEmpty else { return }
        var updatedSizes = scanResults
        var updatedLocks = lockStates
        var updatedPresence = targetPresence
        for (targetID, state) in updates {
            updatedSizes[targetID] = state.size
            updatedLocks[targetID] = state.isLocked
            updatedPresence[targetID] = state.exists
        }
        scanResults = updatedSizes
        lockStates = updatedLocks
        targetPresence = updatedPresence
    }

    /// Refresh the cached size + lock state for one target (invoked by the
    /// per-row "verify" button without re-scanning everything).
    func refreshTarget(_ target: PrivacyTarget) {
        let stats = TargetScanner.shared.stats(for: target)
        scanResults[target.id] = stats.size
        lockStates[target.id] = stats.isLocked
        targetPresence[target.id] = stats.exists
    }

    // MARK: - Persistence (JSON file for complex data)

    private let defaults: UserDefaults
    private let persistenceURL: URL?
    private let persistAsynchronously: Bool
    private let persistenceQueue = DispatchQueue(label: "com.bananablitz.state-persistence", qos: .utility)
    private let persistenceQueueKey = DispatchSpecificKey<Bool>()
    private let persistenceLock = NSLock()
    @ObservationIgnored private var pendingPersistedData: PersistedData?
    @ObservationIgnored private var isPersistenceScheduled = false
    @ObservationIgnored private var terminationObserver: NSObjectProtocol?

    /// Set when a prior state file existed but could not be read *or* preserved
    /// (moved/copied aside). While set, `savePersistedData` refuses to write —
    /// overwriting an un-preserved file would silently destroy the user's only
    /// copy, which is exactly the data-loss the corrupt-state handling guards
    /// against. Stays set for the lifetime of this instance; a relaunch
    /// re-attempts the load.
    @ObservationIgnored private var persistenceDisabled = false

    /// True when `state.json` existed on disk and decoded cleanly. Lets launch
    /// bootstrap distinguish an intentional empty target selection (saved in
    /// `state.json`) from a fresh/migrated install with no `state.json` yet.
    @ObservationIgnored private(set) var didLoadPersistedState = false

    /// True when `state.json` existed on disk but could not be read or decoded.
    /// Launch bootstrap pauses the schedule in this case so corrupted state
    /// never triggers unattended cleans on fallback defaults.
    @ObservationIgnored private(set) var didFailToLoadPersistedState = false

    /// Coerce `UserDefaults` values (including string-typed launch args and
    /// `defaults write` values) while returning `fallback` for missing or
    /// malformed entries — preventing junk strings from silently becoming `0`
    /// (`ScheduleInterval.manual`) or `false`.
    private static func readBool(forKey key: String, default fallback: Bool, from defaults: UserDefaults) -> Bool {
        guard let raw = defaults.object(forKey: key) else { return fallback }
        if let boolValue = raw as? Bool { return boolValue }
        if let number = raw as? NSNumber { return number.boolValue }
        if let text = raw as? String {
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true", "yes", "y", "on":   return true
            case "0", "false", "no", "n", "off":  return false
            default:                               return fallback
            }
        }
        return fallback
    }

    private static func readDouble(forKey key: String, default fallback: Double, from defaults: UserDefaults) -> Double {
        guard let raw = defaults.object(forKey: key) else { return fallback }
        if let number = raw as? NSNumber { return number.doubleValue }
        if let text = raw as? String,
           let parsed = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return parsed
        }
        return fallback
    }

    /// Default production location: `~/Library/Application Support/BananaBlitz/state.json`.
    /// Returns `nil` if Application Support can't be resolved or the directory
    /// can't be created.
    static var defaultPersistenceURL: URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            AppLog.state.error("Could not resolve Application Support directory")
            return nil
        }
        let dir = appSupport.appendingPathComponent("BananaBlitz", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            AppLog.state.error("Failed to create persistence directory: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        return dir.appendingPathComponent("state.json")
    }

    private struct PersistedData: Codable {
        var enabledTargetIDs: Set<String>
        var targetStrategies: [String: CleaningStrategy]
        var cleaningHistory: [CleaningResult]
        var lastCleanDate: Date?
        var totalBytesReclaimed: Int64
    }

    func savePersistedData() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let url = persistenceURL else { return }
        guard !persistenceDisabled else {
            AppLog.state.error("Refusing to save: a prior unreadable state file could not be preserved, so \(url.lastPathComponent, privacy: .public) is left untouched.")
            return
        }

        let snapshot = PersistedData(
            enabledTargetIDs: enabledTargetIDs,
            targetStrategies: targetStrategies,
            cleaningHistory: cleaningHistory,
            lastCleanDate: lastCleanDate,
            totalBytesReclaimed: totalBytesReclaimed
        )

        if !persistAsynchronously {
            Self.writePersistedData(snapshot, to: url)
            return
        }

        let shouldSchedule: Bool
        persistenceLock.lock()
        pendingPersistedData = snapshot
        if !isPersistenceScheduled {
            isPersistenceScheduled = true
            shouldSchedule = true
        } else {
            shouldSchedule = false
        }
        persistenceLock.unlock()

        if shouldSchedule {
            persistenceQueue.async { [weak self] in
                self?.drainPendingPersistence(to: url)
            }
        }
    }

    /// Wait for any queued background persistence writes to complete.
    /// Invoked on app termination, `deinit`, and async persistence tests.
    /// Safe to call even if `deinit` fires on `persistenceQueue` itself.
    func flushPersistence() {
        guard persistAsynchronously, let url = persistenceURL else { return }
        if DispatchQueue.getSpecific(key: persistenceQueueKey) == true {
            drainPendingPersistence(to: url)
        } else {
            persistenceQueue.sync {
                drainPendingPersistence(to: url)
            }
        }
    }

    private func drainPendingPersistence(to url: URL) {
        while true {
            persistenceLock.lock()
            let next = pendingPersistedData
            pendingPersistedData = nil
            if next == nil {
                isPersistenceScheduled = false
                persistenceLock.unlock()
                return
            }
            persistenceLock.unlock()

            if let snapshot = next {
                Self.writePersistedData(snapshot, to: url)
            }
        }
    }

    private static func writePersistedData(_ data: PersistedData, to url: URL) {
        do {
            let encoded = try JSONEncoder().encode(data)
            try encoded.write(to: url, options: .atomic)
        } catch {
            AppLog.state.error("Failed to persist state: \(error.localizedDescription, privacy: .public)")
        }
    }

    func loadPersistedData() {
        guard let url = persistenceURL else { return }
        // Genuinely-absent file → clean first run. Nothing to protect.
        guard FileManager.default.fileExists(atPath: url.path) else { return }

        let raw: Data
        do {
            raw = try Data(contentsOf: url)
        } catch {
            // The file exists but can't even be read (a directory, an ACL
            // hiccup, a transient I/O error). We can't preserve bytes we can't
            // read, so block saving rather than let the next write clobber it.
            AppLog.state.error("Could not read state file: \(error.localizedDescription, privacy: .public)")
            persistenceDisabled = true
            didFailToLoadPersistedState = true
            return
        }

        do {
            let persisted = try JSONDecoder().decode(PersistedData.self, from: raw)
            enabledTargetIDs    = persisted.enabledTargetIDs
            targetStrategies    = persisted.targetStrategies
            cleaningHistory     = persisted.cleaningHistory
            lastCleanDate       = persisted.lastCleanDate
            totalBytesReclaimed = persisted.totalBytesReclaimed
            didLoadPersistedState = true
        } catch {
            AppLog.state.error("Failed to decode persisted state: \(error.localizedDescription, privacy: .public)")
            didFailToLoadPersistedState = true
            // The file exists but won't decode (corruption, or a schema we no
            // longer understand). Preserve it before the next save can
            // overwrite `url` with empty defaults — otherwise one bad byte
            // silently destroys the user's history and reclaimed-bytes total.
            if !backUpUnreadableState(raw, at: url) {
                // Couldn't preserve it at all — refuse to overwrite so a save
                // can't destroy the user's only copy.
                persistenceDisabled = true
            }
        }
    }

    /// Preserve an undecodable state file by moving it to a unique sibling
    /// (which also frees `url` for a clean save). If the move fails, fall back
    /// to writing the in-memory bytes we already read — either route preserves
    /// the data. Returns `false` only if neither succeeds.
    private func backUpUnreadableState(_ raw: Data, at url: URL) -> Bool {
        let stamp = Int(Date().timeIntervalSince1970)
        let backup = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).corrupt-\(stamp)-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: url, to: backup)
            AppLog.state.error("Preserved unreadable state at \(backup.lastPathComponent, privacy: .public)")
            return true
        } catch {
            AppLog.state.error("Could not move unreadable state aside (\(error.localizedDescription, privacy: .public)); trying a copy")
        }
        do {
            try raw.write(to: backup, options: .atomic)
            AppLog.state.error("Preserved a copy of unreadable state at \(backup.lastPathComponent, privacy: .public)")
            return true
        } catch {
            AppLog.state.error("Failed to preserve unreadable state: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Clear all user-visible state, schedule/safety preferences, and persisted
    /// data. Caller is responsible for stopping the scheduler.
    func resetAll() {
        hasCompletedOnboarding = false
        selectedLevelRaw = CleaningLevel.strong.rawValue
        scheduleIntervalRaw = ScheduleInterval.fourHours.rawValue
        notificationStyleRaw = NotificationStyle.summary.rawValue
        isPaused = false
        globalStrategyRaw = CleaningStrategy.wipeContents.rawValue
        allowAggressiveScheduledClean = false
        enabledTargetIDs.removeAll()
        targetStrategies.removeAll()
        cleaningHistory.removeAll()
        totalBytesReclaimed = 0
        lastCleanDate = nil
        scanResults.removeAll()
        lockStates.removeAll()
        targetPresence.removeAll()
        lastManualCleanOutcome = nil
        // Restart the onboarding wizard from step 0.
        defaults.removeObject(forKey: StorageKey.onboardingStep)
        savePersistedData()
    }
}
