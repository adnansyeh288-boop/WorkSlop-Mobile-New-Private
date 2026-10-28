import Foundation
import Minimuxer

/// Stage 1 for All Data Backup: pull a real mobilebackup2 backup with
/// NO filter.
///
/// This is deliberately a separate run from `ProtectiveBackup.run`,
/// not a flag on it. The protective run hardcodes two things an All
/// Data pull must not inherit: the mid-stream `shouldPreserve` filter
/// (which drains CameraRoll/Media and app containers) and the iOS 27
/// host-manifest seed (`writeSQLiteManifest(ios27: true)`). Sharing
/// that function with a "keep everything" switch would put one
/// boolean between a protective pull and a full-device pull — the
/// exact mix-up the two-menu design exists to prevent.
///
/// What this pull keeps: everything the device sends, including
/// CameraRoll/Media payloads and app containers
/// (`skipAppContainers: false`, `shouldPreserve` always true).
/// What it still does NOT carry, honestly: this backup is
/// UNENCRYPTED, so the keychain is skipped by the device's own
/// backup contract, and Health is encrypted-only — the device does
/// not upload it to an unencrypted backup. App binaries are not in
/// a MobileBackup at all (App Store apps re-download, sideloaded
/// apps do not come back). The UI warning says all of this; this
/// file must not claim "100% of all data".
///
/// The host-manifest seed is version-aware, unlike the protective
/// run's hardcoded iOS 27 seed: `ios27` comes from the resolved
/// device version in the engine (`major == 27`). iOS 26 gets the
/// legacy Status 2.4 / Manifest 9.1 shape and no sqlite
/// placeholder, matching `HostManifests.ensure`'s own fork.
enum AllDataBackup {
    /// Run one unfiltered backup into `<backupRoot>/<udid>/`.
    static func run(
        backupRoot: URL,
        udid: String,
        ios27: Bool,
        onProgress: ((Double) -> Void)? = nil
    ) async throws {
        let minimuxer = Minimuxer.shared()
        AppLog.write("Creating all data backup (unfiltered, iOS 27 seed: \(ios27)) at \(backupRoot.path)…")

        let trace = BackupTrace()
        let beat = Heartbeat()
        let stage = StageTimer("all data backup")
        beat.start("all data backup") {
            trace.livenessLine() + ", " + WireCensus.healthLine()
        }

        do {
            try await ChannelRecovery.retry(
                label: "all data backup",
                attempts: 3,
                diagnostics: { await Diagnostics.report() },
                beforeAttempt: { attempt in
                    if attempt == 1 {
                        let dir = AppPaths.deviceDir(backupRoot: backupRoot, udid: udid)
                        try? FileManager.default.removeItem(at: dir)
                    } else {
                        AppLog.write("keeping the partial baseline from attempt \(attempt - 1) "
                            + "(wiping it would force a full re-upload)")
                    }
                    let dir = AppPaths.deviceDir(backupRoot: backupRoot, udid: udid)
                    try HostManifests.ensure(deviceDir: dir, udid: udid, ios27: ios27, isFullBackup: true)
                    // Root-fix #12 (b): on a retry the kept payload
                    // shards belong to a manifest that already has
                    // rows — rewriting the empty placeholder would
                    // throw that away and force a full re-upload
                    // while the log still claimed incrementality.
                    // A populated manifest means the retry is
                    // genuinely payload-incremental, so keep it.
                    // (Attempt 1 always wipes first, so it never
                    // sees rows; an empty/missing manifest still
                    // gets the placeholder as before.)
                    if let rows = HostManifests.manifestRowCount(deviceDir: dir), rows > 0 {
                        AppLog.write("host manifests ready: keeping device-authored Manifest.db (\(rows) row(s)) — retry is payload-incremental, manifest NOT rewritten")
                    } else {
                        try HostManifests.writeSQLiteManifest(deviceDir: dir, ios27: ios27)
                        AppLog.write("host manifests ready: full backup, Manifest.db written "
                            + "(\((dir.appendingPathComponent("Manifest.db")).path))")
                    }
                }
            ) {
                try await StallGuard.run(
                    label: "all data backup",
                    idleSeconds: 120,
                    idle: { trace.lastActivityAt },
                    wire: { WireCensus.totals() },
                    probe: { await Diagnostics.deviceLivenessProbe() },
                    handshakeSilent: { RustLog.deviceSilentAtHandshake() }
                ) {
                    try await minimuxer.backupBackup(
                        backupRoot: backupRoot.path(percentEncoded: false),
                        sourceIdentifier: udid,
                        skipAppContainers: false,
                        shouldPreserve: { deviceName, file in
                            trace.note(file: file, domain: deviceName, keep: true)
                            return true
                        },
                        onProgress: { overall in
                            if let step = trace.noteProgress(overall) {
                                AppLog.write("backup stream: \(step)% — \(trace.summary())")
                                onProgress?(overall)
                            }
                        },
                        delegateLog: { line in AppLog.write(line) }
                    )
                }
                AppLog.write("backup call returned — device commit done, checking the staging tree…")
                reportStagingLeftovers(backupRoot: backupRoot, udid: udid)
            }
            guard trace.kept > 0 else {
                let cause = trace.total == 0
                    ? "the host keep-filter callback was never called, so the device streamed nothing to judge — the iOS 27 transfer shape is"
                    : "the backup callback reported no files kept"
                AppLog.write("all data backup kept 0 of \(trace.total) file(s) — \(cause)")
                AppLog.write("domains: \(trace.domainSummary())")
                for line in trace.sampleLines() { AppLog.write(line) }
                if trace.total == 0 {
                    AppLog.write("Rust log tail, to see what the device did stream:")
                    AppLog.write(RustLog.excerpt())
                }
                beat.stop()
                stage.done("FAILED — kept 0 files")
                throw GoldenNuggetError("All data backup kept no files: \(cause). "
                    + "Domains: \(trace.domainSummary())")
            }
            AppLog.write("all data backup finished — \(trace.summary())")
            beat.stop()
            stage.done(trace.summary())
        } catch {
            beat.stop()
            stage.done("FAILED — \(trace.summary())")
            AppLog.write("all data backup FAILED — \(trace.summary())")
            for line in trace.sampleLines() { AppLog.write(line) }
            AppLog.write(RustLog.excerpt())
            throw error
        }
    }

    /// What is left in the device's staging tree after the commit step.
    /// Unlike the protective run, nothing here is filtered on purpose,
    /// so a leftover file is a genuine shortfall, not an expected
    /// drained payload — it is logged as a warning, not as routine.
    private static func reportStagingLeftovers(backupRoot: URL, udid: String) {
        let snapshot = AppPaths.deviceDir(backupRoot: backupRoot, udid: udid)
            .appendingPathComponent("Snapshot")
        let fm = FileManager.default
        guard fm.fileExists(atPath: snapshot.path) else {
            AppLog.write("staging: no Snapshot/ tree was left behind — the device drained it")
            return
        }
        var files = 0
        var dirs = 0
        if let walker = fm.enumerator(atPath: snapshot.path) {
            for case let item as String in walker {
                var isDir: ObjCBool = false
                let full = snapshot.appendingPathComponent(item).path
                guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
                if isDir.boolValue { dirs += 1 } else { files += 1 }
            }
        }
        if files == 0 {
            AppLog.write("staging: Snapshot/ still exists but holds no files (\(dirs) empty dirs) — "
                + "every staged payload landed")
        } else {
            AppLog.write("staging: ⚠️ \(files) file(s) left under Snapshot/ (\(dirs) dirs) — staged but "
                + "never committed. Nothing is filtered on an All Data pull, so these are a genuine shortfall.")
        }
    }
}
