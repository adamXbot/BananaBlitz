import Foundation

/// A pre-resolved unit of work passed to `PrivacyCleaner.cleanAll(jobs:)`.
///
/// Constructing jobs on the main thread before dispatching to a background
/// queue avoids reading observable UI state on the wrong thread — which
/// the previous `cleanAll(state:)` signature did.
struct CleaningJob {
    let target: PrivacyTarget
    let strategy: CleaningStrategy
}

/// Post-clean filesystem state measured for a target so `AppState` can update
/// its cached size, lock flag, and presence without triggering a full 26-target
/// disk re-scan after every clean.
struct TargetPostCleanState {
    let size: Int64
    let isLocked: Bool
    let exists: Bool
}

/// A cleaning result paired with the target's freshly measured post-clean state.
struct DetailedCleaningResult {
    let result: CleaningResult
    let postCleanState: TargetPostCleanState?
}

/// The cleaning back-end the scheduler drives. Abstracted so a spy can be
/// injected in tests, letting the real async clean/complete/release path run
/// without touching `~/Library`.
protocol CleaningEngine {
    func cleanAll(jobs: [CleaningJob]) -> [CleaningResult]
    func cleanAllDetailed(jobs: [CleaningJob]) -> [DetailedCleaningResult]
}

extension CleaningEngine {
    func cleanAllDetailed(jobs: [CleaningJob]) -> [DetailedCleaningResult] {
        cleanAll(jobs: jobs).map { DetailedCleaningResult(result: $0, postCleanState: nil) }
    }
}

/// Core cleaning engine that executes cleaning operations on privacy targets.
///
/// All public functions are pure with respect to global mutable state — the
/// caller is responsible for snapshotting the current set of enabled targets
/// and their strategies on the main thread before dispatching here.
///
/// Two invariants every strategy honours:
///   * A target that is currently locked by BananaBlitz is left untouched by
///     the non-locking strategies. Cleaning never removes a lock as a side
///     effect; `unlock(target:)` is the only code path that does.
///   * `bytesReclaimed` is measured (size before minus size after), never
///     assumed from the pre-clean size.
final class PrivacyCleaner: CleaningEngine {
    static let shared = PrivacyCleaner()

    /// `CleaningResult.note` attached to a successful no-op on a locked target.
    static let lockedSkipNote = "Locked by BananaBlitz — skipped"

    private static let databaseKeys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey]
    private static let databaseKeySet: Set<URLResourceKey> = Set(databaseKeys)

    private let fileManager: FileManager
    private let usesCustomFileManager: Bool
    private let guardService: FileSystemGuard
    private let libraryRoot: String
    private let standardisedLibraryRoot: String
    private let log = AppLog.cleaner

    init(
        libraryRoot: String = PathSafety.defaultLibraryRoot,
        fileManager: FileManager = .default,
        guardService: FileSystemGuard? = nil
    ) {
        self.libraryRoot = libraryRoot
        self.standardisedLibraryRoot = (libraryRoot as NSString).standardizingPath
        self.fileManager = fileManager
        self.usesCustomFileManager = (fileManager !== FileManager.default)
        self.guardService = guardService ?? FileSystemGuard(libraryRoot: libraryRoot)
    }

    /// Execute a cleaning operation on a single target with the given strategy.
    func clean(target: PrivacyTarget, strategy: CleaningStrategy) -> CleaningResult {
        cleanDetailed(target: target, strategy: strategy).result
    }

    /// Execute a cleaning operation on a single target and also return its
    /// post-clean size/lock/presence state so callers don't need to re-scan.
    func cleanDetailed(
        target: PrivacyTarget,
        strategy: CleaningStrategy,
        fileManager fm: FileManager? = nil
    ) -> DetailedCleaningResult {
        let activeFM = fm ?? fileManager
        let path = target.resolvedPath
        var startSize: Int64 = 0

        do {
            try PathSafety.validateTargetPath(path, libraryRoot: libraryRoot)

            // Fast-path no-ops before measuring `startSize`: locked or absent
            // targets under non-locking strategies need zero directory walks.
            // For specific-file `.deleteDatabases`, still proceed if WAL/SHM
            // sidecars exist even when the main `.db` file is gone.
            if strategy != .replaceWithFile {
                let hasMainPath = activeFM.fileExists(atPath: path)
                let hasSidecars = strategy == .deleteDatabases
                    && target.isSpecificFile
                    && CleaningStrategy.databaseSidecarPaths(for: path).contains { activeFM.fileExists(atPath: $0) }

                if !hasMainPath && !hasSidecars {
                    return DetailedCleaningResult(
                        result: CleaningResult(
                            targetID: target.id,
                            strategy: strategy,
                            bytesReclaimed: 0,
                            success: true
                        ),
                        postCleanState: TargetPostCleanState(size: 0, isLocked: false, exists: false)
                    )
                }
                if hasMainPath && guardService.isLocked(target) {
                    log.info("Skipped \(target.id, privacy: .public): \(Self.lockedSkipNote, privacy: .public)")
                    return DetailedCleaningResult(
                        result: CleaningResult(
                            targetID: target.id,
                            strategy: strategy,
                            bytesReclaimed: 0,
                            success: true,
                            note: Self.lockedSkipNote
                        ),
                        postCleanState: TargetPostCleanState(size: 0, isLocked: true, exists: true)
                    )
                }
            }

            startSize = measuredSize(for: target, strategy: strategy, fileManager: activeFM)

            var note: String?
            switch strategy {
            case .wipeContents:
                note = try wipeContents(of: target, validatedPath: path, fileManager: activeFM)
            case .replaceWithFile:
                try guardService.lockValidatedTarget(target, path: path)
            case .deleteDatabases:
                note = try deleteDatabases(in: target, validatedPath: path, fileManager: activeFM)
            }

            let afterStats = TargetScanner.shared.stats(for: target, fileManager: activeFM)
            let afterMeasured = afterStats.size + sidecarSize(for: target, strategy: strategy, fileManager: activeFM)
            let reclaimed = max(0, startSize - afterMeasured)
            if let note {
                log.info("Skipped \(target.id, privacy: .public): \(note, privacy: .public)")
            } else {
                log.debug("Cleaned \(target.id, privacy: .public) via \(strategy.rawValue, privacy: .public): \(reclaimed) bytes")
            }
            let result = CleaningResult(
                targetID: target.id,
                strategy: strategy,
                bytesReclaimed: reclaimed,
                success: true,
                note: note
            )
            let postState = TargetPostCleanState(
                size: afterStats.size,
                isLocked: afterStats.isLocked,
                exists: afterStats.exists
            )
            return DetailedCleaningResult(result: result, postCleanState: postState)
        } catch {
            // Report whatever was actually removed before the failure, so a
            // wipe that got halfway is not recorded as "nothing happened".
            let afterStats = TargetScanner.shared.stats(for: target, fileManager: activeFM)
            let afterMeasured = afterStats.size + sidecarSize(for: target, strategy: strategy, fileManager: activeFM)
            let reclaimed = startSize > 0 ? max(0, startSize - afterMeasured) : 0
            log.error("Cleaning \(target.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            let result = CleaningResult(
                targetID: target.id,
                strategy: strategy,
                bytesReclaimed: reclaimed,
                success: false,
                error: error.localizedDescription
            )
            let postState = TargetPostCleanState(
                size: afterStats.size,
                isLocked: afterStats.isLocked,
                exists: afterStats.exists
            )
            return DetailedCleaningResult(result: result, postCleanState: postState)
        }
    }

    /// Clean every job, preserving input order. Designed to run on a background queue.
    func cleanAll(jobs: [CleaningJob]) -> [CleaningResult] {
        cleanAllDetailed(jobs: jobs).map(\.result)
    }

    /// Clean every job, running disjoint target paths concurrently on background
    /// threads while preserving exact result ordering and returning post-clean states.
    func cleanAllDetailed(jobs: [CleaningJob]) -> [DetailedCleaningResult] {
        guard !jobs.isEmpty else { return [] }

        let canParallelise = jobs.count > 1
            && !usesCustomFileManager
            && Set(jobs.map(\.target.resolvedPath)).count == jobs.count

        guard canParallelise else {
            return jobs.map { cleanDetailed(target: $0.target, strategy: $0.strategy) }
        }

        var detailed = Array<DetailedCleaningResult?>(repeating: nil, count: jobs.count)
        detailed.withUnsafeMutableBufferPointer { buffer in
            DispatchQueue.concurrentPerform(iterations: jobs.count) { index in
                autoreleasepool {
                    let fm = FileManager()
                    let job = jobs[index]
                    buffer[index] = self.cleanDetailed(
                        target: job.target,
                        strategy: job.strategy,
                        fileManager: fm
                    )
                }
            }
        }
        return detailed.compactMap { $0 }
    }

    /// Explicitly remove a BananaBlitz lock: clears the immutable flag,
    /// deletes the lock file and recreates the (empty) directory so the
    /// system daemon can use the path again. This is the only way a lock is
    /// removed from inside the app.
    func unlock(target: PrivacyTarget) throws {
        try guardService.unlockTarget(target)
        log.info("Unlocked \(target.id, privacy: .public)")
    }

    // MARK: - Strategy Implementations

    /// Delete all contents of a directory (or a specific file).
    /// Symlinks at the top level of the directory are removed (the link
    /// itself, not the target), but never followed.
    ///
    /// Returns a note when the target was deliberately left alone.
    private func wipeContents(
        of target: PrivacyTarget,
        validatedPath path: String,
        fileManager fm: FileManager
    ) throws -> String? {
        guard fm.fileExists(atPath: path) else { return nil }

        // A lock is an explicit user decision. A wipe — including the wipe a
        // scheduled run downgrades a lock to — must never undo it.
        if guardService.isLocked(target) { return Self.lockedSkipNote }

        if target.isSpecificFile {
            try fm.removeItem(atPath: path)
            return nil
        }

        let contents = try fm.contentsOfDirectory(atPath: path)
        let prefix = path.hasSuffix("/") ? path : path + "/"
        var failures: [(item: String, error: Error)] = []

        for item in contents {
            autoreleasepool {
                let itemPath = prefix + item
                // `removeItem` only removes the link itself for symlinks, but
                // log the case so suspicious filesystem layouts are visible.
                if PathSafety.isSymbolicLink(at: itemPath) {
                    log.debug("Removing symlink (not following): \(itemPath, privacy: .public)")
                }
                do {
                    try fm.removeItem(atPath: itemPath)
                } catch {
                    failures.append((item: item, error: error))
                }
            }
        }
        if let first = failures.first {
            throw BananaBlitzError.partialCleanFailed(
                failedCount: failures.count,
                firstItem: first.item,
                underlying: first.error.localizedDescription
            )
        }
        return nil
    }

    /// Delete only database files and their SQLite WAL/SHM/journal sidecars
    /// (see `CleaningStrategy.isDatabaseFileName`).
    ///
    /// Returns a note when the target was deliberately left alone.
    private func deleteDatabases(
        in target: PrivacyTarget,
        validatedPath path: String,
        fileManager fm: FileManager
    ) throws -> String? {
        if fm.fileExists(atPath: path), guardService.isLocked(target) {
            return Self.lockedSkipNote
        }

        if target.isSpecificFile {
            let fileName = (path as NSString).lastPathComponent
            guard CleaningStrategy.isDatabaseFileName(fileName) else { return nil }

            let candidates = [path] + CleaningStrategy.databaseSidecarPaths(for: path)
            var failures: [(item: String, error: Error)] = []
            for candidate in candidates {
                guard fm.fileExists(atPath: candidate) else { continue }
                if PathSafety.isSymbolicLink(at: candidate) {
                    log.debug("Skipping database-looking symlink: \(candidate, privacy: .public)")
                    continue
                }
                do {
                    try PathSafety.assertInsideStandardisedLibrary(candidate, standardisedLibrary: standardisedLibraryRoot)
                    try fm.removeItem(atPath: candidate)
                } catch {
                    failures.append((item: (candidate as NSString).lastPathComponent, error: error))
                }
            }
            if let first = failures.first {
                throw BananaBlitzError.partialCleanFailed(
                    failedCount: failures.count,
                    firstItem: first.item,
                    underlying: first.error.localizedDescription
                )
            }
            return nil
        }

        guard fm.fileExists(atPath: path) else { return nil }

        let root = URL(fileURLWithPath: path, isDirectory: true)
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: Self.databaseKeys,
            options: [.skipsPackageDescendants]
        ) else { return nil }

        let keySet = Self.databaseKeySet
        let stdLib = standardisedLibraryRoot
        var failures: [(item: String, error: Error)] = []

        while true {
            let hasMore = autoreleasepool { () -> Bool in
                guard let fileURL = enumerator.nextObject() as? URL else {
                    return false
                }
                let values = try? fileURL.resourceValues(forKeys: keySet)
                if values?.isSymbolicLink == true {
                    log.debug("Skipping database-looking symlink: \(fileURL.path, privacy: .public)")
                    return true
                }
                guard values?.isRegularFile == true else { return true }

                if CleaningStrategy.isDatabaseFileName(fileURL.lastPathComponent) {
                    do {
                        try PathSafety.assertInsideStandardisedLibrary(fileURL.path, standardisedLibrary: stdLib)
                        try fm.removeItem(at: fileURL)
                    } catch {
                        failures.append((item: fileURL.lastPathComponent, error: error))
                    }
                }
                return true
            }
            if !hasMore { break }
        }
        if let first = failures.first {
            throw BananaBlitzError.partialCleanFailed(
                failedCount: failures.count,
                firstItem: first.item,
                underlying: first.error.localizedDescription
            )
        }
        return nil
    }

    /// Measure bytes for a target, including SQLite WAL/SHM/journal sidecars
    /// when cleaning a specific-file database target.
    private func measuredSize(
        for target: PrivacyTarget,
        strategy: CleaningStrategy,
        fileManager fm: FileManager
    ) -> Int64 {
        TargetScanner.shared.stats(for: target, fileManager: fm).size
            + sidecarSize(for: target, strategy: strategy, fileManager: fm)
    }

    private func sidecarSize(
        for target: PrivacyTarget,
        strategy: CleaningStrategy,
        fileManager fm: FileManager
    ) -> Int64 {
        guard strategy == .deleteDatabases && target.isSpecificFile else { return 0 }
        var total: Int64 = 0
        let path = target.resolvedPath
        for sidecar in CleaningStrategy.databaseSidecarPaths(for: path) {
            guard !PathSafety.isSymbolicLink(at: sidecar),
                  let attrs = try? fm.attributesOfItem(atPath: sidecar),
                  let size = attrs[.size] as? Int64 else { continue }
            total += size
        }
        return total
    }
}
