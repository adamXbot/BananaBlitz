import Foundation

/// The method used to clean a specific privacy target.
enum CleaningStrategy: String, CaseIterable, Codable, Identifiable {
    case wipeContents
    case replaceWithFile
    case deleteDatabases

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .wipeContents:    return "Wipe Contents"
        case .replaceWithFile: return "Lock with Immutable File"
        case .deleteDatabases: return "Delete Databases Only"
        }
    }

    var description: String {
        switch self {
        case .wipeContents:
            return "Delete all files inside the directory. The daemon will recreate them on next run."
        case .replaceWithFile:
            return "Deletes the directory, then replaces it with a locked empty file the daemon can't recreate. The lock is reversible with the recovery script; the deleted contents are not."
        case .deleteDatabases:
            return "Delete only database files (.db, .sqlite, .sqlite3, .segb, and their -wal/-shm/-journal sidecars). Least disruptive option."
        }
    }

    var icon: String {
        switch self {
        case .wipeContents:    return "trash"
        case .replaceWithFile: return "lock.fill"
        case .deleteDatabases: return "cylinder.split.1x2"
        }
    }

    var isAggressive: Bool {
        self == .replaceWithFile
    }

    /// File extensions the "Delete Databases Only" strategy removes. Single
    /// source of truth for the cleaner, the dry run and the user-facing copy.
    static let databaseExtensions: Set<String> = [
        "db", "sqlite", "sqlite3", "sqlite-shm", "sqlite-wal", "segb"
    ]

    /// SQLite journal/WAL companion suffixes appended to database filenames
    /// (e.g. `knowledgeC.db-wal`, `AutocorrectionRejections.db-shm`).
    static let databaseSidecarSuffixes: [String] = ["-wal", "-shm", "-journal"]

    /// True when `fileName` is a database file or a SQLite sidecar (`-wal`,
    /// `-shm`, `-journal`) for a database file.
    static func isDatabaseFileName(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        let directExt = (lower as NSString).pathExtension
        if databaseExtensions.contains(directExt) { return true }

        for suffix in databaseSidecarSuffixes where lower.hasSuffix(suffix) {
            let base = String(lower.dropLast(suffix.count))
            let baseExt = (base as NSString).pathExtension
            if databaseExtensions.contains(baseExt) {
                return true
            }
        }
        return false
    }

    /// Companion WAL/SHM/journal paths for a specific database file.
    static func databaseSidecarPaths(for filePath: String) -> [String] {
        databaseSidecarSuffixes.map { filePath + $0 }
    }
}
