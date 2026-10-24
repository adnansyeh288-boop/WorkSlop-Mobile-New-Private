import Foundation

/// The on-disk store of Option-4 backup packages (WorkSlop v4,
/// "Get Backup File").
///
/// A **package** is one directory whose top level holds the contents of a
/// backup device directory, exactly as a `ProtectiveBackup.run` pull leaves
/// them:
///
///   * `Manifest.db` — the device-authored sqlite manifest (the `Files`
///     table the device uploaded, replacing the host's placeholder);
///   * `Manifest.plist`, `Status.plist`, `Info.plist` — the backup metadata
///     files present in the pulled device directory;
///   * the sharded payload tree, `<xx>/<fileID>`.
///
/// Since step 2 a package may also be a **`.zip` of such a directory**
/// (produced by the Get Backup File export flow, see
/// `BackupExportZip`): the zip holds the directory shape above, so a
/// future consumer unpacks it and sees exactly that shape.
///
/// Packages are produced by `GoldenNuggetEngine.getBackupFile` (which pulls
/// into a dot-prefixed staging directory under `root` and moves the finished
/// device directory here). No apply method in this build consumes a
/// package (the import variant that used to was deleted in build 13).
/// Nothing in this store prunes or rewrites a package: what the pull left is
/// what is kept.
enum BackupExportStore {
    /// `<Documents>/ExportedBackups/` — see `AppPaths.exportedBackups`.
    static var root: URL { AppPaths.exportedBackups }

    /// The finished packages under `root`, newest first by creation date.
    ///
    /// Dot-prefixed entries are excluded: that is where in-flight pulls
    /// stage (`.staging-<uuid>`), and a staging directory may be
    /// partial — the run that owns it removes it on completion. Since
    /// step 2 a package is a directory **or** a `.zip` file of one;
    /// anything else is not a package.
    static func packageURLs() -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey, .isRegularFileKey])
        else { return [] }
        let packages = entries.filter { url in
            guard !url.lastPathComponent.hasPrefix(".") else { return false }
            guard let values = try? url.resourceValues(
                forKeys: [.isDirectoryKey, .isRegularFileKey]) else { return false }
            if values.isDirectory == true { return true }
            return values.isRegularFile == true
                && url.pathExtension.lowercased() == "zip"
        }
        return packages.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.creationDateKey]))?
                .creationDate ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.creationDateKey]))?
                .creationDate ?? .distantPast
            return da > db
        }
    }

    /// Total bytes of a package: for a directory, the regular files
    /// under it — metadata plists, `Manifest.db` and every shard
    /// payload alike; for a `.zip` package, the archive file itself.
    static func size(of package: URL) -> Int64 {
        let fm = FileManager.default
        if let values = try? package.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]),
           values.isDirectory != true {
            return Int64(values.fileSize ?? 0)
        }
        guard let walker = fm.enumerator(
            at: package, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(
                forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize
            else { continue }
            total += Int64(size)
        }
        return total
    }
}
