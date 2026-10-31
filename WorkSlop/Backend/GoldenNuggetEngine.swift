import Foundation
import Minimuxer
import SwiftUI

/// An error whose message is meant for the operator, not for a stack trace.
struct GoldenNuggetError: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// The apply pipeline, ported from GoldenNugget's own apply pass
// (`device_manager._apply_tweak_pass`) onto this app's restore machinery.
//
// Flow:
//   1. Compile the selection to plists — before the device is touched, so an
//      impossible selection costs nothing.
//   2. Real protective backup via mobilebackup2 — triggers the iOS 27
//      backup-password/trust popup and establishes an authorized session.
//      FactoryInfo {Applications: {}} skips app containers device-side.
//      shouldPreserve drains photos/movies mid-stream.
//   3. Prune Manifest.db to the protective keep-set (drained files still
//      have rows — they must be removed or restore requests them), then inject
//      the compiled tweak plists as rows + payloads.
//   4. Restore via mobilebackup2.
//
// This type is the run orchestrator and the app-facing facade.  The work itself
// lives in `Core/`: `ProtectiveBackup` (stage 2), `BackupInjector` (stage 3),
// `RestoreRunner` (stage 4), with `ChannelRecovery` / `StallGuard` /
// `TransportFailure` handling the retry and silence verdicts, `ManifestStore`
// owning the manifest, `RustLog` + `WireCensus` reading the Rust evidence, and
// `AppLog` being the process-wide log bus.  The facade is kept so the SwiftUI
// layer does not have to know any of that.
class GoldenNuggetEngine {
    static let shared = GoldenNuggetEngine()

    private init() {}

    // MARK: - Logging facade

    /// Route engine log lines into the UI list.
    var onLog: ((String) -> Void)? {
        didSet { AppLog.shared.setUIHandler(onLog) }
    }

    func log(_ msg: String) {
        AppLog.shared.log(msg)
    }

    /// Run `body` under `label`, writing a failure into the log before it escapes.
    ///
    /// Every run entry point throws to a view that turns the error into a status
    /// line, and a status line lives exactly as long as the screen: the file sink
    /// is the only record a failed run leaves once the app is closed. It has to
    /// be written here rather than at the call sites because there are four of
    /// them and a fifth would silently skip it — which is how a posterboard apply
    /// came to end with its last line still on the *fetch* and nothing saying
    /// why.
    private func loggedRun<T>(_ label: String,
                              _ body: () async throws -> T) async throws -> T {
        try InFlightCall.shared.beginRun()
        defer { InFlightCall.shared.endRun() }
        do {
            return try await body()
        } catch let failure as TransportFailure where failure.isCancellation {
            log("\(label) stopped: \(failure.label)")
            throw failure
        } catch {
            log("\(label) failed: \(error.localizedDescription)")
            throw error
        }
    }

    // MARK: - Cancellation facade

    func requestCancel() { CancelFlag.shared.request() }

    // MARK: - Find My confirmation (root-fix #2)

    /// One-shot, per-run confirmation that Find My is OFF, set by the
    /// UI only after the user explicitly confirms it in a dialog.
    /// Find My is NEVER read from lockdown by this app (no code path
    /// reads it — the status is only ever UI text), so this flag is
    /// the confirmation step: `prepareRun` refuses any run that
    /// arrives without it, and consumes it, so one confirmation
    /// authorises exactly one run and cannot silently carry over.
    private var findMyConfirmedForNextRun = false

    /// Called by a UI confirmation dialog, and only from there, after
    /// the user confirms Find My is OFF on the device.
    func confirmFindMyOff() { findMyConfirmedForNextRun = true }

    /// Drops an unused confirmation (e.g. the user cancelled the
    /// import picker after confirming), so it cannot arm a later run.
    func clearFindMyConfirmation() { findMyConfirmedForNextRun = false }

    func clearCancel() { CancelFlag.shared.clear() }

    // MARK: - Paths facade

    static var appLogURL: URL { AppPaths.appLog }
    static var rustLogURL: URL { AppPaths.rustLog }
    static var diagnosticsURL: URL { AppPaths.diagnostics }

    static func rustLogSize() -> UInt64 { RustLog.size() }
    static func appLogSize() -> UInt64 { AppLog.shared.file.size() }
    static func rustLogStatus() -> String { RustLog.status() }

    /// Remember the log offset so the next excerpt covers only THIS run.
    @discardableResult
    func markRustLog() -> UInt64 { RustLog.markStart() }

    // MARK: - Rust logging

    /// Point the Rust logger at `<Documents>/minimuxer.log` at DEBUG level.
    ///
    /// MUST run before `setLogging(true)` / `core.start()`: the Rust side
    /// latches on the first `idevice_init_logger` call for the whole process
    /// (`Once`), and the existing call site installs console=Error / file=OFF.
    /// That is why `minimuxer.log` never existed and a failed mobilebackup2
    /// backup produced no Rust-side evidence.  Safe to call repeatedly — every
    /// call after the first returns -2 without changing anything.
    /// The ONE place that arms Rust logging (root-fix #10, C-17).
    /// The Rust logger latches on the first `idevice_init_logger`
    /// call for the process: whoever calls `core.setLogging(true)`
    /// first without this wins the race and the file log is lost
    /// for the process lifetime. So no call site may call
    /// `core.setLogging(true)` directly — it goes through here,
    /// which arms the file logger first and only then enables
    /// logging. `enableRustFileLogging` stays as the arming half
    /// for the existing bootstrap call path.
    func armRustLoggingAndEnable() {
        _ = enableRustFileLogging()
        Minimuxer.shared().core.setLogging(true)
    }

    @discardableResult
    func enableRustFileLogging() -> Int32 {
        // One line per call was wrong twice over: `.onAppear` fires on every
        // navigation back and `startMinimuxer` calls this again, so a session
        // that never got a tunnel printed the same "rust log → …" line a dozen
        // times — the loudest thing in a log whose real failure was one line
        // lower. The Rust side is process-wide state; the first answer is the
        // only one that describes it.
        if let cached = RustLog.initResult {
            return cached
        }

        do {
            try PairingLogPrivacy.removeLegacyDumps(at: [AppPaths.rustLog, AppPaths.appLog])
        } catch {
            // Keep the sink disabled until its old secrets can be removed.
            log("Could not remove legacy pairing secrets from diagnostic logs: \(error.localizedDescription)")
            return -1
        }
        let path = AppPaths.rustLog.path

        let rc: Int32
        if let gateway = Minimuxer.shared().ideviceGateway {
            rc = gateway.enableRustFileLogging(to: path)
        } else {
            rc = -99
        }
        RustLog.noteInitResult(rc)

        let meaning: String
        switch rc {
        case 0:   meaning = "file sink requested (DEBUG)"
        case -1:  meaning = "file error — path rejected by Rust"
        case -2:  meaning = "already initialized — a previous idevice_init_logger call won, Rust logs stay on console(Error) and never reach the file"
        case -3:  meaning = "invalid path string"
        case -99: meaning = "no ideviceGateway available"
        default:  meaning = "unknown"
        }
        log("rust log → \(path): rc=\(rc) (\(meaning))")

        // rc=0 only means the subscriber was installed; the file itself is
        // created by the first line the Rust side writes, so it is legitimately
        // absent here. What must be true NOW is that the directory exists —
        // a missing parent is the one case where the sink can never come up, and
        // it is invisible afterwards (status reads "size=MISSING" forever).
        if rc == 0 {
            let fm = FileManager.default
            let parent = URL.documents.path
            let parentExists = fm.fileExists(atPath: parent)
            log("rust log dir: \(parent) exists=\(parentExists) "
                + "(file appears with the first Rust line)")
            if !parentExists {
                log("⚠️ the Rust log directory does not exist — no Rust evidence will be "
                    + "written this session. This app is running somewhere its Documents "
                    + "path is not writable.")
            }
        }
        return rc
    }

    // MARK: - Diagnostics

    /// The failure dump; see `Diagnostics.report()`.
    func diagnostics() async -> String {
        await Diagnostics.report()
    }

    // MARK: - Progress facade

    /// Whole-percent progress of the run in flight, or nil when nothing has
    /// reported yet.  The reference's home page prints the same number in its
    /// process-status line (`IOSApplyPage.set_status` parses `NN%` out of the
    /// status text), and a multi-minute restore with no number on it is the one
    /// screen the operator keeps re-reading to guess whether it is alive.
    private(set) var progress: Double?

    /// Route progress into the UI.  Called from the Rust progress callbacks, so
    /// the handler hops to the main actor itself.
    var onProgress: ((Double) -> Void)?

    /// Route the remaining-time estimate into the UI with the same story as
    /// `onProgress`: the feed happens on the Rust callback thread, the handler
    /// hops to the main actor.  Empty string until a stable rate is known — the
    /// desktop's status line shows nothing while `eta.py` is still quiet.
    var onEta: ((String) -> Void)?

    /// The last formatted remaining time (`""` before an estimate exists or
    /// while nothing is running).
    private(set) var etaText: String = ""

    /// The `eta.py` port.  Recreated per run so a new apply starts estimating
    /// from a clean slate even though the engine object is a singleton.
    private var etaEstimator = ProgressEta()

    private func reportProgress(_ percent: Double) {
        let clamped = percent < 0 ? 0 : min(percent, 100)
        progress = clamped
        onProgress?(clamped)
        let estimate = etaEstimator.update(clamped)
        etaText = estimate
        onEta?(estimate)
    }

    private func clearProgress() {
        progress = nil
        etaEstimator.reset()
        etaText = ""
        onProgress?(Double.nan)
        onEta?("")
    }

    // MARK: - File status (backup / restore GB block, 2026-10-31)

    /// One status-block update for the Apply screen. `title` is exactly
    /// "Your iPhone Backup File Status" during a backup phase and
    /// "Your iPhone Restore File Status" during a restore phase; `detail`
    /// carries the GB figure; `finished` flips the bar colour
    /// (in-progress blue, finished green).
    struct FileStatusUpdate {
        var title: String
        var detail: String
        var finished: Bool
    }

    /// Route file-status updates into the UI, same story as `onProgress`:
    /// fired from engine flows, the UI hops to the main actor itself.
    var onFileStatus: ((FileStatusUpdate) -> Void)?

    /// The last file-status update, or nil when no run has reported one.
    private(set) var fileStatus: FileStatusUpdate?

    private func reportFileStatus(title: String, detail: String, finished: Bool) {
        let update = FileStatusUpdate(title: title, detail: detail, finished: finished)
        fileStatus = update
        onFileStatus?(update)
    }

    // MARK: - Run: apply the ported GoldenNugget tweaks

    /// Apply everything this app can deliver: the compiled plist tweaks, the skip-setup
    /// files, and the PosterBoard selection — **one pass, one button**.
    ///
    /// This is GoldenNugget's `device_manager._apply_tweak_pass`, whose file list is
    /// built from every feature at once: its `needs_posterboard` flag decides whether the
    /// store's database has to be fetched first, and the wallpapers then ride the same
    /// restore as the tweaks.  There is no separate apply for wallpapers — this port had
    /// one for a while, a second button running the same four stages over a different
    /// payload set, and it is gone.  What is left of it is the flag.
    ///
    /// The compile runs *before* the device is touched, so an empty or impossible
    /// selection fails without paying for a backup first.  The PosterBoard database is
    /// the one input that has to come off the device; that stage therefore talks to it,
    /// but it is still ahead of the expensive protective pull and of the restore.
    func applyTweaks(
        selection: TweakSelection,
        posterBoard: PosterBoardSelection,
        statusBar: StatusBarSelection,
        deviceVersion: String,
        isIPhone: Bool,
        extraPayloads: [TweakPayload] = []
    ) async throws {
        // `_prepare_rollback_preset` (`main_window_mixins.py:1090`): keep the
        // last successful apply available as a one-click rollback *before* the
        // next apply overwrites it.  Best-effort, like the reference.
        try await loggedRun("apply") {
            GoldenNuggetPresets.prepareRollback()
            try await applyTweaksRun(selection: selection,
                                     posterBoard: posterBoard,
                                     statusBar: statusBar,
                                     deviceVersion: deviceVersion,
                                     isIPhone: isIPhone,
                                     extraPayloads: extraPayloads)
        }
        // `_save_last_applied_preset` (`main_window_mixins.py:1101`): a run
        // that returned is a successful apply — it becomes the rollback source
        // for the next one.  The model string is derived because the engine
        // does not carry a full identity; the snapshot is internal metadata.
        _ = GoldenNuggetPresets.saveLastApplied(selection: selection,
                                                deviceModel: isIPhone ? "iPhone" : "iPad",
                                                iosVersion: deviceVersion)
    }

    private func applyTweaksRun(
        selection: TweakSelection,
        posterBoard: PosterBoardSelection,
        statusBar: StatusBarSelection,
        deviceVersion: String,
        isIPhone: Bool,
        extraPayloads: [TweakPayload] = []
    ) async throws {
        AppLog.shared.memory.reset()
        clearCancel()
        clearProgress()
        let runStage = StageTimer("RUN apply")
        defer { runStage.done() }

        let compiled = TweakCompiler.compile(selection: selection,
                                             deviceVersion: deviceVersion,
                                             isIPhone: isIPhone)

        let tweakPayloads = compiled.payloads

        // The status bar is built here, on the version the page already read, and
        // for the same reason the plist compile is: a payload that cannot be built
        // has to fail before the device is touched.  The page resolves the
        // mechanism from this same number, so the two cannot disagree.
        var statusBarPayloads: [TweakPayload] = []
        if statusBar.isActive {
            let mechanism = StatusBarMechanism.mechanism(for: deviceVersion)
            let built = try statusBar.payload(for: mechanism)
            statusBarPayloads = [TweakPayload(domain: mechanism.domain,
                                              relativePath: mechanism.restorePath,
                                              contents: built.data)]
            // The count, then the parenthetical the reference's summary has: an
            // enabled-but-empty selection still writes a file, and the log has to
            // say so, or a reset reads as a no-op.
            log("Status bar: \(statusBar.overrides.activeCount) override(s)"
                + " \(statusBar.overrides.activeCount == 0 ? "(a reset)" : "") via "
                + "\(mechanism == .classic ? "the classic struct" : "the iOS 27 archive") "
                + "→ \(statusBarPayloads[0].label) (\(built.data.count) B)")
            // Root-fix #13 (a): an accepted partial delivery says
            // so on its own line, before the per-field drops — so a
            // reader of the log can tell an accepted partial from a
            // refused run at a glance. (Without acceptance this
            // point is unreachable: payload() throws first.)
            if !built.dropped.isEmpty, statusBar.acceptPartialDeliveryOn27 {
                log("Status bar: partial delivery ACCEPTED on iOS 27 — the fields below were not delivered")
            }
            for field in built.dropped {
                log("  ⚠️ \(field) has no counterpart in the iOS 27 archive and was not delivered")
            }
        }

        // Upstream's skip-setup block rides the same apply, **ahead of** the
        // tweaks (`device_manager.add_skip_setup`).  Its warnings are logged
        // below: the parts this port cannot reproduce must not read like parity.
        //
        // Always the un-supervised variant.  The `supervised` / `organizationName`
        // arguments used to come off the Supervision page, and the page is gone —
        // it recorded `IsSupervised` without ever writing the
        // `SupervisorHostCertificates` that make the flag mean anything, so a
        // device this app "supervised" sat in a state the reference never
        // produces on purpose.  `SkipSetup` still carries the supervised shape
        // because `scripts/skipsetup-check.swift` checks both, but nothing in the
        // app selects it any more.
        let skipSetup = SkipSetupSettings.shared.skipSetupEnabled
            ? SkipSetup.build(supervised: false, organizationName: "")
            : SkipSetup.Build(payloads: [], warnings: [])

        guard !tweakPayloads.isEmpty || !skipSetup.payloads.isEmpty || posterBoard.isActive
                || statusBar.isActive || !extraPayloads.isEmpty else {
            throw GoldenNuggetError("Nothing to apply: no tweak is enabled (or every enabled one "
                + "was skipped), skip setup is off, the status bar is untouched, and there is "
                + "nothing selected on the PosterBoard page.")
        }
        if !extraPayloads.isEmpty {
            // WorkSlop addition (not upstream): caller-built payloads
            // that ride the same delivery — currently the Icon Themes
            // WebClip files. The machinery below treats them exactly
            // like compiled payloads; nothing about the delivery
            // itself changes.
            log("Extra payloads: \(extraPayloads.count) file(s) from the caller")
            for payload in extraPayloads {
                log("  → \(payload.domain):\(payload.relativePath)")
            }
        }
        log("Tweaks: \(tweakPayloads.count) file(s) from \(compiled.locations.count) plist(s)")
        for location in compiled.locations { log("  → \(location.rawValue)") }
        for item in compiled.skipped { log("  ⚠️ skipped \(item.label): \(item.reason)") }
        if !skipSetup.payloads.isEmpty {
            log("Skip setup: \(skipSetup.payloads.count) file(s) ahead of the tweaks")
            for payload in skipSetup.payloads { log("  → \(payload.label)") }
            for warning in skipSetup.warnings { log("⚠️ \(warning)") }
            // Synthesised backup: no pulled file exists to merge with.
            log(SkipSetup.mergeNote(merged: false))
        }

        let udid = try await prepareRun()
        // Resolved once, here, because two stages need it: the PosterBoard compile (its
        // reset preferences change at 26.4) and the manifest-format fork inside
        // `deliver`.  `resolvedDeviceVersion` carries the reasoning for refusing to
        // guess — a device whose version cannot be read must not be treated as iOS 26.
        let version = try await resolvedDeviceVersion(deviceVersion)
        let major = Int(version.split(separator: ".").first ?? "0") ?? 0
        log("device version for the manifest-format fork: \(version) (major \(major))")
        if !skipSetup.payloads.isEmpty { log(SkipSetup.mergeNote(merged: major >= 27)) }

        // Product rule (user, 2026-10-24; gate retargeted in build 13
        // when the old no-backup method was deleted): on iOS 27 the status
        // bar may only be applied through iOS 27 Partial Restore, never
        // through this Normal run. The Apply page blocks the combination
        // before the run starts; this is the same gate at the run layer,
        // on the run's own resolved version, before any backup or
        // restore work (and before the PosterBoard stage below touches
        // the device). The iOS 27 Partial Restore run does not pass
        // through here. The mechanism itself is unchanged — only the
        // gate's target moved, because deleting the old target without
        // retargeting would have left Status Bar 27 with no apply path
        // at all.
        if major == 27 && statusBar.isActive {
            throw GoldenNuggetError("Status Bar tweaks on iOS 27 can only be applied with "
                + "iOS 27 Partial Restore — this run is the Normal method, so it was stopped "
                + "before any backup or restore work. Switch the method to iOS 27 Partial "
                + "Restore and run again.")
        }

        // PosterBoard, if the page has anything. One mechanism only — the
        // original Nugget method: the store's database first (a wallpaper
        // exists only once it has a row in it), then the wallpapers
        // themselves, delivered through the backup/restore tail below.
        var posterBoardPayloads: [TweakPayload] = []
        if posterBoard.isActive {
            log("PosterBoard: \(posterBoard.describe)")
            var structureVersion = PosterBoard.fallbackStructureVersion
            var database: URL?
            if posterBoard.fullReset || !posterBoard.resetModes.isEmpty {
                // A reset needs no database, so it needs no fetch and no exchange.
                log("PosterBoard: reset only — no database is needed, and none is fetched.")
            } else {
                let fetched = try await PosterBoardBackup.fetch(
                    backupRoot: AppPaths.posterBoardFetchRoot, udid: udid,
                    // The same fork `deliver` is about to take, from the same number.
                    ios27: ManifestFork.isModernManifest(major: major),
                    onProgress: { overall in
                        self.logProgress("posterboard backup progress", overall)
                    },
                    log: { AppLog.write($0) })
                database = fetched.database
                structureVersion = fetched.structureVersion
            }
            posterBoardPayloads = try await PosterBoard.compile(
                selection: posterBoard,
                structureVersion: structureVersion,
                database: database,
                deviceVersion: version,
                workingDirectory: PosterBoard.workDirectory,
                log: { AppLog.write($0) })
            let onDisk = posterBoardPayloads.filter { $0.source != nil }.count
            let total = posterBoardPayloads.reduce(0) { $0 + $1.byteCount }
            log("PosterBoard: \(posterBoardPayloads.count) payload(s), \(onDisk) of them on disk "
                + "(\(ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)))")
        }

        // Skip setup, then the tweaks, then the status bar, then the wallpapers: one
        // array, one pass through the injector, which derives the directory rows from
        // each payload's path.  The order is the reference's — `add_skip_setup`
        // ahead of the tweaks, and `apply_classic_tweak` / `apply_ios27_tweak`
        // before the wallpapers — and it only actually matters for the two
        // skip-setup files, which land in the order they are appended.
        let payloads = skipSetup.payloads + tweakPayloads + statusBarPayloads
            + posterBoardPayloads + extraPayloads

        try await deliver(payloads: payloads, udid: udid, version: version, label: "apply") {
            log("Apply succeeded: the device confirmed it finished.")
            log("Reboot the device so the injected preferences take effect.")
            if posterBoard.fullReset || !posterBoard.resetModes.isEmpty {
                log("The PosterBoard store was cleared. Reboot the device, then add wallpapers "
                    + "from a fresh database fetch — a reset makes the copy fetched before it "
                    + "stale.")
            } else if posterBoard.isActive {
                log("Reboot the device so the PosterBoard store picks the new wallpapers up.")
            }
        }
    }

    // MARK: - Run: iOS 27 Partial Restore (v4 build 13)
    //
    // A PARALLEL entry, not a branch of `applyTweaks` / `deliver`: the
    // Normal run keeps its exact behaviour, and this path shares nothing
    // with the iOS 26 partial-restore construction (the locked v4 rule —
    // the two must not touch). Its synthesis lives in its own file
    // (`IOS27PartialRestore.swift`), a fresh port of GoldenNugget's
    // force-partial-restore method: a legacy MBDB partial backup built
    // from nothing, restored with no protective backup phase. What is
    // shared is what the clone shares too: the payload assembly below
    // (TweakCompiler + SkipSetup + the status-bar mechanism chosen from
    // the device version) and the restore itself, the same `runRestore` /
    // `RestoreRunner` stack — byte-for-byte the proven one. (The Swift
    // options dictionary sets `RestoreShouldReboot: false`,
    // `RestoreSystemFiles: true`, and — since the root-audit fix
    // (branch workslop-v4-root-fixes, fix #1) — `RemoveItemsNotRestored:
    // false`, sent explicitly for EVERY method through the shared
    // `runRestore` stack. The old comment here claimed the key came
    // from a vendored Rust RestoreOptions default; that claim was
    // WRONG for this tree, whose restore path is Swift `IdeviceGateway`
    // with no Rust RestoreOptions object, and omission used to leave
    // the device's own (unproven) default in charge. No method now
    // relies on that default. That false does NOT make this method safe
    // — it is RISKY,
    // it pulls no backup, and the clone calls it a diagnostic switch,
    // not a fix, expected to fail at the restore step on a real
    // iOS 27 device.)
    ///
    /// The wrapper mirrors `applyTweaks` exactly, and that *is* the
    /// Remove-Tweaks / rollback bookkeeping: `prepareRollback()` inside
    /// the `loggedRun` bracket before the run, `saveLastApplied(...)`
    /// after it returns — reached only on success, as in `applyTweaks`.
    /// The remaining record —
    /// `AppliedTweaksStore.recordApply` — is written by the *view* after
    /// any successful engine apply (see `ApplyView`), not by the engine,
    /// so a caller of this entry records an iOS 27 Partial Restore apply
    /// the same way it records a Normal one, with no engine-side
    /// difference.
    func applyIOS27PartialRestore(
        selection: TweakSelection,
        posterBoard: PosterBoardSelection,
        statusBar: StatusBarSelection,
        deviceVersion: String,
        isIPhone: Bool,
        extraPayloads: [TweakPayload] = []
    ) async throws {
        try await loggedRun("apply (iOS 27 partial restore)") {
            GoldenNuggetPresets.prepareRollback()
            try await applyIOS27PartialRestoreRun(selection: selection,
                                                  posterBoard: posterBoard,
                                                  statusBar: statusBar,
                                                  deviceVersion: deviceVersion,
                                                  isIPhone: isIPhone,
                                                  extraPayloads: extraPayloads)
        }
        _ = GoldenNuggetPresets.saveLastApplied(selection: selection,
                                                deviceModel: isIPhone ? "iPhone" : "iPad",
                                                iosVersion: deviceVersion)
    }

    private func applyIOS27PartialRestoreRun(
        selection: TweakSelection,
        posterBoard: PosterBoardSelection,
        statusBar: StatusBarSelection,
        deviceVersion: String,
        isIPhone: Bool,
        extraPayloads: [TweakPayload] = []
    ) async throws {
        AppLog.shared.memory.reset()
        clearCancel()
        clearProgress()
        let runStage = StageTimer("RUN apply (iOS 27 partial restore)")
        defer { runStage.done() }

        log("[iOS27PartialRestore] iOS 27 Partial Restore — a legacy "
            + "MBDB partial backup built from nothing. No protective "
            + "backup will be pulled and no AFC media pull will run in "
            + "this method; both absences are the method, not an "
            + "omission. RISKY: photos/videos can be lost, and the "
            + "iPhone can bootloop or brick. Back up the device fully "
            + "before using this.")

        // Payload assembly: the same steps, in the same order, as
        // `applyTweaksRun` — compile before the device is touched, status
        // bar on the caller's version, skip setup ahead of the tweaks.
        // Duplicated rather than factored out of `applyTweaksRun` so the
        // proven path's code is not touched to share it.
        let compiled = TweakCompiler.compile(selection: selection,
                                             deviceVersion: deviceVersion,
                                             isIPhone: isIPhone)
        let tweakPayloads = compiled.payloads

        var statusBarPayloads: [TweakPayload] = []
        if statusBar.isActive {
            // OPEN QUESTION (clone mapping): the mechanism is chosen
            // from the device version, exactly as the clone does — so
            // on a 27 device this MBDB run carries the iOS 27 archive.
            // Whether a 27 device accepts that archive on top of a
            // legacy MBDB manifest is unproven; the first device test
            // must answer it on a sacrificial device.
            let mechanism = StatusBarMechanism.mechanism(for: deviceVersion)
            let built = try statusBar.payload(for: mechanism)
            statusBarPayloads = [TweakPayload(domain: mechanism.domain,
                                              relativePath: mechanism.restorePath,
                                              contents: built.data)]
            log("Status bar: \(statusBar.overrides.activeCount) override(s)"
                + " \(statusBar.overrides.activeCount == 0 ? "(a reset)" : "") via "
                + "\(mechanism == .classic ? "the classic struct" : "the iOS 27 archive") "
                + "→ \(statusBarPayloads[0].label) (\(built.data.count) B)")
            // Root-fix #13 (a): an accepted partial delivery says
            // so on its own line, before the per-field drops — so a
            // reader of the log can tell an accepted partial from a
            // refused run at a glance. (Without acceptance this
            // point is unreachable: payload() throws first.)
            if !built.dropped.isEmpty, statusBar.acceptPartialDeliveryOn27 {
                log("Status bar: partial delivery ACCEPTED on iOS 27 — the fields below were not delivered")
            }
            for field in built.dropped {
                log("  ⚠️ \(field) has no counterpart in the iOS 27 archive and was not delivered")
            }
        }

        let skipSetup = SkipSetupSettings.shared.skipSetupEnabled
            ? SkipSetup.build(supervised: false, organizationName: "")
            : SkipSetup.Build(payloads: [], warnings: [])

        // PosterBoard never rides iOS 27 Partial Restore: it is
        // Normal-method only, and its own Apply on the PosterBoard
        // page is the only entry that carries it. Refused here, before
        // any device work at all, rather than silently dropping the
        // wallpapers. General Apply no longer builds a PosterBoard
        // selection at all, so this gate is defence in depth for any
        // future caller that passes one in. (Deliberate divergence
        // from the clone, which lets PosterBoard ride its forced
        // branch — behaviour there is unproven on a 27 device.)
        if posterBoard.isActive {
            throw GoldenNuggetError("PosterBoard does not run through "
                + "iOS 27 Partial Restore — use the PosterBoard page's own "
                + "Apply, which runs the Normal backup/restore method.")
        }

        guard !tweakPayloads.isEmpty || !skipSetup.payloads.isEmpty
                || statusBar.isActive || !extraPayloads.isEmpty else {
            throw GoldenNuggetError("Nothing to apply: no tweak is enabled (or every enabled one "
                + "was skipped), skip setup is off, the status bar is untouched, and there is "
                + "nothing selected on the PosterBoard page.")
        }
        if !extraPayloads.isEmpty {
            log("Extra payloads: \(extraPayloads.count) file(s) from the caller")
            for payload in extraPayloads {
                log("  → \(payload.domain):\(payload.relativePath)")
            }
        }
        log("Tweaks: \(tweakPayloads.count) file(s) from \(compiled.locations.count) plist(s)")
        for location in compiled.locations { log("  → \(location.rawValue)") }
        for item in compiled.skipped { log("  ⚠️ skipped \(item.label): \(item.reason)") }
        if !skipSetup.payloads.isEmpty {
            log("Skip setup: \(skipSetup.payloads.count) file(s) ahead of the tweaks")
            for payload in skipSetup.payloads { log("  → \(payload.label)") }
            for warning in skipSetup.warnings { log("⚠️ \(warning)") }
        }

        // The domain ban gate: before synthesis AND before `prepareRun`,
        // so a refused payload costs no device work at all.
        let payloads = skipSetup.payloads + tweakPayloads + statusBarPayloads
            + extraPayloads
        try IOS27PartialRestore.validate(payloads)

        let udid = try await prepareRun()
        let version = try await resolvedDeviceVersion(deviceVersion)
        let major = Int(version.split(separator: ".").first ?? "0") ?? 0
        log("device version for the iOS 27 Partial Restore gate: \(version) (major \(major))")

        // The same branch-integrity re-read `deliver` performs: this
        // run's == 27 gate below rests on the read just resolved, and a
        // wrong read in the dangerous direction (a 26 device read as 27)
        // would hand it a construction its restore cannot take. The
        // re-read goes through the same path (`DeviceIdentity.read()`),
        // and a disagreement — or an unreadable re-read — stops the run
        // before any synthesis or restore.
        let branchReread = await DeviceIdentity.read()
        let branchRereadMajor = Int(branchReread.version.split(separator: ".").first ?? "0") ?? 0
        log("[BRANCH] initial read: \(version) (major \(major)); "
            + "iOS 27 Partial Restore re-read: \(branchReread.version.isEmpty ? "unreadable" : branchReread.version) "
            + "(major \(branchRereadMajor)); fork: iOS 27 partial restore")
        guard !branchReread.version.isEmpty, branchRereadMajor == major else {
            throw GoldenNuggetError(
                "Device version read changed during setup (was \(version), now "
                + "\(branchReread.version.isEmpty ? "unreadable" : branchReread.version)) "
                + "— run stopped before any backup or restore. Reconnect the tunnel and retry.")
        }

        // The construction is 27-gated by the method's own contract
        // (the clone's switch itself gates nothing — this gate is the
        // deliberate addition that makes the method's name true), so
        // the gate is exact, not >=.
        guard major == 27 else {
            throw GoldenNuggetError("iOS 27 Partial Restore is iOS 27 only — "
                + "this device reports iOS \(version).")
        }

        // No `protectiveBackup()` call and no AFC media pull exist on
        // this path — the synthesis replaces both. No import variant
        // exists either: this method never merges a backup package.
        let backupRoot = try await IOS27PartialRestore.makeBackup(
            udid: udid,
            payloads: payloads,
            log: { AppLog.write($0) })

        // Root-fix #3 disclosure (Partial-27 path): this backup is
        // synthesised from nothing — there is no current device file
        // to merge with — so every payload is a whole-file
        // replacement. Keys the device had in a replaced file that
        // this run did not stage are NOT preserved on this path.
        log("Partial Restore disclosure: synthesised backup, whole-file payloads only — no merge with current device files is possible on this path.")
        try await runRestore(backupRoot: backupRoot, udid: udid,
                             label: "apply (iOS 27 partial restore)",
                             removeItemsNotRestored: false) {
            log("Apply succeeded (iOS 27 Partial Restore): the device confirmed it finished.")
            log("Reboot the device so the injected preferences take effect.")
            // No PosterBoard tail here: the gate above guarantees no PB
            // selection reaches this path. The restore sent
            // shouldReboot: false, so this reboot is manual.
        }
    }

    // MARK: - Run: Get Backup File (v4 Option 4)
    //
    // A standalone action, not an apply: pull the device-authored backup
    // once, keep it as a package under `BackupExportStore.root`, and hand
    // the package back. The package is a user-kept safety copy: no
    // apply method in this build consumes it (the import variant that
    // used to was deleted with the old no-backup method in build 13).

    /// Pull a device-authored backup package the user can keep as a
    /// safety copy outside any restore.
    ///
    /// No version gate: this works on iOS 26 and 27. `deviceVersion` (the
    /// caller's read) is resolved through `resolvedDeviceVersion` — an
    /// unreadable version stops the run (the refuse-to-guess rule every
    /// format fork in this app follows) — but the resolved major only
    /// chooses `ProtectiveBackup.run`'s host seed (`ios27:`), so a 26
    /// device is seeded with its own Status 2.4 / Manifest 9.1 shape and
    /// no sqlite placeholder, instead of the iOS 27 seed every
    /// pre-existing caller of `run()` used. No second pull path is
    /// invented here for one family. Still unproven until a beta tester
    /// runs it: the pull machinery itself on a 26 device through this
    /// code path (the codebase's own iOS 26 paths never call `run()`).
    ///
    /// What the package carries — precisely, from the pull's own filter
    /// (`ProtectiveBackup.isProtectiveFile`, the mid-stream `shouldPreserve`
    /// that decides which offered payloads are ever written to disk):
    ///
    ///   * the backup metadata files (`Info.plist`, `Manifest.plist`,
    ///     `Manifest.db`, `Status.plist`) — with `Manifest.db` being the
    ///     device's own uploaded database (it replaces the host's
    ///     placeholder during the pull);
    ///   * `SystemPreferencesDomain` and `MessagesDomain` whole (the iOS 27
    ///     raw-tree message data, `Library/Messages` / `Library/SMS` /
    ///     `Library/MessagesMetaData`, is the same set in tree form);
    ///   * `HomeDomain` under the listed prefixes only: `Library/Accounts`,
    ///     `Library/ConfigurationProfiles`, `Library/Preferences`,
    ///     `Library/SpringBoard`, `Library/ControlCenter`,
    ///     `Library/Shortcuts`, `Library/WebClips`, `Library/WebApp`,
    ///     `Library/WebKit/WebsiteData`, `Library/AddressBook`.
    ///
    /// The package is the pull's raw product — **no prune runs on it** —
    /// so its `Manifest.db` also *lists* rows the filter drained (their
    /// payloads are missing or 0-byte placeholders; `CameraRollDomain` is
    /// the standing example: the manifest-coordinate keep-set
    /// `isProtectiveEntry`/`keepsRow` names it, while the mid-stream filter
    /// never preserves a media payload, as `ProtectiveBackup`'s own comment
    /// records). Listed is not carried — any future consumer of a package
    /// must tell the two apart before restoring from it.
    ///
    /// What it does **not** carry: photos, videos and app containers — the
    /// filter drains them mid-stream — and the AFC media store, which is a
    /// separate mechanism (`AfcMediaBackup`) and not part of the package.
    ///
    /// No presets bookkeeping: nothing was applied, so there is no rollback
    /// record to prepare and no last-applied snapshot to save.
    func getBackupFile(deviceVersion: String) async throws -> URL {
        try await loggedRun("get backup file") {
            try await getBackupFileRun(deviceVersion: deviceVersion)
        }
    }

    private func getBackupFileRun(deviceVersion: String) async throws -> URL {
        AppLog.shared.memory.reset()
        clearCancel()
        clearProgress()
        let runStage = StageTimer("RUN get backup file")
        defer { runStage.done() }

        log("Get Backup File: pulling a device-authored backup package to keep "
            + "(reported device version: \(deviceVersion.isEmpty ? "not read by the caller" : deviceVersion) "
            + "— not gated on: this pull runs on iOS 26 and 27)")

        let udid = try await prepareRun()
        // The host seed must match the device's own manifest format, so the
        // version IS resolved (and an unreadable version stops the run, the
        // same refuse-to-guess rule as every other format fork) — it only
        // chooses the seed, it never gates whether the pull may run.
        let version = try await resolvedDeviceVersion(deviceVersion)
        let seedIOS27 = ManifestFork.isModernManifest(major: ManifestFork.major(of: version))
        log("Get Backup File: seeding host manifests as \(seedIOS27 ? "iOS 27" : "iOS 26") format "
            + "(device version \(version))")

        let root = BackupExportStore.root
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        // Root-fix #8: stale staging from interrupted runs is swept
        // before this run stages anything, so it can never leak
        // into the new package.
        let staleGBF = BackupExportStore.clearStaleStaging(under: root)
        if staleGBF > 0 {
            log("Get Backup File: cleared \(staleGBF) stale staging directorie(s) from interrupted runs.")
        }
        // Stage under the export root (dot-prefixed, so `packageURLs` never
        // lists it) and move the finished device directory into place: a
        // failed or interrupted pull must leave no partial package behind.
        let stagingRoot = root.appendingPathComponent(".staging-\(UUID().uuidString)",
                                                      conformingTo: .data)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        do {
            try await ProtectiveBackup.run(backupRoot: stagingRoot, udid: udid, ios27: seedIOS27) { overall in
                self.logProgress("backup progress", overall)
            }
            log("Protective backup pull complete — packaging it for export.")
            clearProgress()

            let pulledDir = AppPaths.deviceDir(backupRoot: stagingRoot, udid: udid)
            guard fm.fileExists(atPath: pulledDir.appendingPathComponent("Manifest.db").path) else {
                throw GoldenNuggetError(
                    "The pull finished but left no Manifest.db in the backup it "
                    + "produced, so there is no device-authored package to keep. "
                    + "Nothing was exported.")
            }

            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            var packageName = "\(formatter.string(from: Date()))-\(String(udid.prefix(8)))"
            var package = root.appendingPathComponent(packageName, conformingTo: .data)
            var suffix = 2
            while fm.fileExists(atPath: package.path) {
                packageName = "\(formatter.string(from: Date()))-\(String(udid.prefix(8)))-\(suffix)"
                package = root.appendingPathComponent(packageName, conformingTo: .data)
                suffix += 1
            }
            try fm.moveItem(at: pulledDir, to: package)
            try? fm.removeItem(at: stagingRoot)

            // Root-fix #8 export gate: a finished package must
            // carry manifest rows AND rows whose payloads are on
            // disk. The pull's own `trace.kept > 0` is not enough —
            // a package that kept rows but lost every payload (or
            // an empty manifest) must not be presented as a kept
            // backup. On failure the moved package is removed, so
            // no useless package survives.
            let store = ManifestStore(deviceDir: package)
            let rows = store.rowCount()
            let payloadRows = store.filePayloadRowCount()
            if rows == 0 || payloadRows == 0 {
                try? fm.removeItem(at: package)
                throw GoldenNuggetError(
                    "The pull finished but the package it produced carries "
                    + "\(rows) manifest row(s) and \(payloadRows) row(s) with a payload on disk — "
                    + "that is not a usable backup, so nothing was exported.")
            }
            let size = BackupExportStore.size(of: package)
            log("Backup package exported: \(package.path)")
            log("package: \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)), "
                + "\(rows) manifest row(s) — the device-authored protective set "
                + "(SystemPreferencesDomain, MessagesDomain, and the HomeDomain "
                + "preference/SpringBoard/accounts subtrees the backup filter "
                + "preserves). Photos, videos and app containers are NOT in it: "
                + "the filter drains them, and the AFC media store is a separate "
                + "mechanism that is not part of the package. Status.plist / "
                + "Manifest.plist / Info.plist are the ones the pull left in the "
                + "device directory, and Manifest.db is the device's own.")
            return package
        } catch {
            // Leave no partial package: the staging tree goes, the original
            // error stands.
            try? fm.removeItem(at: stagingRoot)
            throw error
        }
    }

    // MARK: - Run: All Data Backup / Restore All Data (v4, new menus)
    //
    // Two standalone actions, not applies: they stage nothing, record
    // no applied tweaks and never show the restart sheet.
    //
    // All Data Backup pulls an UNFILTERED backup (see
    // `AllDataBackup.run`) into its own store
    // (`AllDataPackage.root`, `<Documents>/AllDataBackups/`), prunes
    // it with the payload-only prune (`ManifestStore
    // .prunePayloadLessOnly`, never the protective prune), and
    // wraps it as `ALLDATA-YYYYMMDD-HHmmss-<udid8>/` holding the
    // type marker plus the `<udid>/` device directory. The wrapper
    // is what gets zipped by the view (via `BackupExportZip`) and
    // offered in Files. The protective Get Backup File path is not
    // touched by any of this: different store, different filter,
    // different prune, different package shape.
    //
    // Restore All Data unzips a picked zip to staging, VERIFIES it
    // (`AllDataPackage.verifyStagedPackage`) and only then restores
    // it through the existing `runRestore`, with
    // `RemoveItemsNotRestored` sent explicitly as false. A zip
    // without the marker, from another iPhone, or without a
    // CameraRoll payload is rejected before any restore is
    // attempted. Neither action is device-proven: the first real
    // run is the proof, and the UI warnings say so.

    /// Pull an unfiltered All Data backup package and return the
    /// wrapper directory in the All Data store.
    ///
    /// No version gate (works on iOS 26 and 27, like Get Backup
    /// File), but the manifest seed IS version-aware: the resolved
    /// major chooses `ios27` for the host seed, and an unreadable
    /// version stops the run rather than guessing.
    /// Returns the package plus, when pruning dropped rows, the
    /// partial-package note the result must show (root-fix #12 (c)):
    /// a package that lost payload-less rows is partial state, and
    /// that belongs in the result, not only in the log.
    func allDataBackup(deviceVersion: String) async throws -> (package: URL, pruneNote: String?) {
        try await loggedRun("all data backup") {
            try await allDataBackupRun(deviceVersion: deviceVersion)
        }
    }

    private func allDataBackupRun(deviceVersion: String) async throws -> (package: URL, pruneNote: String?) {
        AppLog.shared.memory.reset()
        clearCancel()
        clearProgress()
        let runStage = StageTimer("RUN all data backup")
        defer { runStage.done() }

        log("All Data Backup: pulling an unfiltered device backup to keep "
            + "(reported device version: \(deviceVersion.isEmpty ? "not read by the caller" : deviceVersion)). "
            + "This can be tens of gigabytes, takes a long time, and is exposed to the device free-space gate. "
            + "It is UNENCRYPTED: the keychain is skipped and Health (encrypted-only) is excluded. "
            + "Nothing on the phone is changed by this action.")

        let udid = try await prepareRun()
        let version = try await resolvedDeviceVersion(deviceVersion)
        guard let major = version.split(separator: ".").first.flatMap({ Int(String($0)) }) else {
            throw GoldenNuggetError(
                "Could not read this device's iOS major version from \"\(version)\", which All Data Backup "
                + "needs to choose a manifest format. Unlock the device, confirm the tunnel is up, then run again.")
        }
        let ios27 = ManifestFork.isModernManifest(major: major)
        log("All Data Backup: pulling with an unfiltered backup (iOS 27 manifest seed: \(ios27); device version \(version))")

        let root = AllDataPackage.root
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        // Root-fix #8: same stale-staging sweep as Get Backup File.
        let staleAllData = BackupExportStore.clearStaleStaging(under: root)
        if staleAllData > 0 {
            log("All Data Backup: cleared \(staleAllData) stale staging directorie(s) from interrupted runs.")
        }
        // Stage under the All Data root (dot-prefixed, so it is never
        // mistaken for a finished package) and move the finished
        // device directory into its wrapper only when complete: a
        // failed or interrupted pull must leave no partial package
        // behind.
        let stagingRoot = root.appendingPathComponent(".staging-\(UUID().uuidString)",
                                                      conformingTo: .data)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        do {
            try await AllDataBackup.run(backupRoot: stagingRoot, udid: udid, ios27: ios27) { overall in
                self.logProgress("backup progress", overall)
                // GB block: bytes actually landed on disk in the pull so far.
                // Sampled only on the forwarded 5 % steps, never per file.
                let landed = BackupByteMeter.bytesUnder(AppPaths.deviceDir(backupRoot: stagingRoot, udid: udid))
                self.reportFileStatus(title: "Your iPhone Backup File Status",
                                      detail: "\(BackupByteMeter.format(landed)) saved so far",
                                      finished: false)
            }
            log("All data backup pull complete — pruning and packaging it for export.")
            clearProgress()

            let pulledDir = AppPaths.deviceDir(backupRoot: stagingRoot, udid: udid)
            guard fm.fileExists(atPath: pulledDir.appendingPathComponent("Manifest.db").path) else {
                throw GoldenNuggetError(
                    "The pull finished but left no Manifest.db in the backup it "
                    + "produced, so there is no device-authored package to keep. "
                    + "Nothing was exported.")
            }

            // Payload-only prune: drop file rows whose payload never
            // landed (MBErrorDomain/205 otherwise), keep everything
            // else — including every CameraRoll/Media row whose
            // payload IS on disk. The protective prune must never
            // run here: it would delete exactly those rows.
            var pruneNote: String?
            if let report = ManifestStore(deviceDir: pulledDir).prunePayloadLessOnly() {
                log("All Data prune: \(report.kept) of \(report.rows) row(s) kept, "
                    + "\(report.missingPayloads) payload-less file row(s) dropped.")
                if report.missingPayloads > 0 {
                    pruneNote = String(format: NSLocalizedString("Partial package: %lld payload-less file row(s) were dropped during pruning (%lld of %lld rows kept). Files whose payloads never landed are not in this backup.", comment: ""), report.missingPayloads, report.kept, report.rows)
                }
            }

            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            var packageName = "ALLDATA-\(formatter.string(from: Date()))-\(String(udid.prefix(8)))"
            var wrapper = root.appendingPathComponent(packageName, conformingTo: .data)
            var suffix = 2
            while fm.fileExists(atPath: wrapper.path) {
                packageName = "ALLDATA-\(formatter.string(from: Date()))-\(String(udid.prefix(8)))-\(suffix)"
                wrapper = root.appendingPathComponent(packageName, conformingTo: .data)
                suffix += 1
            }
            try fm.createDirectory(at: wrapper, withIntermediateDirectories: true)
            try fm.moveItem(at: pulledDir, to: wrapper.appendingPathComponent(udid))
            try AllDataPackage.writeMarker(into: wrapper, udid: udid)
            // Root-fix #12 (c): verify staging cleanup before
            // reporting success. A leftover staging dir used to
            // vanish silently into the next run's sweep; now the
            // removal is checked, falls back to Trash, and if both
            // fail the leftover path is named in the log BEFORE
            // the package is returned — so success never hides it.
            // The verified package is still returned: failing a
            // multi-gigabyte verified pull over a staging dir the
            // next run sweeps would destroy the backup for no
            // safety gain.
            try? fm.removeItem(at: stagingRoot)
            if fm.fileExists(atPath: stagingRoot.path) {
                try? fm.trashItem(at: stagingRoot, resultingItemURL: nil)
            }
            if fm.fileExists(atPath: stagingRoot.path) {
                log("All Data staging cleanup FAILED: leftover staging directory remains at \(stagingRoot.path) — the package above is complete and verified, but this leftover will be cleared by the next run's stale-staging sweep.")
            }

            // Root-fix #8 backup gate: the restore already refused
            // a 0-payload package — the backup must refuse to
            // PRESENT one. A pull that kept no CameraRoll payload is
            // not an All Data backup, however long it took, so the
            // wrapper is removed and the run fails instead of
            // handing the user a package Restore will reject.
            let store = ManifestStore(deviceDir: wrapper.appendingPathComponent(udid))
            let rows = store.rowCount()
            let cameraRollPayloads = store.cameraRollFilePayloadCount()
            if cameraRollPayloads == 0 {
                try? fm.removeItem(at: wrapper)
                throw GoldenNuggetError(
                    "All Data Backup kept no CameraRoll file payloads (\(rows) manifest row(s)). "
                    + "That is not an All Data backup, so nothing was kept — check that the phone "
                    + "actually has photos and videos, then run again.")
            }
            let size = BackupExportStore.size(of: wrapper)
            log("All Data package exported: \(wrapper.path)")
            log("package: \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)), "
                + "\(rows) manifest row(s), \(cameraRollPayloads) CameraRoll file payload(s). "
                + "The wrapper holds the All Data marker plus the <udid>/ device directory; "
                + "zipping it (see the view) keeps that shape, so Restore All Data can verify it.")
            // GB block, finished: the pull is done and the package is kept.
            self.reportFileStatus(title: "Your iPhone Backup File Status",
                                  detail: "\(BackupByteMeter.format(size)) saved",
                                  finished: true)
            return (wrapper, pruneNote)
        } catch {
            try? fm.removeItem(at: stagingRoot)
            throw error
        }
    }

    /// Restore a picked All Data backup zip. The zip is unzipped to
    /// staging, verified, and only then restored — with
    /// `RemoveItemsNotRestored` explicitly false, so files created
    /// after the backup are NOT deleted by this restore. Restoring
    /// All Data replaces the Photos subtree with the backup's
    /// Photos (firmware `Domains.plist`: CameraRollDomain is a
    /// remove-on-restore domain), which is the point of the menu
    /// and must be understood before running it.
    func restoreAllData(zipURL: URL) async throws {
        try await loggedRun("restore all data") {
            try await restoreAllDataRun(zipURL: zipURL)
        }
    }

    private func restoreAllDataRun(zipURL: URL) async throws {
        AppLog.shared.memory.reset()
        clearCancel()
        clearProgress()
        let runStage = StageTimer("RUN restore all data")
        defer { runStage.done() }

        log("Restore All Data: verifying the picked zip before any restore is attempted. "
            + "Find My must be OFF and the VPN tunnel must be up, like a normal apply. "
            + "Do not interrupt the restore once it starts.")

        // The tunnel/pairing gate comes first, like every other
        // run: unzipping tens of gigabytes before knowing the
        // device can be reached wastes the whole wait.
        let udid = try await prepareRun()

        let fm = FileManager.default
        let stagingRoot = AppPaths.allDataRestoreStaging
            .appendingPathComponent(UUID().uuidString, conformingTo: .data)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        // Staging is scratch, not a kept package: it goes on exit,
        // success or failure. The zip in Files is the kept copy.
        defer { try? fm.removeItem(at: stagingRoot) }

        try AllDataPackage.unzip(zipURL: zipURL, to: stagingRoot)
        log("Restore All Data: zip unpacked to staging — verifying it now.")
        let verification = try AllDataPackage.verifyStagedPackage(stagingRoot: stagingRoot, currentUDID: udid)
        // Root-fix #8: staging leftovers are carried to the restore
        // decision line, not left as a silent warning. They are not
        // the package being restored (that one was just verified),
        // but their presence means an earlier backup run did not
        // finish — worth knowing before a restore starts.
        let leftoverStaging = BackupExportStore.staleStagingURLs(under: AllDataPackage.root).count
        if leftoverStaging > 0 {
            log("Restore All Data: \(leftoverStaging) stale staging directorie(s) from interrupted backup runs are still under AllDataBackups — they are not the package being restored, which was verified above.")
        }
        log("Restore All Data: verified — All Data backup from this iPhone, "
            + "\(verification.rowCount) manifest row(s), "
            + "\(verification.cameraRollPayloads) CameraRoll file payload(s). "
            + "Restoring with RemoveItemsNotRestored=false (explicit): files created after this backup are NOT deleted.")

        try await runRestore(backupRoot: stagingRoot, udid: udid, label: "restore all data",
                             removeItemsNotRestored: false) {
            self.log("Restore All Data complete — the device confirmed the restore. Restart the iPhone manually.")
        }
        log("Restore All Data staging removed.")
    }

    /// Fetch only the device's PosterBoard database, without applying anything.
    ///
    /// There is deliberately no UI button for this (coordinator ruling D6):
    /// a PosterBoard apply fetches its own database in-run, and a copy
    /// fetched before a reset is stale, so a fetched copy must never be an
    /// apply input. The reference has the same standalone fetch (its "Fetch
    /// Database File" wizard in `pb_dialog.py`) for the same reason: the fetch
    /// is the one stage of a wallpaper apply that can fail on its own terms —
    /// the device decides whether it will upload the container. The result is
    /// cached at `PosterBoardBackup.cachedDatabase(udid:)`, and an apply reuses
    /// nothing: it fetches its own.
    func fetchPosterBoardDatabase() async throws {
        try await loggedRun("posterboard database fetch") {
            try await fetchPosterBoardDatabaseRun()
        }
    }

    private func fetchPosterBoardDatabaseRun() async throws {
        AppLog.shared.memory.reset()
        clearCancel()
        clearProgress()
        let stage = StageTimer("RUN posterboard database fetch")
        defer { stage.done() }

        let udid = try await prepareRun()
        _ = try await PosterBoardBackup.fetch(
            backupRoot: AppPaths.posterBoardFetchRoot, udid: udid,
            onProgress: { overall in self.logProgress("posterboard backup progress", overall) },
            log: { AppLog.write($0) })
        log("PosterBoard database fetched and validated.")
    }

    // MARK: - Run: PosterBoard only (its own Apply / Remove menus)

    /// Apply or reset PosterBoard — and nothing else — through the one
    /// remaining mechanism, the original Nugget backup/restore method.
    ///
    /// This is deliberately NOT `applyTweaksRun` with empty selections
    /// (coordinator ruling D7): that run would drag skip-setup payloads
    /// and the status-bar iOS 27 gate along with a "PosterBoard-only" run.
    /// What this run does carry, verbatim from the Normal run's PosterBoard
    /// stage, is: the reset-no-database shortcut, the in-run device
    /// database fetch for tendies, `PosterBoard.compile` (so the
    /// compile-order rule — reset beats tendies, never mixed — and the
    /// 5-file / 10-descriptor caps enforced by the caller hold), and the
    /// shared `deliver()` tail. `deliver()` is the same tail a bundled
    /// run used, so the iOS 26 MBDB / iOS 27 protective-backup fork, the
    /// prune-and-inject step (including its `posterBoardSnapshot: nil`
    /// default — no live caller passes a snapshot, bundled runs included),
    /// and the restore are byte-for-byte the bundled path's.
    ///
    /// What this run does NOT do, on purpose: it never touches
    /// `GoldenNuggetPresets` (a PB-only run must not overwrite the general
    /// rollback preset with an empty selection), never records into
    /// `AppliedTweaksStore` (PB ids are excluded there by design — the
    /// caller does not record either), and never enters iOS 27 Partial
    /// Restore either (PB is Normal-method only).
    func applyPosterBoardOnly(_ selection: PosterBoardSelection,
                              deviceVersion: String) async throws {
        try await loggedRun("posterboard apply") {
            try await applyPosterBoardOnlyRun(selection, deviceVersion: deviceVersion)
        }
    }

    private func applyPosterBoardOnlyRun(_ selection: PosterBoardSelection,
                                         deviceVersion: String) async throws {
        AppLog.shared.memory.reset()
        clearCancel()
        clearProgress()
        let stage = StageTimer("RUN posterboard apply")
        defer { stage.done() }

        guard selection.isActive else {
            throw GoldenNuggetError("Nothing selected on the PosterBoard page: "
                + "stage Tendies wallpapers or a PosterBoard reset first.")
        }

        let udid = try await prepareRun()
        let version = try await resolvedDeviceVersion(deviceVersion)
        let major = Int(version.split(separator: ".").first ?? "0") ?? 0
        log("device version for the manifest-format fork: \(version) (major \(major))")

        log("PosterBoard: \(selection.describe)")
        var structureVersion = PosterBoard.fallbackStructureVersion
        var database: URL?
        if selection.fullReset || !selection.resetModes.isEmpty {
            // A reset needs no database, so it needs no fetch and no exchange.
            log("PosterBoard: reset only — no database is needed, and none is fetched.")
        } else {
            let fetched = try await PosterBoardBackup.fetch(
                backupRoot: AppPaths.posterBoardFetchRoot, udid: udid,
                // The same fork `deliver` is about to take, from the same number.
                ios27: ManifestFork.isModernManifest(major: major),
                onProgress: { overall in
                    self.logProgress("posterboard backup progress", overall)
                },
                log: { AppLog.write($0) })
            database = fetched.database
            structureVersion = fetched.structureVersion
        }
        let payloads = try await PosterBoard.compile(
            selection: selection,
            structureVersion: structureVersion,
            database: database,
            deviceVersion: version,
            workingDirectory: PosterBoard.workDirectory,
            log: { AppLog.write($0) })
        let onDisk = payloads.filter { $0.source != nil }.count
        let total = payloads.reduce(0) { $0 + $1.byteCount }
        log("PosterBoard: \(payloads.count) payload(s), \(onDisk) of them on disk "
            + "(\(ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)))")
        guard !payloads.isEmpty else {
            throw GoldenNuggetError("PosterBoard compiled to nothing — no payload was "
                + "produced for this selection, so no backup or restore was run.")
        }

        try await deliver(payloads: payloads, udid: udid, version: version,
                          label: "posterboard apply") {
            log("PosterBoard apply succeeded: the device confirmed it finished.")
            if selection.fullReset || !selection.resetModes.isEmpty {
                log("The PosterBoard store was cleared. Reboot the device, then add wallpapers "
                    + "from a fresh database fetch — a reset makes the copy fetched before it "
                    + "stale.")
            } else {
                log("Reboot the device so the PosterBoard store picks the new wallpapers up.")
            }
        }
    }

    // MARK: - The shared delivery tail
    //
    // Both applies end in the same four stages, and the order is load-bearing:
    // the manifest-format fork decides whether there is anything to prune, the
    // pull is what authorizes the session, the prune must precede the injection,
    // and the restore is what delivers any of it.

    /// One payload set through stages 1–4.  `udid` and `version` come from the caller:
    /// the PosterBoard stage talks to the device (and needs the version) before this
    /// runs, so resolving them again here would be a second answer to a settled question.
    private func deliver(
        payloads: [TweakPayload],
        udid: String,
        version: String,
        label: String,
        onSuccess: () -> Void
    ) async throws {
        // The two versions take opposite paths, and the split is the
        // reference's one-line fork (`backup.py:113`) widened to the whole run:
        // iOS 26 speaks legacy MBDB and can have a backup built for it from
        // nothing, iOS 27+ speaks the modern sqlite Manifest.db and must keep
        // the device's own state. Comparing "26.0" against "27.0" lexically
        // would put 26.9 on the wrong side, so compare the major component.
        //
        // The reported version IS the last word on which branch runs:
        // a modern manifest (27+) takes the protective branch, anything
        // below the legacy branch. (The legacy dev switch that used to
        // bend this fork was deleted with the old no-backup method in
        // build 13.) Read once, here, and both decisions below quote
        // the same snapshot.
        let dev = DevSettings.effective

        // Branch-integrity guard (2026-10-24, shared since root-fix
        // #6): the fork below rests on the one version read the
        // caller resolved, and a reporter on iOS 26.7.1 was wrongly
        // sent down the iOS 27 protective path by a single wrong
        // read. `ManifestFork.checkBranchIntegrity` re-reads through
        // the same path `resolvedDeviceVersion` uses
        // (`DeviceIdentity.read()`, lockdown ProductVersion)
        // immediately before the fork is computed, and stops the run
        // BEFORE any backup or restore work when the two reads
        // disagree on the major component. When they agree nothing
        // changes: same fork, same lines after this one. The same
        // helper guards protective Remove and page reset — there is
        // no third copy.
        let (major, branchLine) = try await ManifestFork.checkBranchIntegrity(resolvedVersion: version)
        log(branchLine)

        let ios27 = ManifestFork.isModernManifest(major: major)
        let hasEligibility = payloads.contains { $0.domain == "SysContainerDomain-com.apple.eligibilityd" }
        if hasEligibility && !ios27 {
            throw GoldenNuggetError("Siri AI overrides require an unencrypted protective backup, which only the iOS 27 path pulls — this device is on iOS \(version), so this run cannot carry them.")
        }
        // Reported before the fork, because this number *is* the fork: the
        // branch lines below say where the run went, this says why.
        log("device version for the manifest-format fork: \(version) (major \(major))")

        // iOS 26: a Partial Restore, built rather than pulled -- an empty device
        // directory, the host-side manifests, then this run's rows. Nothing was
        // pulled, so there is no device state to reconcile against and the
        // prune would only discard what this run just wrote.
        //
        // iOS 27: the protective backup, pulled from the device, then pruned to
        // what is on disk before injection. A synthesized manifest is not enough
        // here: `restored` rejects a domain it cannot resolve ("Failed to
        // prepare INSERT for ManagedPreferencesDomain") because the real one
        // carries the device's own domain registration.
        let backupRoot: URL
        let prune: Bool
        if ios27 {
            log("Manifest format: sqlite (iOS 27+ path), protective backup pulled")
            backupRoot = try await protectiveBackup(udid: udid)
            if hasEligibility {
                let manifestURL = backupRoot.appendingPathComponent(udid).appendingPathComponent("Manifest.plist")
                let data = try Data(contentsOf: manifestURL)
                let manifest = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
                guard manifest?["IsEncrypted"] as? Bool == false else {
                    throw GoldenNuggetError("Siri AI overrides require a confirmed unencrypted protective backup. Disable local backup encryption in Finder/iTunes and retry.")
                }
            }
            prune = true
            // Media over AFC, after the backup and before the prune: the backup
            // filter rejects the media domains, so this is the only thing that
            // collects them, and doing it here means an apply is the one action
            // that leaves media preserved rather than only tweaks applied.
            //
            // Deletion stays off. A run is not the place to remove the user's
            // photos: it is started to apply tweaks, and the media page is where
            // that choice is made with a count and a free-space figure in front
            // of the user.
            if dev.skipAfcMedia {
                log("development mode: skipping the AFC media pull (Dev.SkipAfcMedia)")
            } else {
                clearProgress()
                log("AFC media: collecting media files…")
                await mediaBackup(deletingOriginals: false)
            }
        } else {
            log("Manifest format: legacy MBDB (iOS 26 path), built from nothing")
            backupRoot = try await partialRestore(udid: udid)
            prune = false
        }

        clearProgress()
        log("Pruning and injecting tweaks…")
        try await BackupInjector.pruneAndInject(
            backupRoot: backupRoot,
            udid: udid,
            tweakPayloads: payloads,
            prune: prune,
            ios27: ios27,
            // Root-fix #3: apply only. Plist payloads merge over the
            // file the pulled protective backup already carries, so
            // unstaged keys in that file survive; staged keys win.
            mergePlistPayloads: true
        )

        try await runRestore(backupRoot: backupRoot, udid: udid, label: label,
                             removeItemsNotRestored: false,
                             onSuccess: onSuccess)
    }

    /// Put the named pages back to stock, on the device.
    ///
    /// A port of `device_manager.reset_tweaks` (`device_manager.py:1104`): a
    /// fixed set of files written over the device's own, with nothing read back
    /// first — no psysbackup capture, on either branch. The page set comes from
    /// the picker the reference's `ResetDialog` offers, not from this app's
    /// tweak selection; the two are unrelated, and the reference's dialog is
    /// likewise built from `get_resettable_pages`, not from what is enabled.
    ///
    /// It is the same pipeline as `applyTweaks` with a different payload list, so
    /// it reuses `protectiveBackup` / `partialRestore` / `pruneAndInject` /
    /// `runRestore` rather than growing a second restore path. The two branches
    /// differ in what a nulled file is written as (0 bytes vs. a valid empty
    /// plist — `TweakReset` has the table and the reason) and in which manifest
    /// the run needs, for the same reason the apply forks:
    ///
    /// * **iOS 27+** speaks the modern sqlite `Manifest.db` and rejects a
    ///   synthesized one ("Failed to prepare INSERT for ManagedPreferencesDomain"
    ///   — the real one carries the device's own domain registration), so the
    ///   reset pulls the protective backup and prunes it, exactly as an apply
    ///   does. It does **not** pull media: a reset is a preferences operation and
    ///   the backup filter rejects the media domains anyway.
    /// * **iOS 26** speaks legacy MBDB and can have a backup built for it from
    ///   nothing, so the reset synthesises one.
    ///
    /// What is deliberately absent is the reference's `clear_lastapply`: it drops
    /// the apply record so a later apply does not skip Phase 2 against a reset
    /// device, and there is no phase-2 skip in this port to guard. The app's own
    /// selection is left alone too, exactly as the reference leaves the tweaks
    /// page as the user had it — the reset is of the *device*, and the selection
    /// is what would put the tweaks back.
    func resetPages(pages: Set<ResetPage>) async throws {
        try await loggedRun("page reset") { try await resetPagesRun(pages: pages) }
    }

    private func resetPagesRun(pages: Set<ResetPage>) async throws {
        AppLog.shared.memory.reset()
        clearCancel()
        clearProgress()
        let runStage = StageTimer("RUN page reset")
        defer { runStage.done() }

        guard !pages.isEmpty else {
            throw GoldenNuggetError("No page was selected — nothing to reset.")
        }

        let udid = try await prepareRun()

        // Read the version here for the same reason the apply does: the pages
        // read it before lockdown answers, so a value of "" would put a 27
        // device on the 26 branch and hand it 0-byte plists.
        let version = try await resolvedDeviceVersion("")
        // Branch-integrity guard, shared via `ManifestFork` (root-fix
        // #6 — page reset previously forked on this single read with
        // no re-read at all, A F07). Stops the run before any backup
        // or restore work when the re-read disagrees.
        let (major, branchLine) = try await ManifestFork.checkBranchIntegrity(resolvedVersion: version)
        log(branchLine)
        let ios27 = ManifestFork.isModernManifest(major: major)

        let plan = TweakReset.plan(pages: pages, ios27: ios27)
        guard !plan.payloads.isEmpty else {
            throw GoldenNuggetError("Every selected page resolved to no file — nothing to reset.")
        }

        // The reference appends the skip-setup files to the *reset's* file list
        // too (`add_skip_setup(files_to_restore, uses_domains)`, called after the
        // null loop and before `start_restore`), subject to its own gate — which
        // on iOS 27 only passes when the file list already restores real domains,
        // and in the reset path that means the Daemons page was ticked. Reproduced
        // as written; see `TweakReset.skipSetupAllowed(pages:ios27:)`.
        let skipSetupOn = SkipSetupSettings.shared.skipSetupEnabled
        let skipSetup: SkipSetup.Build
        if !skipSetupOn {
            skipSetup = SkipSetup.Build(payloads: [], warnings: [])
        } else if plan.skipSetupAllowed {
            skipSetup = SkipSetup.build(supervised: false, organizationName: "")
        } else {
            skipSetup = SkipSetup.Build(payloads: [], warnings: [])
            log("Skip Setup is on, but the reference omits its two files here: on iOS 27 "
                + "the reset restores no real domain unless the Daemons page is ticked, "
                + "and that is its `add_skip_setup` condition. Tick Daemons, or reset on "
                + "iOS 26, to include them.")
        }

        log("Reset: \(pages.count) page(s) — \(plan.targets.count) file(s) on iOS \(version)")
        if !skipSetup.payloads.isEmpty { log(SkipSetup.mergeNote(merged: ios27)) }
        for page in pages.sorted(by: { $0.rawValue < $1.rawValue }) {
            if let note = page.scopeNote { log(note) }
        }
        for target in plan.targets {
            log("  → \(target.path) [\(target.kind.rawValue), "
                + "\(target.contents.count) bytes]")
        }
        for item in plan.skipped { log("  ⚠️ skipped \(item.label): \(item.reason)") }
        for page in ResetPage.allCases where pages.contains(page) {
            log("  page \(page.title): \(page.locations.count) file(s)")
        }
        if ios27 {
            log("iOS 27 branch: a nulled file is written as a valid empty plist, not 0 bytes — "
                + "a truncated plist is a SpringBoard boot loop on this release. Nothing is read "
                + "back from the device first: this is the reference's own no-capture fallback, "
                + "not a psysbackup restore of the original values.")
        } else {
            log("iOS 26 branch: a nulled file is written as 0 bytes, over a synthesised MBDB "
                + "backup (no device content pulled).")
        }

        let backupRoot: URL
        let prune: Bool
        if ios27 {
            log("Manifest format: sqlite (iOS 27+ path), protective backup pulled, then pruned")
            backupRoot = try await protectiveBackup(udid: udid)
            prune = true
        } else {
            log("Manifest format: legacy MBDB (iOS 26 path), built from nothing")
            backupRoot = try await partialRestore(udid: udid)
            prune = false
        }

        try await BackupInjector.pruneAndInject(
            backupRoot: backupRoot,
            udid: udid,
            // Same order as the reference's file list: the daemons file first, then
            // the nulled ones, then the two skip-setup files last — the reference
            // calls `add_skip_setup` after the null loop.
            tweakPayloads: plan.payloads + skipSetup.payloads,
            prune: prune,
            ios27: ios27,
            // Root-fix #7: on the protective fork the pulled backup
            // carries the device's CloudConfigurationDetails.plist,
            // so merge the Skip Setup payload over it (fix #3) rather
            // than overwriting it whole-file. On the MBDB fork the
            // injector returns before merging, so this is inert there.
            mergePlistPayloads: ios27
        )

        try await runRestore(backupRoot: backupRoot, udid: udid, label: "page reset",
                             removeItemsNotRestored: false) {
            log("Reset succeeded: the device confirmed it finished.")
            log("The pages above are back to their defaults. The selections in this app are "
                + "untouched — applying again would write the tweaks back.")
            log("Reboot the device so the restored files take effect.")
        }
    }

    /// Remove Tweaks: turn off exactly the tweaks the app recorded as
    /// applied, by nulling the files they live in (the `TweakReset`
    /// locations plan). Same delivery pipeline as the page reset —
    /// protective backup first on iOS 27, verdict-based restore — with
    /// two differences: no skip-setup files ever ride along, and the
    /// null is a valid empty plist on every version (see the plan's
    /// doc for the iOS 26.2+ boot-loop reason).
    ///
    /// Removal is per FILE, not per key: every tweak sharing a nulled
    /// file turns off with it. The Remove page groups the recorded
    /// tweaks by file so that is visible before the run starts.
    ///
    /// WorkSlop-only entry point (the fork has no equivalent): carried
    /// over from the previous engine unchanged, except the old
    /// start-gate refusal — `loggedRun`'s `InFlightCall` run bracket
    /// now refuses a second concurrent run before this body starts.
    func removeAppliedTweaks(locations: Set<TweakFileLocation>,
                             includeStatusBar: Bool) async throws {
        try await loggedRun("remove tweaks") {
            try await removeAppliedTweaksRun(locations: locations,
                                             includeStatusBar: includeStatusBar)
        }
    }

    private func removeAppliedTweaksRun(locations: Set<TweakFileLocation>,
                                        includeStatusBar: Bool) async throws {
        AppLog.shared.memory.reset()
        clearCancel()
        clearProgress()
        let runStage = StageTimer("RUN remove tweaks")
        defer { runStage.done() }

        var locations = locations
        if includeStatusBar { locations.remove(.statusBarOverridesArchive) }
        guard !locations.isEmpty || includeStatusBar else {
            throw GoldenNuggetError("Nothing to remove — the recorded tweaks resolve to no file.")
        }

        let udid = try await prepareRun()
        let version = try await resolvedDeviceVersion("")
        // Branch-integrity guard, shared with `deliver()` and page
        // reset via `ManifestFork` (root-fix #6): the fork below —
        // and the `ios27:` plan that follows it (the status bar
        // mechanism is archive on 27, classic on 26) — rests on the
        // one version read just resolved, and a single wrong read
        // in the dangerous direction (a 26 device read as 27) would
        // send it down the sqlite protective path. The helper
        // re-reads immediately before the fork and stops the run
        // before any backup or restore work on disagreement.
        let (major, branchLine) = try await ManifestFork.checkBranchIntegrity(resolvedVersion: version)
        log(branchLine)
        let ios27 = ManifestFork.isModernManifest(major: major)

        let plan = TweakReset.plan(locations: locations,
                                   includeStatusBar: includeStatusBar, ios27: ios27)
        guard !plan.payloads.isEmpty else {
            throw GoldenNuggetError("Every recorded file was skipped — nothing to remove.")
        }

        log("Remove: \(plan.targets.count) file(s) on iOS \(version)")
        for target in plan.targets {
            log("  → \(target.path) [\(target.kind.rawValue), "
                + "\(target.contents.count) bytes]")
        }
        for item in plan.skipped { log("  ⚠️ skipped \(item.label): \(item.reason)") }
        log("A nulled file is written as a valid empty plist on every version — "
            + "not 0 bytes (a truncated plist is a SpringBoard boot loop on "
            + "iOS 26.2+). Readers fall back to their defaults.")

        let backupRoot: URL
        let prune: Bool
        if ios27 {
            log("Manifest format: sqlite (iOS 27+ path), protective backup pulled, then pruned")
            backupRoot = try await protectiveBackup(udid: udid)
            prune = true
        } else {
            log("Manifest format: legacy MBDB (iOS 26 path), built from nothing")
            backupRoot = try await partialRestore(udid: udid)
            prune = false
        }

        try await BackupInjector.pruneAndInject(
            backupRoot: backupRoot,
            udid: udid,
            tweakPayloads: plan.payloads,
            prune: prune,
            ios27: ios27
        )

        try await runRestore(backupRoot: backupRoot, udid: udid, label: "remove tweaks",
                             removeItemsNotRestored: false) {
            log("Remove succeeded: the device confirmed it finished.")
            log("The files above are back to their defaults. Reboot the device "
                + "so the change takes effect.")
        }
    }

    /// Job 2 (2026-10-28): remove this app's iOS 18 icon bookmarks.
    ///
    /// Diagnosis (file:line in the job-2 report): icon themes are
    /// WebClip folders (`Library/WebClips/WorkSlop_<bundleID>,<name>
    /// .webclip/`, `IconThemes.swift`), recorded in
    /// `AppliedTweaksRecord.iconBundleIDs` but never entering any
    /// `TweakReset` plan, so both Remove methods left them alone —
    /// and the Protective method actively re-preserved them, because
    /// its pull filter (`ProtectiveBackup.isProtectiveFile`) and its
    /// prune keep-set (`keepsRow`) both keep `Library/WebClips`.
    ///
    /// This run changes exactly that preservation, through the
    /// Protective pipeline only, and only on iOS 27:
    ///
    /// * Pull a fresh protective backup (the working tree is wiped
    ///   first by `protectiveBackup`, so no stale webclip payload can
    ///   leak in from an earlier run).
    /// * Prune + inject an EMPTY tweak set — nothing else is reset
    ///   by this run; plist tweaks are untouched.
    /// * Strip every `WorkSlop_*` WebClip row + payload from the
    ///   pruned manifest (`ManifestStore.stripWorkSlopWebClips`).
    ///   Other web clips are untouched.
    /// * Restore with `RemoveItemsNotRestored=false` sent explicitly
    ///   (root-fix #1, same as every method now). CONSEQUENCE, stated
    ///   plainly: this run used to rely on the device's removing
    ///   phase deleting folders omitted from the package, and that
    ///   mechanism is neutralised by an explicit false — the device
    ///   is told NOT to delete files absent from the package. Whether
    ///   omitted WebClip folders disappear anyway is NOT proven by
    ///   code, and under false they are NOT expected to. This run
    ///   therefore never claims "icons deleted" on its own; it claims
    ///   the package no longer carries them and the app will not
    ///   re-send them (below). If a device test shows the folders
    ///   persist, icon Remove needs a different mechanism — that is
    ///   a pending decision, not something this fix invents.
    /// * On success only, clear the app-side icon state so the next
    ///   Apply cannot re-deliver the same bookmarks: the staged set
    ///   (`IconThemeStore`) and the recorded bundle IDs. Clearing
    ///   before success would be a fake success — a failed run must
    ///   leave the record intact for a retry.
    ///
    /// Scoped OUT, with reasons (no silent fallback):
    /// * iOS 27 Partial Restore is refused for icons: it sends
    ///   `RemoveItemsNotRestored=false` explicitly, so omission
    ///   cannot delete anything there — a Partial icon run would be
    ///   a record-clear pretending to be a device removal.
    /// * iOS 26 is refused: the Protective pipeline is not the
    ///   iOS 26 Remove path (that path synthesises MBDB from
    ///   nothing), so running this strip through it on 26 would be
    ///   a new, unproven delivery. On 26, delete bookmarks on the
    ///   Home Screen and unstage them in the Icon Themes page.
    /// * The SpringBoard icon-layout files (`IconState.plist`,
    ///   `DesiredIconState.plist`) are NOT nulled: that would reset
    ///   the whole Home Screen layout, not just these bookmarks,
    ///   and no code proves a layout reset deletes WebClip folders.
    ///   If icons return after this run with their folders gone,
    ///   that layout cache is the next discriminator — not a fix
    ///   to guess here.
    func removeIconThemes() async throws {
        try await loggedRun("remove icon themes") {
            try await removeIconThemesRun()
        }
    }

    private func removeIconThemesRun() async throws {
        AppLog.shared.memory.reset()
        clearCancel()
        clearProgress()
        let runStage = StageTimer("RUN remove icon themes")
        defer { runStage.done() }

        let udid = try await prepareRun()
        let version = try await resolvedDeviceVersion("")
        let major = Int(version.split(separator: ".").first ?? "0") ?? 0
        guard major == 27 else {
            throw GoldenNuggetError("Icon removal in this build is Protective on iOS 27 only — "
                + "this device reports iOS \(version). On other versions, delete the bookmarks "
                + "on the Home Screen and unstage them in the Icon Themes page.")
        }
        let branchReread = await DeviceIdentity.read()
        let branchRereadMajor = Int(branchReread.version.split(separator: ".").first ?? "0") ?? 0
        log("[BRANCH] initial read: \(version) (major \(major)); "
            + "pre-fork re-read: \(branchReread.version.isEmpty ? "unreadable" : branchReread.version) "
            + "(major \(branchRereadMajor)); fork: protective-icon-remove")
        guard !branchReread.version.isEmpty, branchRereadMajor == major else {
            throw GoldenNuggetError(
                "Device version read changed during setup (was \(version), now "
                + "\(branchReread.version.isEmpty ? "unreadable" : branchReread.version)) "
                + "— run stopped before any backup or restore. Reconnect the tunnel and retry.")
        }

        log("Icon removal: Protective on iOS 27 ONLY. Back up the device fully first. "
            + "Find My must be OFF and the VPN tunnel must be up. This method is NOT device-proven: "
            + "whether the device deletes WebClip folders omitted from the package is unproven, "
            + "and a live SpringBoard layout cache may still list them after restore.")
        let backupRoot = try await protectiveBackup(udid: udid)
        // Empty tweak set on purpose: this run resets nothing else.
        try await BackupInjector.pruneAndInject(
            backupRoot: backupRoot, udid: udid, tweakPayloads: [], prune: true, ios27: true)
        let deviceDir = AppPaths.deviceDir(backupRoot: backupRoot, udid: udid)
        let stripped = ManifestStore(deviceDir: deviceDir).stripWorkSlopWebClips()
        log("Icon removal: stripped \(stripped.count) WorkSlop WebClip row(s) from the package")
        for path in stripped { log("  → removed from package: HomeDomain/\(path)") }
        guard !stripped.isEmpty else {
            throw GoldenNuggetError("No WorkSlop WebClip was found in the pulled protective backup — "
                + "nothing to remove from the package. If the icons are still on the Home Screen, "
                + "they were not delivered by this app's WebClip folders, or the pull did not see them.")
        }

        try await runRestore(backupRoot: backupRoot, udid: udid, label: "remove icon themes",
                             removeItemsNotRestored: false) {
            log("Icon removal restore succeeded: the package no longer carried the WorkSlop WebClips.")
            log("Folder deletion on the device is NOT claimed by this log — reboot manually, "
                + "then verify the bookmarks are gone and do NOT come back after restart.")
        }
        // Success only: stop the next Apply from re-sending them.
        IconThemeStore.save([])
        AppliedTweaksStore.clearIconThemes()
        log("Icon removal: app-side staged and recorded icon themes cleared (next Apply will not re-send them).")
    }

    /// Which delivery Remove Tweaks uses on iOS 27.
    ///
    /// Step 5 (2026-10-27, explicit user order): this third Remove fork
    /// sits ALONGSIDE the protective fork, never instead of it. The
    /// 2026-10-24 "Remove = protective only, partial cancelled" decision
    /// is replaced by that order, but the protective branch itself is
    /// untouched — `removeAppliedTweaksRun` above is byte-identical —
    /// and remains the default choice in the Remove UI.
    enum RemoveMethod: String, Sendable {
        case protective
        case ios27PartialRestore
    }

    /// Remove Tweaks via iOS 27 Partial Restore: the SAME reset plan
    /// `removeAppliedTweaksRun` builds (empty-plist nulls, the stock
    /// daemons dict, the zeroed status-bar archive — `TweakReset.plan`
    /// with `ios27: true`), delivered through the iOS 27 Partial
    /// Restore machine (`IOS27PartialRestore`) instead of the
    /// protective backup + prune pipeline.
    ///
    /// Deliberately duplicated from `removeAppliedTweaksRun` (guard,
    /// plan, logging) rather than refactored out of it, so the
    /// protective path is not touched to share code. The delivery
    /// differs in exactly three places, all logged at run time:
    ///
    /// * NO protective backup is pulled and NO prune runs — the
    ///   synthesis replaces both, exactly as the Apply Partial-27
    ///   path does.
    /// * The reset plan is validated by `IOS27PartialRestore.validate`
    ///   before synthesis: no reset payload may target a banned domain
    ///   (`CameraRollDomain`, `MediaDomain`, `HealthDomain`). Every
    ///   file `TweakReset` can emit maps to `ManagedPreferencesDomain`,
    ///   `SystemPreferencesDomain`, `HomeDomain`, `DatabaseDomain` or
    ///   `SysSharedContainerDomain-*`, so a valid reset plan passes —
    ///   but the ban is enforced on the payloads actually built, not
    ///   assumed from that table.
    /// * `RemoveItemsNotRestored` is sent EXPLICITLY as false to the
    ///   shared restore stack (as with every method since root-fix
    ///   #1; the old "unlike Apply Partial-27" contrast no longer
    ///   exists). The reset therefore never depends on the device's
    ///   default deletion behaviour: the package carries clean files
    ///   for every file it touches, and files NOT in the package are
    ///   not deleted by this restore. A reset package is never empty
    ///   — an empty plan throws before any synthesis — so nothing here
    ///   relies on "delete what is absent".
    ///
    /// NOT device-proven: it inherits every open question of Apply
    /// Partial-27 (MBDB ingestion on iOS 27 unproven, archive file
    /// name unpinned, a live SystemStatus process may rewrite the
    /// status-bar archive after restore). It also does NOT fix data
    /// loss and does NOT bring back files created after the apply.
    /// PosterBoard themes, icon themes and AirCard (passcode theme /
    /// Wallet skins) have no `TweakFileLocation` and never enter this
    /// plan — see the Remove UI's coverage list, which says so.
    func removeAppliedTweaksPartial27(locations: Set<TweakFileLocation>,
                                      includeStatusBar: Bool) async throws {
        try await loggedRun("remove tweaks (iOS 27 partial restore)") {
            try await removeAppliedTweaksPartial27Run(locations: locations,
                                                      includeStatusBar: includeStatusBar)
        }
    }

    private func removeAppliedTweaksPartial27Run(locations: Set<TweakFileLocation>,
                                                 includeStatusBar: Bool) async throws {
        AppLog.shared.memory.reset()
        clearCancel()
        clearProgress()
        let runStage = StageTimer("RUN remove tweaks (iOS 27 partial restore)")
        defer { runStage.done() }

        var locations = locations
        if includeStatusBar { locations.remove(.statusBarOverridesArchive) }
        guard !locations.isEmpty || includeStatusBar else {
            throw GoldenNuggetError("Nothing to remove — the recorded tweaks resolve to no file.")
        }

        let udid = try await prepareRun()
        let version = try await resolvedDeviceVersion("")
        let major = Int(version.split(separator: ".").first ?? "0") ?? 0

        // Same branch-integrity re-read as the protective remove fork:
        // stop before any synthesis or restore when the two reads
        // disagree on the major component, or the re-read is unreadable.
        let branchReread = await DeviceIdentity.read()
        let branchRereadMajor = Int(branchReread.version.split(separator: ".").first ?? "0") ?? 0
        log("[BRANCH] initial read: \(version) (major \(major)); "
            + "pre-fork re-read: \(branchReread.version.isEmpty ? "unreadable" : branchReread.version) "
            + "(major \(branchRereadMajor)); fork: ios27-partial-remove")
        guard !branchReread.version.isEmpty, branchRereadMajor == major else {
            throw GoldenNuggetError(
                "Device version read changed during setup (was \(version), now "
                + "\(branchReread.version.isEmpty ? "unreadable" : branchReread.version)) "
                + "— run stopped before any backup or restore. Reconnect the tunnel and retry.")
        }

        // Exact gate, like the Apply Partial-27 entry: this fork is
        // iOS 27 only and must refuse — never silently fall back to
        // the protective fork — on any other major version.
        guard major == 27 else {
            throw GoldenNuggetError("Remove via iOS 27 Partial Restore is iOS 27 only — "
                + "this device reports iOS \(version). Use the Protective method instead.")
        }

        log("[iOS27PartialRestore] Remove via iOS 27 Partial Restore — a legacy "
            + "MBDB partial backup built from nothing. No protective backup "
            + "will be pulled and no prune will run in this method. Back up "
            + "the device fully before using this. NOT device-proven.")

        // The same plan the protective fork on iOS 27 builds: empty
        // plist nulls, the stock daemons dict, the zeroed archive.
        let plan = TweakReset.plan(locations: locations,
                                   includeStatusBar: includeStatusBar, ios27: true)
        guard !plan.payloads.isEmpty else {
            throw GoldenNuggetError("Every recorded file was skipped — nothing to remove.")
        }
        log("Remove (iOS 27 Partial Restore): \(plan.targets.count) file(s) on iOS \(version)")
        for target in plan.targets {
            log("  → \(target.path) [\(target.kind.rawValue), "
                + "\(target.contents.count) bytes]")
        }
        for item in plan.skipped { log("  ⚠️ skipped \(item.label): \(item.reason)") }
        log("A nulled file is written as a valid empty plist — "
            + "not 0 bytes (a truncated plist is a SpringBoard boot loop on "
            + "iOS 26.2+). Readers fall back to their defaults.")

        // Domain ban, enforced on the payloads actually built, before
        // synthesis and before any restore work.
        try IOS27PartialRestore.validate(plan.payloads)
        log("Reset package is not empty: \(plan.payloads.count) clean file(s) — "
            + "nothing here relies on the device deleting files absent from the package.")

        // No `protectiveBackup()` call and no prune exist on this path
        // — the synthesis replaces both.
        let backupRoot = try await IOS27PartialRestore.makeBackup(
            udid: udid,
            payloads: plan.payloads,
            log: { AppLog.write($0) })

        // Explicit false: files not in the reset package are NOT
        // deleted by this restore. Since root-fix #1 every method
        // sends this explicitly, so Apply Partial-27 no longer leaves
        // the question to any default — here it is on the wire, in
        // the run log.
        try await runRestore(backupRoot: backupRoot, udid: udid,
                             label: "remove tweaks (iOS 27 partial restore)",
                             removeItemsNotRestored: false) {
            log("Remove succeeded (iOS 27 Partial Restore): the device confirmed it finished.")
            log("The files above are back to their defaults. Reboot the device "
                + "manually so the change takes effect, then verify each area "
                + "and check the log — this method is NOT device-proven.")
        }
    }

    /// The AFC media stage, as a stage rather than a separate button so the run
    /// log tells the whole story in one place.
    private func mediaBackup(deletingOriginals: Bool) async {
        do {
            let survey = try await AfcMediaBackup.survey()
            guard !survey.files.isEmpty else {
                log("AFC media: nothing in \(AfcMediaBackup.trees.joined(separator: "/")) "
                    + "— skipped")
                return
            }
            log("AFC media: pulling \(survey.files.count) file(s), \(survey.bytes) byte(s)")
            let manifest = try await AfcMediaBackup.pull(deletingOriginals: deletingOriginals) {
                self.log($0)
            }
            let removed = manifest.entries.filter(\.deleted).count
            log("AFC media: stored \(manifest.entries.count) file(s), \(removed) removed "
                + "from the device")
        } catch {
            // Not fatal to the tweak apply. The store is a copy, not a
            // precondition for writing preferences, and a media failure must not
            // cost the user the tweak run they started.
            log("AFC media: FAILED — \(error.localizedDescription)")
        }
        clearProgress()
    }

    // MARK: - Protective flow stages
    //
    // The full flow, kept in one place because the order is load-bearing.

    /// Stage 1: the working backup, into `<Documents>/<udid>/`.
    ///
    /// A Partial Restore, so it is built rather than pulled: an empty device
    /// directory, then the host-side manifests, then this run's rows and
    /// payloads. There is no user content to preserve and nothing to wipe, which
    /// is why the reference's three-phase flow (and its safe-state recovery) has
    /// no part here on iOS 26 -- the restore lands on the live device.
    private func partialRestore(udid: String) async throws -> URL {
        let backupRoot = AppPaths.fullBackupRoot(udid: udid)
        try resetDirectory(backupRoot)
        log("Partial Restore: synthesising backup at \(backupRoot.lastPathComponent) "
            + "(no device content pulled)")
        return backupRoot
    }

    /// A real protective backup into `<Documents>/<udid>/`.
    private func protectiveBackup(udid: String) async throws -> URL {
        let backupRoot = AppPaths.fullBackupRoot(udid: udid)
        try resetDirectory(backupRoot)
        try await ProtectiveBackup.run(backupRoot: backupRoot, udid: udid, captureUploadSize: true) { overall in
            self.logProgress("backup progress", overall)
            // GB block: bytes actually landed on disk in the pull so far.
            // Sampled only on the forwarded 5 % steps, never per file.
            let landed = BackupByteMeter.bytesUnder(AppPaths.deviceDir(backupRoot: backupRoot, udid: udid))
            self.reportFileStatus(title: "Your iPhone Backup File Status",
                                  detail: "\(BackupByteMeter.format(landed)) saved so far",
                                  finished: false)
        }
        log("Protective backup complete.")
        clearProgress()
        return backupRoot
    }

    // MARK: - Shared run plumbing
    //
    // The sequence below is order-sensitive, so it lives in one place.

    /// Everything a run does before touching the device.
    ///
    /// Returns the device UDID (needed to name the backup root).  Throws
    /// `GoldenNuggetError` for the operator-facing failures.
    private func prepareRun() async throws -> String {
        let minimuxer = Minimuxer.shared()
        if let readyError = await testReady(minimuxer) {
            throw GoldenNuggetError("minimuxer is not ready: \(readyError.description). Ensure WiFi and a working tunnel (LocalDevVPN or WireGuard + em_proxy), then select a pairing file.")
        }
        guard let udid = try await minimuxer.core.fetchUDID() else {
            throw GoldenNuggetError("Could not fetch device UDID")
        }
        log("UDID: \(udid)")
        log("Tunnel: \(Tunnel.describe())")
        try await Diagnostics.preflightBackupEncryption()
        // Root-fix #2: the locked-device gate was written but never
        // wired — it now runs on every method, through this shared
        // entry, before any pull or restore starts.
        try await Diagnostics.preflightDeviceUnlocked()
        // Root-fix #2: Find My is never read from lockdown, so a run
        // must arrive with an explicit user confirmation. Consumed
        // here: one confirmation authorises exactly this run.
        guard findMyConfirmedForNextRun else {
            throw GoldenNuggetError("Find My confirmation is missing: confirm in the app that Find My is OFF before running. The app cannot read Find My from the device — if it is ON, a restore later in this run will be refused with error 211 after the backup has already run. Turn it off in Settings → your name → Find My → Find My iPhone, then confirm and run again.")
        }
        findMyConfirmedForNextRun = false
        log("preflight: Find My OFF confirmed by the user for this run (user confirmation — Find My is not read from the device)")
        // Everything after this byte offset is this run's Rust output.
        markRustLog()

        return udid
    }

    /// The version the manifest-format fork branches on — never a guess.
    ///
    /// An empty `fallback` means "the page never managed to read it" (it reads
    /// once, when it appears, and lockdown may not have been answering yet), and
    /// **not** "iOS 26". Parsing it as 0 used to send a 27.0 device down the
    /// legacy branch, which cannot work there: that branch synthesises a backup
    /// from nothing, and what the device answers is
    /// `MBErrorDomain/205 — No keybag in manifest` (2026-09-26).
    ///
    /// So re-read lockdown — `prepareRun()` has just shown it is ready — and
    /// refuse to continue if even that fails. Refusing beats defaulting: the two
    /// branches want different manifest formats, and a wrong pick costs the
    /// operator a whole run plus a puzzle like this one.
    private func resolvedDeviceVersion(_ fallback: String) async throws -> String {
        if !fallback.isEmpty { return fallback }
        log("device version: the caller had none (it read the identity before lockdown answered) "
            + "— re-reading before the format fork")
        let identity = await DeviceIdentity.read()
        guard !identity.version.isEmpty else {
            throw GoldenNuggetError(
                "Could not read the device's iOS version (lockdown ProductVersion), which this run "
                + "needs to choose a manifest format: iOS 27+ gets a protective backup pulled from the "
                + "device with a sqlite Manifest.db, iOS 26 a legacy MBDB backup synthesised on the "
                + "host. Unlock the device, confirm the tunnel is up, then run again.")
        }
        log("device version: lockdown answered \(identity.version)")
        return identity.version
    }

    /// Start from an empty backup root.  Both flows need this: the manifest is
    /// merged into, not replaced, so a leftover Manifest.db from a previous run
    /// would leak its rows (and its pruned keep-set) into this one.
    private func resetDirectory(_ url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// Clamp and throttle a Rust progress callback down to whole percent.
    ///
    /// The callback fires per file; logging every call appended thousands of
    /// lines and pushed the interesting ones out of the UI list.
    /// Last time a progress line was logged, for the stall
    /// diagnostic below. Progress lines are the run's heartbeat:
    /// a long silence followed by a new line is the only
    /// "last activity" signal the log has.
    private var lastProgressLogAt: Date?

    private func logProgress(_ prefix: String, _ overall: Double) {
        let pct = overall < 0 ? 0 : min(overall, 100)
        reportProgress(pct)
        // Root-fix #10 (C-24): when progress resumes after a long
        // silence, say how long the run was quiet — a stalled run
        // and a slow run look identical at a bare percent.
        var gapNote = ""
        let now = Date()
        if let previous = lastProgressLogAt {
            let gap = now.timeIntervalSince(previous)
            if gap >= 30 {
                gapNote = " (no progress for \(Int(gap))s)"
            }
        }
        lastProgressLogAt = now
        log(String(format: "\(prefix): %.0f%%\(gapNote)", pct))
    }

    /// Stage 4: one mobilebackup2 restore, with the iOS-27 transient-channel
    /// retry in front of it.
    ///
    /// `onSuccess` carries only the success wording — the two flows describe
    /// their outcome differently, but the failure line is the same.
    private func runRestore(
        backupRoot: URL,
        udid: String,
        label: String,
        // REQUIRED since root-fix #1: there is no silent default. Every
        // caller passes an explicit value; the current policy is false
        // for all methods (non-deleting, same as Restore All Data).
        removeItemsNotRestored: Bool,
        // Root-fix #12 (c): formerly literals in RestoreRunner;
        // every current caller takes these defaults (old behaviour).
        shouldReboot: Bool = false,
        systemFiles: Bool = true,
        onSuccess: () -> Void
    ) async throws {
        // Say what is being offered before offering it.  Every recorded "the
        // restore said success but only part came back" run so far has had to be
        // reconstructed from the prune / inject / placeholder lines after the
        // fact; this puts the same numbers in one place, at the moment they are
        // still actionable.
        let deviceDir = AppPaths.deviceDir(backupRoot: backupRoot, udid: udid)
        log(ManifestStore(deviceDir: deviceDir).auditAgainstDisk())

        clearProgress()
        log("Restoring backup… (this is the stage that finalizes on the device)")
        // GB block: the host cannot measure device-side bytes (no read
        // primitive), so the figure is the ON-DISK package total paired
        // with the device-reported served percent — never a fake
        // "restored X GB" counter. One walk, at restore start.
        let restorePackageBytes = BackupByteMeter.bytesUnder(AppPaths.deviceDir(backupRoot: backupRoot, udid: udid))
        reportFileStatus(title: "Your iPhone Restore File Status",
                         detail: "Package \(BackupByteMeter.format(restorePackageBytes)) · served 0%",
                         finished: false)
        // Root-fix #12 (a): a restore is a REPLAY, not a resume. A
        // backup retry reuses a partial baseline safely; a restore
        // retry re-sends a package the device may already have
        // partly applied. So the served percent of each attempt is
        // tracked, logged per attempt, and a failed attempt that
        // served anything (> 0%) refuses auto-retry: the operator
        // re-runs explicitly, knowing it is a fresh restore, not a
        // silent replay. A drop at 0% (negotiation, nothing
        // written) still retries like before.
        var attemptServed: Double = 0
        // Ever-served across attempts, never reset: the abort
        // decision is about the RESTORE, not one attempt. Without
        // this, an attempt that served 50% followed by an attempt
        // that died at 0% would retry — replaying a package the
        // device already partly holds.
        var everServed: Double = 0
        let code = try await ChannelRecovery.retry(
            label: label,
            attempts: 3,
            diagnostics: { await Diagnostics.report() },
            beforeAttempt: { attempt in
                if attempt > 1 {
                    self.log("restore attempt \(attempt)/3 starting — previous attempt served up to \(Int(attemptServed))% before the drop")
                } else {
                    self.log("restore attempt 1/3 starting")
                }
                attemptServed = 0
            },
            abortRetry: { _ in
                if everServed > 0 {
                    self.log("restore served up to \(Int(everServed))% before the drop (this attempt: \(Int(attemptServed))%) — NOT auto-retrying: replaying a partially applied restore would rewrite files the device may already hold. Run again explicitly for a fresh restore.")
                }
                return everServed > 0
            }
        ) {
            try await RestoreRunner.run(backupRoot: backupRoot, sourceIdentifier: udid,
                                        removeItemsNotRestored: removeItemsNotRestored,
                                        shouldReboot: shouldReboot,
                                        systemFiles: systemFiles,
                                        onProgress: { overall in
                                            attemptServed = max(attemptServed, overall)
                                            everServed = max(everServed, overall)
                                            let pct = overall < 0 ? 0 : min(overall, 100)
                                            self.reportFileStatus(title: "Your iPhone Restore File Status",
                                                                  detail: "Package \(BackupByteMeter.format(restorePackageBytes)) · served \(Int(pct))%",
                                                                  finished: false)
                                        })
        }

        if code == 0 {
            // GB block, finished: the device confirmed the restore.
            reportFileStatus(title: "Your iPhone Restore File Status",
                             detail: "Package \(BackupByteMeter.format(restorePackageBytes)) · restore complete",
                             finished: true)
            onSuccess()
        } else {
            // Unreachable while RestoreRunner verifies its own outcome, but kept
            // so a future path that stops doing so cannot fail silently.
            log("restore returned \(code) without confirming completion — inspect the log above.")
        }
    }

    // MARK: - Readiness

    /// Readiness gate (root-fix #10, C-15/C-16). Returns nil when
    /// ready, else the discriminating `MinimuxerError` to surface —
    /// never a bare Bool that forces a generic message. The wait is
    /// the same 20 s deadline with the same backoff shape (0.2 s →
    /// 2 s cap) that bootstrap waits on, instead of two attempts
    /// ~1 s apart: an Apply tapped while the tunnel is still coming
    /// up no longer fails spuriously. A deadline reached with no
    /// error at all (isReady kept answering false) reports
    /// `.notStarted`, so the gate still refuses instead of
    /// proceeding on an unknown state.
    private func testReady(_ minimuxer: Minimuxer) async -> MinimuxerError? {
        var delay: UInt64 = 200_000_000
        let deadline = Date().addingTimeInterval(20)
        var lastError: MinimuxerError?
        while true {
            switch await minimuxer.core.isReady() {
            case .success(true):
                return nil
            case .success(false):
                break
            case .failure(let err):
                lastError = err
            }
            if Date() >= deadline { break }
            try? await Task.sleep(nanoseconds: delay)
            delay = min(delay * 2, 2_000_000_000)
        }
        return lastError ?? .notStarted("isReady() kept returning false with no error for 20 s")
    }
}
