import XCTest
@testable import BananaBlitz

/// Tests cover the three cleaning strategies against a sandboxed temp directory.
/// We never touch real `~/Library` paths in tests.
final class PrivacyCleanerTests: XCTestCase {

    private var sandbox: URL!
    private var cleaner: PrivacyCleaner!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        try super.setUpWithError()
        sandbox = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("bananablitz-tests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
        cleaner = PrivacyCleaner(libraryRoot: sandbox.path)
    }

    override func tearDownWithError() throws {
        if let sandbox = sandbox, fm.fileExists(atPath: sandbox.path) {
            try fm.removeItem(at: sandbox)
        }
        sandbox = nil
        cleaner = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func makeTarget(
        path: String,
        strategies: [CleaningStrategy] = [.wipeContents, .replaceWithFile, .deleteDatabases],
        defaultStrategy: CleaningStrategy = .wipeContents,
        isFile: Bool = false
    ) -> PrivacyTarget {
        PrivacyTarget(
            id: "test-\(UUID().uuidString.prefix(8))",
            name: "Test Target",
            description: "Test",
            path: path,
            level: .basic,
            sideEffect: "",
            supportedStrategies: strategies,
            defaultStrategy: defaultStrategy,
            isSpecificFile: isFile
        )
    }

    private func writeFile(_ name: String, in dir: URL, contents: String = "x") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try contents.data(using: .utf8)!.write(to: url)
        return url
    }

    // MARK: - wipeContents

    func test_wipeContents_emptiesDirectoryButKeepsItPresent() throws {
        let dir = sandbox.appendingPathComponent("cache")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try writeFile("a.bin", in: dir)
        _ = try writeFile("b.bin", in: dir)

        let target = makeTarget(path: dir.path)
        let result = cleaner.clean(target: target, strategy: .wipeContents)

        XCTAssertTrue(result.success, "expected success, got \(String(describing: result.error))")
        XCTAssertTrue(fm.fileExists(atPath: dir.path), "directory itself should be retained")
        let contents = try fm.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(contents, [], "directory should be empty")
    }

    func test_wipeContents_isNoOpForMissingPath() {
        let missing = sandbox.appendingPathComponent("does-not-exist")
        let target = makeTarget(path: missing.path)
        let result = cleaner.clean(target: target, strategy: .wipeContents)
        XCTAssertTrue(result.success)
        XCTAssertEqual(result.bytesReclaimed, 0)
    }

    // MARK: - deleteDatabases

    func test_deleteDatabases_removesOnlyDatabaseExtensions() throws {
        let dir = sandbox.appendingPathComponent("dbs")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try writeFile("keep.txt", in: dir)
        _ = try writeFile("foo.db", in: dir)
        _ = try writeFile("bar.sqlite", in: dir)
        _ = try writeFile("baz.segb", in: dir)
        _ = try writeFile("qux.sqlite-wal", in: dir)

        let target = makeTarget(path: dir.path)
        let result = cleaner.clean(target: target, strategy: .deleteDatabases)
        XCTAssertTrue(result.success)

        let remaining = Set(try fm.contentsOfDirectory(atPath: dir.path))
        XCTAssertEqual(remaining, ["keep.txt"])
    }

    func test_deleteDatabases_recursesIntoSubdirectories() throws {
        let dir = sandbox.appendingPathComponent("nested")
        let sub = dir.appendingPathComponent("sub")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        _ = try writeFile("a.db", in: sub)
        _ = try writeFile("b.txt", in: sub)

        let target = makeTarget(path: dir.path)
        let result = cleaner.clean(target: target, strategy: .deleteDatabases)
        XCTAssertTrue(result.success)

        XCTAssertFalse(fm.fileExists(atPath: sub.appendingPathComponent("a.db").path))
        XCTAssertTrue(fm.fileExists(atPath: sub.appendingPathComponent("b.txt").path))
    }

    // MARK: - Specific-file targets

    func test_wipeContents_onSpecificFileRemovesIt() throws {
        let file = try writeFile("kbd.db", in: sandbox)
        let target = makeTarget(path: file.path, isFile: true)
        let result = cleaner.clean(target: target, strategy: .wipeContents)
        XCTAssertTrue(result.success)
        XCTAssertFalse(fm.fileExists(atPath: file.path))
    }

    func test_wipeContents_refusesTopLevelSymlinkTarget() throws {
        let outside = sandbox.appendingPathComponent("outside", isDirectory: true)
        let link = sandbox.appendingPathComponent("link", isDirectory: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)

        let target = makeTarget(path: link.path)
        let result = cleaner.clean(target: target, strategy: .wipeContents)

        XCTAssertFalse(result.success)
        XCTAssertTrue(result.error?.contains("symlink") == true)
    }

    func test_deleteDatabases_skipsSymlinkDatabaseFiles() throws {
        let dir = sandbox.appendingPathComponent("db-links", isDirectory: true)
        let outside = sandbox.appendingPathComponent("outside.db")
        let link = dir.appendingPathComponent("linked.db")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try "secret".data(using: .utf8)!.write(to: outside)
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)

        let target = makeTarget(path: dir.path)
        let result = cleaner.clean(target: target, strategy: .deleteDatabases)

        XCTAssertTrue(result.success, "expected success, got \(String(describing: result.error))")
        XCTAssertTrue(fm.fileExists(atPath: outside.path))
        XCTAssertTrue(PathSafety.isSymbolicLink(at: link.path))
    }

    // MARK: - Locked targets are left alone

    /// Locks `dir` the way a manual Blitz does and returns the target plus a
    /// guard/cleaner pair bound to the sandbox. Callers unlock in `defer` so
    /// tearDown can delete the sandbox.
    private func lockedFixture(_ dir: URL) throws -> (PrivacyTarget, FileSystemGuard, PrivacyCleaner) {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try writeFile("a.bin", in: dir)
        let target = makeTarget(path: dir.path)
        let guardService = FileSystemGuard(libraryRoot: sandbox.path)
        let lockingCleaner = PrivacyCleaner(libraryRoot: sandbox.path, guardService: guardService)
        let locked = lockingCleaner.clean(target: target, strategy: .replaceWithFile)
        XCTAssertTrue(locked.success, locked.error ?? "")
        XCTAssertTrue(guardService.isLocked(target), "precondition: target is locked")
        return (target, guardService, lockingCleaner)
    }

    private func assertStillLocked(
        _ target: PrivacyTarget,
        _ guardService: FileSystemGuard,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(guardService.isLocked(target), "lock must survive", file: file, line: line)
        var isDir: ObjCBool = false
        _ = fm.fileExists(atPath: target.resolvedPath, isDirectory: &isDir)
        XCTAssertFalse(isDir.boolValue, "the lock file must still be in place, not a recreated directory",
                       file: file, line: line)
    }

    func test_wipeContents_leavesLockedTargetLocked() throws {
        let (target, guardService, lockingCleaner) = try lockedFixture(sandbox.appendingPathComponent("Biome"))
        defer { try? guardService.unlockTarget(target) }

        // The default scheduled run downgrades a lock to a wipe; that wipe
        // must be a no-op, not an unlock.
        let jobs = SchedulerService.sanitiseForUnattendedRun(
            [CleaningJob(target: target, strategy: .replaceWithFile)], allowAggressive: false)
        XCTAssertEqual(jobs[0].strategy, .wipeContents)
        let result = lockingCleaner.cleanAll(jobs: jobs)[0]

        XCTAssertTrue(result.success)
        XCTAssertEqual(result.bytesReclaimed, 0)
        XCTAssertEqual(result.note, PrivacyCleaner.lockedSkipNote)
        assertStillLocked(target, guardService)
    }

    func test_deleteDatabases_leavesLockedTargetLocked() throws {
        let (target, guardService, lockingCleaner) = try lockedFixture(sandbox.appendingPathComponent("Knowledge"))
        defer { try? guardService.unlockTarget(target) }

        let result = lockingCleaner.clean(target: target, strategy: .deleteDatabases)

        XCTAssertTrue(result.success)
        XCTAssertEqual(result.note, PrivacyCleaner.lockedSkipNote)
        assertStillLocked(target, guardService)
    }

    func test_unlock_removesLockAndRecreatesEmptyDirectory() throws {
        let dir = sandbox.appendingPathComponent("Trial")
        let (target, guardService, lockingCleaner) = try lockedFixture(dir)
        defer { try? guardService.unlockTarget(target) }

        try lockingCleaner.unlock(target: target)

        XCTAssertFalse(guardService.isLocked(target))
        var isDir: ObjCBool = false
        XCTAssertTrue(fm.fileExists(atPath: dir.path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue, "unlock recreates the directory")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), [])
    }

    // MARK: - bytesReclaimed is measured, not assumed

    func test_deleteDatabases_reportsOnlyBytesActuallyRemoved() throws {
        let dir = sandbox.appendingPathComponent("measured")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try writeFile("keep.txt", in: dir, contents: String(repeating: "k", count: 1000))
        _ = try writeFile("foo.db", in: dir, contents: String(repeating: "d", count: 300))

        let result = cleaner.clean(target: makeTarget(path: dir.path), strategy: .deleteDatabases)

        XCTAssertTrue(result.success)
        XCTAssertEqual(result.bytesReclaimed, 300, "must not claim the whole directory")
    }

    func test_wipeContents_countsHiddenFilesInBytesReclaimed() throws {
        let dir = sandbox.appendingPathComponent("hidden")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try writeFile(".hidden", in: dir, contents: String(repeating: "h", count: 50))
        _ = try writeFile("a.bin", in: dir, contents: String(repeating: "a", count: 100))

        let result = cleaner.clean(target: makeTarget(path: dir.path), strategy: .wipeContents)

        XCTAssertTrue(result.success)
        XCTAssertEqual(result.bytesReclaimed, 150)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), [])
    }

    func test_cleanAllDetailed_runsDisjointJobsInOrderAndReportsPostCleanState() throws {
        var jobs: [CleaningJob] = []
        for idx in 0..<6 {
            let dir = sandbox.appendingPathComponent("parallel-\(idx)")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            _ = try writeFile("item.bin", in: dir, contents: String(repeating: "x", count: (idx + 1) * 25))
            jobs.append(CleaningJob(target: makeTarget(path: dir.path), strategy: .wipeContents))
        }

        let detailed = cleaner.cleanAllDetailed(jobs: jobs)

        XCTAssertEqual(detailed.count, jobs.count)
        for (idx, item) in detailed.enumerated() {
            XCTAssertEqual(item.result.targetID, jobs[idx].target.id)
            XCTAssertTrue(item.result.success)
            XCTAssertEqual(item.result.bytesReclaimed, Int64((idx + 1) * 25))
            XCTAssertEqual(item.postCleanState?.size, 0)
            XCTAssertEqual(item.postCleanState?.isLocked, false)
            XCTAssertEqual(item.postCleanState?.exists, true)
        }
    }

    func test_isSymbolicLink_detectsBrokenAndValidSymlinksViaLstat() throws {
        let broken = sandbox.appendingPathComponent("broken-link")
        try fm.createSymbolicLink(atPath: broken.path, withDestinationPath: "/nonexistent/destination/path")
        let regular = try writeFile("regular.txt", in: sandbox)

        XCTAssertTrue(PathSafety.isSymbolicLink(at: broken.path))
        XCTAssertFalse(PathSafety.isSymbolicLink(at: regular.path))
        XCTAssertFalse(PathSafety.isSymbolicLink(at: sandbox.appendingPathComponent("missing").path))
    }

    func test_deleteDatabases_removesSqliteSidecarsForDirectoryAndFileTargets() throws {
        // Directory target: `.db-wal`, `.db-shm`, `.db-journal` must be removed while non-db stays.
        let dir = sandbox.appendingPathComponent("wal-dir")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try writeFile("knowledgeC.db", in: dir, contents: "1111")
        _ = try writeFile("knowledgeC.db-wal", in: dir, contents: "22222")
        _ = try writeFile("knowledgeC.db-shm", in: dir, contents: "333")
        _ = try writeFile("knowledgeC.db-journal", in: dir, contents: "44")
        _ = try writeFile("notes.txt", in: dir, contents: "keep")
        _ = try writeFile("notes.txt-wal", in: dir, contents: "keep-not-db")

        let dirResult = cleaner.clean(target: makeTarget(path: dir.path), strategy: .deleteDatabases)
        XCTAssertTrue(dirResult.success)
        XCTAssertEqual(dirResult.bytesReclaimed, 14)
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: dir.path)), ["notes.txt", "notes.txt-wal"])

        // Specific-file target (e.g. AutocorrectionRejections.db): sidecars removed too.
        let fileDir = sandbox.appendingPathComponent("wal-file")
        try fm.createDirectory(at: fileDir, withIntermediateDirectories: true)
        let dbFile = try writeFile("AutocorrectionRejections.db", in: fileDir, contents: "aaaa")
        let walFile = try writeFile("AutocorrectionRejections.db-wal", in: fileDir, contents: "bbbbbb")
        let shmFile = try writeFile("AutocorrectionRejections.db-shm", in: fileDir, contents: "cc")

        let fileResult = cleaner.clean(
            target: makeTarget(path: dbFile.path, strategies: [.deleteDatabases], defaultStrategy: .deleteDatabases, isFile: true),
            strategy: .deleteDatabases
        )
        XCTAssertTrue(fileResult.success)
        XCTAssertEqual(fileResult.bytesReclaimed, 12)
        XCTAssertFalse(fm.fileExists(atPath: dbFile.path))
        XCTAssertFalse(fm.fileExists(atPath: walFile.path))
        XCTAssertFalse(fm.fileExists(atPath: shmFile.path))
    }

    func test_wipeContents_continuesPastUndeletableChildAndReportsPartialFailure() throws {
        let dir = sandbox.appendingPathComponent("partial-wipe")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let lockedChild = try writeFile("00-locked.bin", in: dir, contents: "locked")
        _ = try writeFile("01-removable.bin", in: dir, contents: String(repeating: "a", count: 80))
        _ = try writeFile("02-removable.bin", in: dir, contents: String(repeating: "b", count: 40))

        // Make one child immutable so `removeItem` fails on it while siblings stay removable.
        try fm.setAttributes([.immutable: true], ofItemAtPath: lockedChild.path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: lockedChild.path) }

        let result = cleaner.clean(target: makeTarget(path: dir.path), strategy: .wipeContents)

        XCTAssertFalse(result.success, "undeletable child must be reported as a failure")
        XCTAssertEqual(result.bytesReclaimed, 120, "all removable siblings must still be deleted and counted")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), ["00-locked.bin"])
    }
}
