import Foundation

/// On-disk byte measurement for the backup/restore status block
/// ("Your iPhone Backup File Status" / "Your iPhone Restore File Status",
/// 2026-10-31).
///
/// Honesty contract — read before reusing:
/// - Backup phase: `bytesUnder(deviceDir)` is bytes that have actually
///   LANDED on disk in the backup being pulled. It is sampled only when
///   the Rust progress callback crosses a new 5 % step, so at most ~20
///   walks per run; the walk itself never throws into the run, it just
///   skips unreadable entries.
/// - Restore phase: the host has no read primitive, so device-side bytes
///   are NEVER measured. The GB shown is the ON-DISK package total,
///   paired with the device-reported served percent — and the detail
///   string says exactly that ("Package … · served …%"), never a
///   fake "restored X GB" byte counter.
enum BackupByteMeter {
    /// Recursive byte sum under `url`. Files only; directories contribute
    /// nothing themselves. Returns a partial sum (never throws) when part
    /// of the tree is unreadable mid-transfer.
    static func bytesUnder(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: [],
            errorHandler: { _, _ in true }
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]),
                  values.isDirectory != true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    /// Decimal figure like iOS storage displays (1000-based): "12.4 GB",
    /// "843 MB" below 1 GB, "0 MB" for an empty tree.
    static func format(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 MB" }
        if bytes < 1_000_000 {
            return String(format: "%.0f KB", Double(bytes) / 1_000.0)
        }
        if bytes < 1_000_000_000 {
            return String(format: "%.0f MB", Double(bytes) / 1_000_000.0)
        }
        return String(format: "%.1f GB", Double(bytes) / 1_000_000_000.0)
    }
}
