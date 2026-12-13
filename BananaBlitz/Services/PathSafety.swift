import Darwin
import Foundation

/// Shared guardrails for every filesystem operation BananaBlitz performs.
///
/// The target registry is fixed today, but keeping this validation at the
/// service boundary protects future code paths from accidentally operating
/// outside the user's Library or through symlinked parent directories.
enum PathSafety {
    static var defaultLibraryRoot: String {
        (NSHomeDirectory() as NSString).appendingPathComponent("Library")
    }

    static func validateTargetPath(
        _ path: String,
        libraryRoot: String = PathSafety.defaultLibraryRoot,
        rejectExistingSymlink: Bool = true
    ) throws {
        let standardised = (path as NSString).standardizingPath
        let standardisedLibrary = (libraryRoot as NSString).standardizingPath

        try assertInsideStandardisedLibrary(
            standardised,
            originalPath: path,
            standardisedLibrary: standardisedLibrary
        )
        try assertNoSymlinkedAncestors(
            standardised: standardised,
            standardisedLibrary: standardisedLibrary
        )

        if rejectExistingSymlink, isSymbolicLink(at: path) {
            throw BananaBlitzError.refusedSymlink(path)
        }
    }

    static func assertInsideLibrary(
        _ path: String,
        libraryRoot: String = PathSafety.defaultLibraryRoot
    ) throws {
        let standardised = (path as NSString).standardizingPath
        let standardisedLibrary = (libraryRoot as NSString).standardizingPath
        try assertInsideStandardisedLibrary(
            standardised,
            originalPath: path,
            standardisedLibrary: standardisedLibrary
        )
    }

    /// Fast path for hot loops where `libraryRoot` has already been standardised once.
    static func assertInsideStandardisedLibrary(
        _ path: String,
        standardisedLibrary: String
    ) throws {
        let standardised = (path as NSString).standardizingPath
        try assertInsideStandardisedLibrary(
            standardised,
            originalPath: path,
            standardisedLibrary: standardisedLibrary
        )
    }

    private static func assertInsideStandardisedLibrary(
        _ standardised: String,
        originalPath: String,
        standardisedLibrary: String
    ) throws {
        if standardised == standardisedLibrary { return }
        if standardised.hasPrefix(standardisedLibrary + "/") { return }

        throw BananaBlitzError.refusedOutsideLibrary(originalPath)
    }

    /// Single-syscall symlink check via POSIX `lstat`, avoiding `URL` and
    /// throwing `NSError` allocations on every non-symlink path.
    static func isSymbolicLink(at path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func assertNoSymlinkedAncestors(
        standardised: String,
        standardisedLibrary: String
    ) throws {
        let libraryComponents = (standardisedLibrary as NSString).pathComponents
        let pathComponents = (standardised as NSString).pathComponents

        guard pathComponents.count > libraryComponents.count else { return }

        var current = standardisedLibrary
        for component in pathComponents.dropFirst(libraryComponents.count).dropLast() {
            current = current.hasSuffix("/") ? current + component : current + "/" + component
            if isSymbolicLink(at: current) {
                throw BananaBlitzError.refusedSymlink(current)
            }
        }
    }
}
