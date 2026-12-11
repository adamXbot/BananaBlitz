import Foundation

/// "What would happen if I clicked Blitz Now?" — non-destructive preview.
/// Walks every job, asks the filesystem what it would touch, and reports.
struct DryRunReport: Identifiable, Codable, Hashable {
    var id = UUID()
    let target: PrivacyTarget
    let strategy: CleaningStrategy
    let bytesAtRisk: Int64
    let itemsAtRisk: Int
    let action: String

    var summary: String {
        "\(target.name) — \(action) (\(itemsAtRisk) item\(itemsAtRisk == 1 ? "" : "s"), \(bytesAtRisk.formattedBytes))"
    }
}

/// Payload for `.sheet(item:)` and for the Confirm Blitz window. Presenting
/// the data and the surface as one value sidesteps a macOS SwiftUI race in
/// which `.sheet(isPresented:)` builds its content before a separately-stored
/// `@State` array has propagated, so the sheet opened with an empty list.
///
/// Carries `launchToken` so macOS window restoration after a crash or relaunch
/// can never re-present a stale confirmation from a previous process, and
/// `jobs` so confirming executes the exact plan the user reviewed.
struct DryRunPresentation: Identifiable, Codable, Hashable {
    static let currentLaunchToken = UUID()

    var id = UUID()
    let reports: [DryRunReport]
    var launchToken: UUID = DryRunPresentation.currentLaunchToken

    var isFromCurrentLaunch: Bool {
        launchToken == Self.currentLaunchToken
    }

    /// The exact `(target, strategy)` jobs shown in the confirmation sheet.
    var jobs: [CleaningJob] {
        reports.map { CleaningJob(target: $0.target, strategy: $0.strategy) }
    }

    /// The subset of reviewed jobs whose targets are still enabled, keeping
    /// each target's reviewed strategy (so a target unchecked while the window
    /// was open is dropped, and a concurrent strategy change cannot escalate).
    func jobs(enabledTargetIDs: Set<String>) -> [CleaningJob] {
        jobs.filter { enabledTargetIDs.contains($0.target.id) }
    }
}

enum DryRun {

    /// Action text for a locked target under a non-locking strategy.
    static let lockedSkipAction = "Locked by BananaBlitz — skipped. Use Unlock in Settings → Targets to remove the lock."
    /// Action text for re-applying a lock that is already in place.
    static let alreadyLockedAction = "Already locked — the lock is re-applied, nothing is deleted"

    private static let databaseKeys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
    private static let databaseKeySet: Set<URLResourceKey> = Set(databaseKeys)

    /// `libraryRoot`, `guardService` and `scanner` are injectable so the plan
    /// can be exercised against a temporary directory in tests.
    static func plan(
        jobs: [CleaningJob],
        libraryRoot: String = PathSafety.defaultLibraryRoot,
        guardService: FileSystemGuard = .shared,
        scanner: TargetScanner = .shared
    ) -> [DryRunReport] {
        guard !jobs.isEmpty else { return [] }

        if jobs.count == 1 {
            return [planSingle(jobs[0], libraryRoot: libraryRoot, guardService: guardService, scanner: scanner, fm: FileManager())]
        }

        var reports = Array<DryRunReport?>(repeating: nil, count: jobs.count)
        reports.withUnsafeMutableBufferPointer { buffer in
            DispatchQueue.concurrentPerform(iterations: jobs.count) { index in
                autoreleasepool {
                    let fm = FileManager()
                    buffer[index] = planSingle(
                        jobs[index],
                        libraryRoot: libraryRoot,
                        guardService: guardService,
                        scanner: scanner,
                        fm: fm
                    )
                }
            }
        }
        return reports.compactMap { $0 }
    }

    private static func planSingle(
        _ job: CleaningJob,
        libraryRoot: String,
        guardService: FileSystemGuard,
        scanner: TargetScanner,
        fm: FileManager
    ) -> DryRunReport {
        let target = job.target
        let path = target.resolvedPath

        do {
            try PathSafety.validateTargetPath(path, libraryRoot: libraryRoot)
        } catch {
            return DryRunReport(
                target: target,
                strategy: job.strategy,
                bytesAtRisk: 0,
                itemsAtRisk: 0,
                action: "Blocked: \(error.localizedDescription)"
            )
        }

        // Mirror the cleaner: a locked target is left alone by every
        // non-locking strategy, and re-locking deletes nothing. Say so,
        // instead of describing a directory that no longer exists.
        if guardService.isLocked(target) {
            return DryRunReport(
                target: target,
                strategy: job.strategy,
                bytesAtRisk: 0,
                itemsAtRisk: 0,
                action: job.strategy == .replaceWithFile ? alreadyLockedAction : lockedSkipAction
            )
        }

        switch job.strategy {
        case .replaceWithFile:
            let stats = scanner.stats(for: target, fileManager: fm)
            return DryRunReport(
                target: target,
                strategy: job.strategy,
                bytesAtRisk: stats.size,
                itemsAtRisk: stats.itemCount,
                action: "Replace with locked empty file"
            )

        case .wipeContents:
            let stats = scanner.stats(for: target, fileManager: fm)
            return DryRunReport(
                target: target,
                strategy: job.strategy,
                bytesAtRisk: stats.size,
                itemsAtRisk: stats.itemCount,
                action: target.isSpecificFile ? "Delete file" : "Empty directory contents"
            )

        case .deleteDatabases:
            var bytes: Int64 = 0
            var count = 0
            if target.isSpecificFile {
                let fileName = (path as NSString).lastPathComponent
                if CleaningStrategy.isDatabaseFileName(fileName) {
                    let candidates = [path] + CleaningStrategy.databaseSidecarPaths(for: path)
                    for candidate in candidates {
                        guard !PathSafety.isSymbolicLink(at: candidate),
                              fm.fileExists(atPath: candidate) else { continue }
                        if let attrs = try? fm.attributesOfItem(atPath: candidate),
                           let size = attrs[.size] as? Int64 {
                            bytes += size
                        }
                        count += 1
                    }
                }
            } else if let enumerator = fm.enumerator(
                at: URL(fileURLWithPath: path, isDirectory: true),
                includingPropertiesForKeys: databaseKeys,
                options: [.skipsPackageDescendants]
            ) {
                let keySet = databaseKeySet
                while true {
                    let hasMore = autoreleasepool { () -> Bool in
                        guard let fileURL = enumerator.nextObject() as? URL else {
                            return false
                        }
                        let values = try? fileURL.resourceValues(forKeys: keySet)
                        guard values?.isSymbolicLink != true, values?.isRegularFile == true else {
                            return true
                        }
                        guard CleaningStrategy.isDatabaseFileName(fileURL.lastPathComponent) else { return true }
                        if let size = values?.fileSize {
                            bytes += Int64(size)
                        }
                        count += 1
                        return true
                    }
                    if !hasMore { break }
                }
            }
            return DryRunReport(
                target: target,
                strategy: job.strategy,
                bytesAtRisk: bytes,
                itemsAtRisk: count,
                action: "Delete database files only"
            )
        }
    }
}
