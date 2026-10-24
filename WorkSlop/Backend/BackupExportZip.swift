import Foundation
import ZIPFoundation

/// Zip for Option-4 backup packages (WorkSlop v4 step 2).
///
/// A package is a directory (see `BackupExportStore`) or, since step 2,
/// a `.zip` of one. The zip holds the package's entries relative to the
/// package root — no top-level folder — so unzipping reproduces the
/// package directory exactly.
///
/// The unzip half was deleted in build 13 with the import variant that
/// was its only caller; only the zip half survives, for the Get Backup
/// File export flow.
///
/// Uses ZIPFoundation, already a dependency of the app (via the local
/// Minimuxer package) for PosterBoard packs — no new dependency.
enum BackupExportZip {
    /// Zip a whole package directory into `<packageName>.zip` next to
    /// it (in `BackupExportStore.root`). The name loop mirrors the
    /// package-naming loop in `getBackupFileRun`: a stale zip of the
    /// same name is never overwritten, a `-2`, `-3`, … suffix is used
    /// instead. The source directory is left untouched — the caller
    /// decides what to do with it (step 2 keeps it; the user deletes
    /// it with the existing Delete button if they want).
    static func zip(package: URL) throws -> URL {
        let fm = FileManager.default
        let root = package.deletingLastPathComponent()
        var zipName = package.lastPathComponent + ".zip"
        var zipURL = root.appendingPathComponent(zipName, conformingTo: .data)
        var suffix = 2
        while fm.fileExists(atPath: zipURL.path) {
            zipName = "\(package.lastPathComponent)-\(suffix).zip"
            zipURL = root.appendingPathComponent(zipName, conformingTo: .data)
            suffix += 1
        }
        let archive = try Archive(url: zipURL, accessMode: .create)
        // No `.skipsHiddenFiles`: a package is zipped whole — a hidden
        // entry silently left out would make the zip a different
        // package from the directory it claims to be.
        guard let walker = fm.enumerator(at: package, includingPropertiesForKeys: nil) else {
            // The archive file already exists at this point (empty) —
            // it must not survive to pose as a package in the picker.
            try? fm.removeItem(at: zipURL)
            throw GoldenNuggetError(
                "Could not list the backup package to zip it (\(package.lastPathComponent)).")
        }
        do {
            for case let url as URL in walker {
                // Relative path inside the package, e.g. "Manifest.db"
                // or "ab/cdef1234…". `addEntry(with:relativeTo:)`
                // handles files, directories and symlinks itself.
                let relative = String(url.path.dropFirst(package.path.count + 1))
                try archive.addEntry(with: relative, relativeTo: package,
                                     compressionMethod: .deflate)
            }
        } catch {
            // A half-written zip must never pose as a package.
            try? fm.removeItem(at: zipURL)
            throw error
        }
        return zipURL
    }
}
