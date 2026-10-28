import Foundation
import ZIPFoundation

/// The on-disk shape of an All Data backup package, and the checks
/// Restore All Data runs before any restore is attempted.
///
/// Package shape (this is what makes an All Data zip distinguishable
/// from a protective Get Backup File zip, which must be rejected
/// here):
///
///   * a wrapper directory in `AllDataBackupStore.root`, named
///     `ALLDATA-YYYYMMDD-HHmmss-<udid8>/`;
///   * inside it, `workslop-all-data.json` — the type marker — at
///     the wrapper root;
///   * inside it, `<udid>/` — the device directory itself
///     (`Manifest.db`, `Manifest.plist`, `Info.plist`, shards).
///
/// The zip holds exactly that wrapper shape, so unzipping a zip
/// reproduces it: the marker sits at the zip root, OUTSIDE the
/// device directory, and the directory handed to the restore
/// (`<staging>/<udid>/`) stays clean. `BackupExportZip.zip` is
/// reused for the export itself — it zips a directory whole, so
/// zipping the wrapper gives the marker-plus-device-dir layout
/// for free, with no extra copy.
///
/// A protective Get Backup File package has a different shape
/// (the device directory at the package root, no marker), so it
/// fails verification on the marker check before anything else
/// is examined — and a foreign zip that merely contains a
/// `Manifest.db` fails the same way.
enum AllDataPackage {
    /// `<Documents>/AllDataBackups/` — see `AppPaths.allDataBackups`.
    /// Never mixed with `BackupExportStore.root` (Get Backup File
    /// packages): the two stores holding the two package types in
    /// the same directory is how a protective zip gets picked for
    /// an All Data restore.
    static var root: URL { AppPaths.allDataBackups }

    /// Marker file name, at the wrapper/zip root.
    static let markerFileName = "workslop-all-data.json"

    /// The marker contents. `created` is ISO 8601, written by the
    /// engine at export time; verification only checks `type`.
    struct Marker: Codable {
        var type: String
        var formatVersion: Int
        var udid: String
        var created: String
    }

    /// What a verified staged package carries, for the log line.
    struct Verification {
        /// `<staging>/<udid>/` — the directory handed to the restore.
        var deviceDir: URL
        var udid: String
        var rowCount: Int
        var cameraRollPayloads: Int
    }

    /// Write the type marker into a wrapper directory. Called by
    /// the engine after the device directory has been moved under
    /// the wrapper and before the wrapper is zipped.
    static func writeMarker(into wrapper: URL, udid: String) throws {
        let formatter = ISO8601DateFormatter()
        let marker = Marker(type: "all-data", formatVersion: 1,
                            udid: udid, created: formatter.string(from: Date()))
        let data = try JSONEncoder().encode(marker)
        try data.write(to: wrapper.appendingPathComponent(markerFileName))
    }

    /// Read the marker from an unzipped staging tree. Returns nil
    /// when the file is absent or unparseable — both mean "not an
    /// All Data package" to the verifier, never "assume it is".
    static func readMarker(at stagingRoot: URL) -> Marker? {
        let url = stagingRoot.appendingPathComponent(markerFileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Marker.self, from: data)
    }

    /// Verify an unzipped All Data package BEFORE any restore.
    /// Throws a plain-English `GoldenNuggetError` on the first
    /// failed check — no guessing, no partial restore attempt.
    /// Checks, in order:
    ///   1. the All Data marker exists and says `all-data`, with
    ///      the format version this app writes (root-fix #8: a
    ///      future format must not be silently accepted);
    ///   2. the marker's UDID is this iPhone's UDID (a backup from
    ///      another iPhone is rejected, not renamed — the manifest
    ///      plists carry the original UDID and the device may
    ///      validate it);
    ///   3. `<udid>/Manifest.db` and `<udid>/Info.plist` exist;
    ///   4. at least one CameraRoll file row has a payload on disk
    ///      — the check that separates a genuine All Data package
    ///      from a protective one.
    static func verifyStagedPackage(stagingRoot: URL, currentUDID: String) throws -> Verification {
        guard let marker = readMarker(at: stagingRoot), marker.type == "all-data" else {
            throw GoldenNuggetError(
                "This is not an All Data backup: the All Data marker is missing. "
                + "Protective Get Backup File zips are rejected by Restore All Data — "
                + "pick a zip made by All Data Backup.")
        }
        guard marker.formatVersion == 1 else {
            throw GoldenNuggetError(
                "This All Data backup uses format version \(marker.formatVersion), which this "
                + "build does not understand (it writes version 1). It cannot be restored here.")
        }
        guard marker.udid == currentUDID else {
            throw GoldenNuggetError(
                "This backup was made from a different iPhone (…\(String(marker.udid.suffix(8)))). "
                + "Restore All Data only restores a backup made from this iPhone.")
        }
        let deviceDir = stagingRoot.appendingPathComponent(marker.udid)
        let fm = FileManager.default
        guard fm.fileExists(atPath: deviceDir.appendingPathComponent("Manifest.db").path) else {
            throw GoldenNuggetError(
                "This All Data backup has no Manifest.db — it is incomplete and cannot be restored.")
        }
        guard fm.fileExists(atPath: deviceDir.appendingPathComponent("Info.plist").path) else {
            throw GoldenNuggetError(
                "This All Data backup has no Info.plist — it is incomplete and cannot be restored.")
        }
        let store = ManifestStore(deviceDir: deviceDir)
        let cameraRollPayloads = store.cameraRollFilePayloadCount()
        guard cameraRollPayloads > 0 else {
            throw GoldenNuggetError(
                "This backup carries no CameraRoll file payloads. That is the shape of a "
                + "protective backup, not an All Data backup — it cannot restore your photos "
                + "and videos, so Restore All Data refuses it.")
        }
        return Verification(deviceDir: deviceDir, udid: marker.udid,
                            rowCount: store.rowCount(), cameraRollPayloads: cameraRollPayloads)
    }

    /// Unpack a zip into `stagingRoot`, refusing any entry that
    /// would escape it (same zip-slip rule as the Tendie extractor:
    /// no absolute paths, no `..` components, and the resolved
    /// target must stay under the staging root).
    static func unzip(zipURL: URL, to stagingRoot: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        let root = stagingRoot.standardizedFileURL.path
        let archive = try Archive(url: zipURL, accessMode: .read)
        for entry in archive {
            let relative = entry.path
            guard !relative.hasPrefix("/"),
                  !relative.split(separator: "/").contains("..") else {
                throw GoldenNuggetError(
                    "The backup zip holds an entry that escapes the extraction directory (\(relative)).")
            }
            let target = URL(fileURLWithPath: root + "/" + relative)
            guard target.standardizedFileURL.path.hasPrefix(root) else {
                throw GoldenNuggetError(
                    "Refusing to write \(relative) outside the extraction directory.")
            }
            if entry.type == .directory, fm.fileExists(atPath: target.path) { continue }
            _ = try archive.extract(entry, to: target)
        }
    }
}
