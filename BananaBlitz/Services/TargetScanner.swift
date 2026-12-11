import Darwin
import Foundation

/// Single-pass filesystem metrics for one privacy target.
struct TargetStats {
    let size: Int64
    let itemCount: Int
    let exists: Bool
    let isLocked: Bool

    static let missing = TargetStats(size: 0, itemCount: 0, exists: false, isLocked: false)
}

/// A pre-computed snapshot of every target's size + lock state.
/// View code reads from `AppState.scanResults` / `AppState.lockStates`,
/// which are populated from this in one publish.
struct ScanSummary {
    var sizes: [String: Int64]
    var lockStates: [String: Bool]
    /// `targetID → path exists on this Mac`. Lets the UI distinguish a target
    /// that is genuinely absent from one that is merely empty.
    var presence: [String: Bool]

    static let empty = ScanSummary(sizes: [:], lockStates: [:], presence: [:])
}

/// Scans privacy targets on disk to determine their existence, size, and lock status.
final class TargetScanner {
    static let shared = TargetScanner()

    private let fileManager = FileManager.default
    private static let directoryKeys: [URLResourceKey] = [.fileSizeKey, .isSymbolicLinkKey]
    private static let directoryKeySet: Set<URLResourceKey> = Set(directoryKeys)

    // MARK: - Scanning

    /// Scan all targets concurrently and return a dictionary of targetID → size in bytes.
    func scanAll() -> [String: Int64] {
        scan(targets: PrivacyTarget.allTargets)
    }

    /// Scan all targets concurrently in a single pass per target, returning
    /// sizes, lock states, and presence. Run off-main.
    func summariseAll() -> ScanSummary {
        let targets = PrivacyTarget.allTargets
        var results = Array<TargetStats>(repeating: .missing, count: targets.count)

        results.withUnsafeMutableBufferPointer { buffer in
            DispatchQueue.concurrentPerform(iterations: targets.count) { index in
                autoreleasepool {
                    let fm = FileManager()
                    buffer[index] = self.stats(for: targets[index], fileManager: fm)
                }
            }
        }

        var sizes: [String: Int64] = [:]
        var locks: [String: Bool] = [:]
        var presence: [String: Bool] = [:]
        sizes.reserveCapacity(targets.count)
        locks.reserveCapacity(targets.count)
        presence.reserveCapacity(targets.count)

        for (index, target) in targets.enumerated() {
            let stat = results[index]
            sizes[target.id] = stat.size
            locks[target.id] = stat.isLocked
            presence[target.id] = stat.exists
        }
        return ScanSummary(sizes: sizes, lockStates: locks, presence: presence)
    }

    /// Scan targets in a specific level concurrently.
    func scan(level: CleaningLevel) -> [String: Int64] {
        scan(targets: PrivacyTarget.targets(for: level))
    }

    private func scan(targets: [PrivacyTarget]) -> [String: Int64] {
        var sizesByIndex = Array<Int64>(repeating: 0, count: targets.count)

        sizesByIndex.withUnsafeMutableBufferPointer { buffer in
            DispatchQueue.concurrentPerform(iterations: targets.count) { index in
                autoreleasepool {
                    let fm = FileManager()
                    buffer[index] = self.stats(for: targets[index], fileManager: fm).size
                }
            }
        }

        var results: [String: Int64] = [:]
        results.reserveCapacity(targets.count)
        for (index, target) in targets.enumerated() {
            results[target.id] = sizesByIndex[index]
        }
        return results
    }

    // MARK: - Individual Target Info

    /// Single-pass inspection of a target: existence, lock flag, total byte size,
    /// and item count without walking the directory tree more than once.
    /// Uses `lstat` so a symlink at the target path itself is never followed
    /// (ancestor symlinks are guarded by `PathSafety.validateTargetPath`).
    func stats(for target: PrivacyTarget, fileManager: FileManager = .default) -> TargetStats {
        let path = target.resolvedPath
        var st = stat()
        let mainExists = lstat(path, &st) == 0

        if target.isSpecificFile {
            var totalSize: Int64 = 0
            var itemCount = 0
            var exists = false
            var isLocked = false

            if mainExists {
                let fileType = st.st_mode & S_IFMT
                if fileType == S_IFLNK {
                    return TargetStats(size: 0, itemCount: 0, exists: true, isLocked: false)
                }
                exists = true
                totalSize += Int64(st.st_size)
                itemCount += 1
                isLocked = (st.st_flags & UInt32(UF_IMMUTABLE)) != 0
            }

            // Include SQLite WAL/SHM/journal sidecars for specific-file database
            // targets so Targets, DryRun, and PrivacyCleaner report the same bytes.
            if CleaningStrategy.isDatabaseFileName((path as NSString).lastPathComponent) {
                for sidecar in CleaningStrategy.databaseSidecarPaths(for: path) {
                    var sidecarStat = stat()
                    guard lstat(sidecar, &sidecarStat) == 0 else { continue }
                    guard (sidecarStat.st_mode & S_IFMT) == S_IFREG else { continue }
                    exists = true
                    totalSize += Int64(sidecarStat.st_size)
                    itemCount += 1
                }
            }

            guard exists else { return .missing }
            return TargetStats(size: totalSize, itemCount: itemCount, exists: true, isLocked: isLocked)
        }

        guard mainExists else {
            return .missing
        }

        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            return TargetStats(size: 0, itemCount: 0, exists: true, isLocked: false)
        }

        let isDir = fileType == S_IFDIR
        let isImmutable = (st.st_flags & UInt32(UF_IMMUTABLE)) != 0

        if !isDir {
            let size = Int64(st.st_size)
            return TargetStats(size: size, itemCount: 1, exists: true, isLocked: isImmutable)
        }

        let (size, count) = directoryStats(path: path, fileManager: fileManager)
        return TargetStats(size: size, itemCount: count, exists: true, isLocked: false)
    }

    /// Calculate the total size of a target on disk.
    func targetSize(_ target: PrivacyTarget) -> Int64 {
        stats(for: target, fileManager: fileManager).size
    }

    /// Check if a target path exists on disk (without following symlinks).
    func targetExists(_ target: PrivacyTarget) -> Bool {
        var st = stat()
        return lstat(target.resolvedPath, &st) == 0
    }

    /// Check if a target is currently locked (replaced with immutable file).
    /// Hits the filesystem — prefer `AppState.lockStates[target.id]` from view code.
    func isLocked(_ target: PrivacyTarget) -> Bool {
        FileSystemGuard.shared.isLocked(target)
    }

    /// Count the number of files inside a target directory.
    func fileCount(_ target: PrivacyTarget) -> Int {
        stats(for: target, fileManager: fileManager).itemCount
    }

    // MARK: - Helpers

    /// Recursively calculate the size and item count of a directory in one pass.
    /// Skips symbolic links for size to avoid following them out of the target tree.
    /// Hidden files and package contents are counted, because a wipe deletes
    /// them too — the number shown must match the number reclaimed.
    private func directoryStats(path: String, fileManager: FileManager) -> (size: Int64, count: Int) {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: Self.directoryKeys,
            options: []
        ) else { return (0, 0) }

        var totalSize: Int64 = 0
        var itemCount = 0
        let keySet = Self.directoryKeySet

        while true {
            let hasMore = autoreleasepool { () -> Bool in
                guard let fileURL = enumerator.nextObject() as? URL else {
                    return false
                }
                itemCount += 1
                if let values = try? fileURL.resourceValues(forKeys: keySet),
                   values.isSymbolicLink != true,
                   let size = values.fileSize {
                    totalSize += Int64(size)
                }
                return true
            }
            if !hasMore { break }
        }
        return (totalSize, itemCount)
    }
}

// MARK: - Formatting Helpers

extension Int64 {
    /// Format bytes into a human-readable string (e.g. "142 MB").
    var formattedBytes: String {
        ByteCountFormatter.string(fromByteCount: self, countStyle: .file)
    }
}
