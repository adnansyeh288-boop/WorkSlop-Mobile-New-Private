import Foundation

/// The Apply methods of WorkSlop v4 — the user's locked menu structure
/// (2026-10-24), plus the All Data pair added later (2026-10-27).
/// This enum is the shared contract between the Apply UI and
/// the engine; the cases and the user-facing labels are fixed.
///
/// - `normal`: the proven behaviour — protective backup on iOS 27, partial
///   restore on iOS 26 — plus the free-space fix on the iOS 27 path.
/// - `ios27PartialRestore`: iOS 27 only. A fresh port of GoldenNugget's
///   force-partial-restore method, built as its own construction
///   (`IOS27PartialRestore.swift`) — a legacy MBDB partial backup built
///   from nothing and restored with no protective backup phase. RISKY:
///   photos/videos can be lost and the iPhone can bootloop or brick.
///   It has no import variant and never hijacks Reset/Remove: Remove
///   has its own separate Partial-27 entry (step 5), it is not this
///   Apply case bent onto Remove.
/// - `getBackupFile`: a standalone action (not an apply) that pulls a
///   device-authored MobileBackup package the user can keep as a safety
///   copy outside any restore. Works on iOS 26 and 27.
/// - `allDataBackup`: a standalone action (not an apply) that pulls
///   an UNFILTERED device backup — including CameraRoll/Media and
///   app containers — into its own store, as a wrapper holding the
///   All Data marker plus the device directory. Works on iOS 26
///   and 27. Unencrypted, so keychain is skipped and Health
///   (encrypted-only) is excluded.
/// - `restoreAllData`: a standalone action (not an apply) that
///   restores a zip made by All Data Backup, picked in Files.
///   The zip is verified (marker, same iPhone, CameraRoll
///   payloads) before any restore, and the restore sends
///   `RemoveItemsNotRestored` explicitly as false. Protective Get
///   Backup File zips are rejected here. Neither All Data action
///   is device-proven.
enum ApplyMethod: String, CaseIterable, Identifiable, Sendable {
    case normal
    case ios27PartialRestore
    case getBackupFile
    case allDataBackup
    case restoreAllData

    var id: String { rawValue }

    /// The exact user-facing label.
    var label: String {
        switch self {
        case .normal: return "Normal Method"
        case .ios27PartialRestore: return "iOS 27 Partial Restore"
        case .getBackupFile: return "Get Backup File"
        case .allDataBackup: return "All Data Backup"
        case .restoreAllData: return "Restore All Data"
        }
    }

    /// True for the method that only exists on iOS 27 — it must refuse
    /// (not silently fall back) on any other major version.
    var requiresIOS27: Bool {
        switch self {
        case .ios27PartialRestore: return true
        case .normal, .getBackupFile, .allDataBackup, .restoreAllData: return false
        }
    }
}
