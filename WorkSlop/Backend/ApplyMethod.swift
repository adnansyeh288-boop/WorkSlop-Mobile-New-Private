import Foundation

/// The three Apply methods of WorkSlop v4 — the user's locked menu structure
/// (2026-10-24). This enum is the shared contract between the Apply UI and
/// the engine; the cases and the user-facing labels are fixed.
///
/// - `normal`: the proven behaviour — protective backup on iOS 27, partial
///   restore on iOS 26 — plus the free-space fix on the iOS 27 path.
/// - `ios27PartialRestore`: iOS 27 only. A fresh port of GoldenNugget's
///   force-partial-restore method, built as its own construction
///   (`IOS27PartialRestore.swift`) — a legacy MBDB partial backup built
///   from nothing and restored with no protective backup phase. RISKY:
///   photos/videos can be lost and the iPhone can bootloop or brick.
///   It has no import variant and never hijacks Reset/Remove.
/// - `getBackupFile`: a standalone action (not an apply) that pulls a
///   device-authored MobileBackup package the user can keep as a safety
///   copy outside any restore. Works on iOS 26 and 27.
enum ApplyMethod: String, CaseIterable, Identifiable, Sendable {
    case normal
    case ios27PartialRestore
    case getBackupFile

    var id: String { rawValue }

    /// The exact user-facing label.
    var label: String {
        switch self {
        case .normal: return "Normal Method"
        case .ios27PartialRestore: return "iOS 27 Partial Restore"
        case .getBackupFile: return "Get Backup File"
        }
    }

    /// True for the method that only exists on iOS 27 — it must refuse
    /// (not silently fall back) on any other major version.
    var requiresIOS27: Bool {
        switch self {
        case .ios27PartialRestore: return true
        case .normal, .getBackupFile: return false
        }
    }
}
