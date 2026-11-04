import SwiftUI

/// Apply: the real thing. Preflight checks, then the GoldenNugget
/// engine runs the staged selection in one pass:
///
/// - iOS 26: partial (sparse) restore, no wipe.
/// - iOS 27+: a protective backup of all data first, then the
///   modified backup is restored. The engine never reboots the
///   phone — the user restarts manually afterwards.
///
/// Progress, ETA and log lines all come from the engine's own
/// callbacks; success is only reported when the engine's run
/// returns without throwing.
///
/// Cancel is the engine's cancel flag: the run stops at its next
/// checkpoint. A restore already in flight may finish or stop
/// part-way — the result text says so instead of pretending the
/// cancel was instant or total.
struct ApplyView: View {
    @EnvironmentObject private var status: StatusStore
    @EnvironmentObject private var selection: SelectionStore
    @EnvironmentObject private var iconStage: IconThemeStage

    @State private var running = false
    @State private var cancelling = false
    /// Whole percent 0–100 from the engine; nil when it has not
    /// reported yet (it reports NaN when a run's progress clears).
    @State private var progressPercent: Double?
    @State private var etaText = ""
    @State private var fileStatus: GoldenNuggetEngine.FileStatusUpdate?
    @State private var logLines: [String] = []
    @State private var lastLoggedPercent = -1
    @State private var result: ApplyResult?
    @State private var showRestartSheet = false
    /// Root-fix #2: shown by the Apply button before any run starts.
    /// The run only starts from the confirm button, which arms the
    /// engine's one-shot Find My confirmation for that run.
    @State private var showFindMyAlert = false
    /// Backup-encryption failure popup: set when a run dies on the
    /// backup-encryption preflight (encryption ON, or the WillEncrypt
    /// state unreadable). Big text, because testers do not read the
    /// log. Nil for every other failure, and cleared at every run
    /// start so a dismissed popup never reappears on its own.
    @State private var encryptionPopupKind: EncryptionFailureKind?
    @State private var applyTask: Task<Void, Never>?

    /// The v4 Apply method, persisted across launches. Defaults to
    /// `.normal` (the proven path); the raw value is stored so a
    /// value this build does not know falls back to `.normal`
    /// through the computed `method` below instead of trapping.
    @AppStorage("ApplyMethod.selected") private var methodRaw: String = ApplyMethod.normal.rawValue
    /// The iOS version read from the device through lockdown (the
    /// same `DeviceIdentity.read()` a run uses). Empty means the
    /// device has not answered yet — "not read yet", never a guess.
    @State private var detectedVersion = ""
    /// Free-space preflight snapshot (methods `.normal` and
    /// `.getBackupFile`), refreshed on appear and on method change.
    /// Nil means the probe has not succeeded — rendered as "unknown",
    /// never as "Zero KB". This is display-only: no backup path gates
    /// on this value (the device's own free-space gate decides).
    @State private var freeSpaceBytes: Int64?
    @State private var mediaStoreBytes: Int64 = 0
    @State private var lastFailureSummary: String?
    @State private var mediaClearError: String?
    /// The zip a Get Backup File run just produced, waiting for the
    /// user to pick where in Files to save it. The result is only set
    /// when the picker answers (saved or cancelled) — never before.
    @State private var exportZipURL: URL?
    /// Root-fix #12 (c): the All Data prune note, carried from the
    /// engine run through the Files-picker result so partial state
    /// shows in the RESULT, not only in the log. Nil for Get Backup
    /// File and for runs with no dropped rows; reset at every run
    /// start so a stale note can never leak into another run.
    @State private var allDataPruneNote: String?
    @State private var showExportPicker = false
    /// All Data only: the directory package the exported zip was
    /// made from. Set only by the All Data run, so a successful
    /// Files export can delete the local package + zip (the
    /// Files copy is the kept copy). Nil for Get Backup File,
    /// whose local copy this flow never deletes.
    @State private var exportAllDataPackageURL: URL?
    /// The zip from the last finished backup run, offered in place
    /// as a shareable file (both Get Backup File and All Data).
    /// The button/result becomes this zip item — there is no
    /// separate backup-list screen. Cleared when an All Data
    /// local copy is deleted after a successful Files export,
    /// and at the start of a new backup run.
    @State private var shareZipURL: URL?
    // Root-fix #8 (D §D.11 safe shape): whether the Files picker
    // delegate already answered for the current presentation.
    // The sheet's onDismiss must not re-fire the cancel path after
    // the delegate answered — that matters now that an All Data
    // cancel KEEPS the export state so the picker can be re-offered.
    @State private var exportPickerAnswered = false
    /// The Restore All Data import picker state. The picked zip is
    /// security-scoped: `importAccessHeld` tracks whether this view
    /// is holding access, so it is always stopped when the run ends.
    @State private var showImportPicker = false
    @State private var importAccessHeld = false
    @State private var importZipURL: URL?

    private enum ApplyResult {
        case succeeded
        case failed(String)
        case cancelled
        case backupExported(name: String, size: Int64, note: String? = nil)
        case allDataExportedToFiles(name: String, size: Int64, note: String? = nil)
        case restoredAllData
    }

    var body: some View {
        List {
            Section {
                // One card per method: the method is chosen by tapping
                // its blue button, which writes the same persisted
                // `methodRaw` the picker used to write. Selection state,
                // preflight, gates and dispatch are untouched — only
                // how the method is picked and displayed changes.
                // Get Backup File is NOT offered here (user order
                // 2026-10-31): its engine code stays in the repo, but no
                // UI card, no toggle, and no route may select it — a
                // stray route into it would be dangerous now that All
                // Data Backup owns the backup story. The stored-value
                // redirect in `method` below is the second half of that.
                ForEach(ApplyMethod.allCases.filter { $0 != .getBackupFile }) { candidate in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(LocalizedStringKey(candidate.label))
                                .font(.headline)
                            Spacer()
                            if candidate == method {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.blue)
                            }
                        }
                        Text(methodWarning(for: candidate))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button(candidate == method ? "Selected" : "Select") {
                            methodRaw = candidate.rawValue
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(candidate.requiresIOS27 && ios27OnlyDisabledByVersion)
                        .accessibilityIdentifier("apply-method-select-\(candidate.rawValue)")
                    }
                    .padding()
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                }
                if ios27OnlyDisabledByVersion {
                    Text("iOS 27 Partial Restore needs iOS 27 — this device reports iOS \(detectedVersion).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Apply method")
            }

            Section {
                Text("iOS version detected: \(detectedVersionDisplay)")
                Text(willRunText)
                preflightRow("Tweaks staged", ok: !selection.staged.isEmpty,
                             detail: "\(ApplyCounter.tweakCount(staged: selection.staged))")
                if !iconStage.staged.isEmpty {
                    preflightRow("Icon themes staged", ok: true,
                                 detail: "\(iconStage.staged.count)")
                }
                if statusBarSelection.isActive
                    || statusBarSelection.overrides.activeCount > 0 {
                    // Also shown when overrides exist but the selection
                    // is OFF: that state used to be invisible here, so a
                    // run could "succeed" while the status bar the user
                    // set never left the phone.
                    preflightRow("Status bar overrides",
                                 ok: statusBarSelection.isActive,
                                 detail: statusBarSelection.isActive
                                     ? "\(statusBarSelection.overrides.activeCount)"
                                     : "off — not delivered")
                }
                preflightRow("Build support", ok: BuildSupport.current != .unsupported,
                             detail: LocalizedStringKey(BuildSupport.currentDisplayText))
                preflightRow("Pairing file imported", ok: status.pairingImported, detail: nil)
                preflightRow("VPN tunnel detected", ok: status.vpnDetected, detail: nil)
                Text("⚠️ Find My iPhone must be OFF before applying. With it on, the device refuses the restore (error 211) after the backup has already run. Turn it off in Settings → your name → Find My → Find My iPhone.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if method == .normal || method == .getBackupFile || method == .allDataBackup {
                    Text("Free space on this phone: \(freeSpaceDisplay)")
                    if mediaStoreBytes > 0 {
                        HStack {
                            Text("Media copies held by WorkSlop: \(formattedBytes(mediaStoreBytes))")
                            Spacer()
                            Button("Clear") { clearMediaCopies() }
                                .buttonStyle(.borderless)
                                .accessibilityIdentifier("clear-media-store")
                        }
                    }
                    if let mediaClearError {
                        Text(mediaClearError)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    if let lastFailureSummary {
                        Text(lastFailureSummary)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
            } header: {
                Text("Preflight")
            } footer: {
                Text(routeText)
            }

            if running {
                Section(cancelling ? "Cancelling…" : "Running") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(progressPercent.map { "\(Int($0))%" } ?? "—")
                                .font(.title2.weight(.bold))
                                .monospacedDigit()
                            Spacer()
                            Text(cancelling ? "Stopping…" : (etaText.isEmpty ? "Working…" : etaText))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let progressPercent {
                            ProgressView(value: progressPercent, total: 100)
                        } else {
                            ProgressView()
                        }
                        Text(cancelling
                             ? "Cancel requested — the engine stops at its next checkpoint…"
                             : "Progress and log lines come straight from the engine.")
                            .font(.subheadline)
                    }
                    .padding(.vertical, 4)
                }

            if let fileStatus {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(fileStatus.title)
                            .font(.subheadline.weight(.semibold))
                        Text(fileStatus.detail)
                            .font(.subheadline)
                            .monospacedDigit()
                        // The line the user asked for: blue while the phase
                        // runs, green once it finished.
                        Rectangle()
                            .fill(fileStatus.finished ? Color.green : Color.blue)
                            .frame(height: 6)
                            .clipShape(Capsule())
                    }
                    .padding(.vertical, 4)
                }
            }

                Section("Log") {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(logLines.indices, id: \.self) { i in
                                    Text(logLines[i])
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .id(i)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 220)
                        .onChange(of: logLines.count) { _ in
                            if let last = logLines.indices.last {
                                proxy.scrollTo(last, anchor: .bottom)
                            }
                        }
                    }
                }
            }

            if let result {
                Section("Result") {
                    switch result {
                    case .succeeded:
                        Label("Sent - restart your iPhone manually", systemImage: "checkmark.circle")
                            .foregroundStyle(Color.green)
                        Text("The engine finished and the device confirmed the restore. Reboot from Settings → General → Shut Down, then verify the tweaks.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    case .failed(let message):
                        Label("Failed", systemImage: "xmark.circle")
                            .foregroundStyle(Color.red)
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    case .cancelled:
                        Label("Cancelled", systemImage: "stop.circle")
                            .foregroundStyle(Color.orange)
                        // Root-fix #10 (C-19): cancel stops the WAIT,
                        // not the device call. Do not invite an
                        // immediate re-run — the in-flight gate
                        // would refuse it while the abandoned call
                        // is still draining. Surface that state.
                        if InFlightCall.shared.isBusy {
                            Text("Cancelled. The device operation (\(InFlightCall.shared.abandonedDescription)) is still running in the background — Apply will be available when it returns, or restart the app.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Cancelled at a checkpoint. No device operation is still running — you can run Apply again.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    case .backupExported(let name, let size, let note):
                        Label("Backup file saved", systemImage: "checkmark.circle")
                            .foregroundStyle(Color.green)
                        Text("\(name) (\(formattedBytes(size))) — saved in WorkSlop's storage on this phone as a safety copy you keep outside any restore. Nothing on the phone was changed or restored, so there is nothing to restart for.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if let note {
                            Text(note)
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                        if let shareZipURL, FileManager.default.fileExists(atPath: shareZipURL.path) {
                            ShareLink(item: shareZipURL) {
                                Label("Share backup zip", systemImage: "square.and.arrow.up")
                            }
                            Text("The zip is the backup itself — share it like any normal file (Save to Files, AirDrop, and more). It is not installed: it is a file you save, and Restore All Data later reads it from Files.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        // Root-fix #8 safe shape (D §D.11): sharing
                        // never deletes the local copy — a share
                        // completion cannot prove a file was kept —
                        // so after an All Data picker cancel the
                        // Files picker is re-offered here instead.
                        // Only the picker confirms a saved copy, and
                        // only then are the local package + zip deleted.
                        if let exportZipURL, exportAllDataPackageURL != nil,
                           FileManager.default.fileExists(atPath: exportZipURL.path) {
                            Button("Save to Files") {
                                exportPickerAnswered = false
                                showExportPicker = true
                            }
                            Text("Not saved to Files yet — the backup is still local only. Sharing does not delete the local copy, and only saving through the Files picker confirms a kept copy.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    case .allDataExportedToFiles(let name, let size, let note):
                        Label("All Data saved to Files", systemImage: "checkmark.circle")
                            .foregroundStyle(Color.green)
                        Text("\(name) (\(formattedBytes(size))) — saved in Files. The local All Data package and zip were deleted, so this Files copy is the kept backup. Nothing on the phone was changed or restored, so there is nothing to restart for.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if let note {
                            Text(note)
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                    case .restoredAllData:
                        Label("All Data restored", systemImage: "checkmark.circle")
                            .foregroundStyle(Color.green)
                        Text("The device confirmed the restore. Restart your iPhone manually (Settings → General → Shut Down), then check that your photos, videos and data are back. Files created after the backup was made were not deleted by this restore.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                Button(runButtonTitle) {
                    startApply()
                }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)
                .disabled(!canStart || running)
                .accessibilityIdentifier("apply-now")

                if let blockerText {
                    Text(blockerText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if ota27NoteShown {
                    Text("⚠️ Disable OTA on iOS 27: the app attempts to disable OTA daemons via disabled.plist. Disabling daemons is not the same as a permanent block — this is NOT a permanent OTA block, and there is no permanent unsupervised OTA block that an app can deliver on iOS 27. What can only delay updates: turn off Automatic Updates in Settings (delay only, not a block) and, on a supervised device with MDM, a deferral of up to 90 days (delay only).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("ota27-note")
                }

                if running {
                    Button(cancelling ? "Cancelling…" : "Cancel", role: .destructive) {
                        cancelApply()
                    }
                    .frame(maxWidth: .infinity)
                    .disabled(cancelling)
                    .accessibilityIdentifier("apply-cancel")
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Cancel asks the engine to stop at its next checkpoint. If a restore is in flight, that device call keeps running in the background until it returns — Apply stays unavailable until then, or restart the app.")
                    Text("IMPORTANT: if Cancel does not respond or the app hangs, you MUST fully close WorkSlop (swipe it away from the app switcher). If the problem persists, restart your iPhone manually (Settings → General → Shut Down). This is required to keep your device safe.")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
        .navigationTitle(LocalizedStringKey("Apply"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showRestartSheet) {
            NavigationStack {
                List {
                    Section {
                        Label("Apply complete", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(Color.green)
                            .font(.headline)
                        Text("The engine finished and the device confirmed the restore. Now restart your iPhone so SpringBoard picks up the new files.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Section("How to restart") {
                        Label("Open Settings → General → Shut Down", systemImage: "1.circle")
                        Label("Slide to power off, wait 10 seconds", systemImage: "2.circle")
                        Label("Hold the side button until the Apple logo appears", systemImage: "3.circle")
                        Label("After reboot, check that your tweaks are active", systemImage: "4.circle")
                    }
                    Section {
                        Text("If a tweak didn't take effect, re-run Apply — it sends the full staged set again.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .navigationTitle(LocalizedStringKey("Restart your iPhone"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showRestartSheet = false }
                    }
                }
            }
        }
        .sheet(isPresented: $showExportPicker, onDismiss: { exportPickerDismissed() }) {
            if let zipURL = exportZipURL {
                DocumentExportPicker(
                    url: zipURL,
                    onExported: { exportPickerSaved(to: $0) },
                    onCancelled: { exportPickerCancelled() })
            }
        }
        .sheet(isPresented: $showImportPicker) {
            DocumentImportPicker(
                onImported: { importPickerPicked($0) },
                onCancelled: { importPickerCancelled() })
        }
        .alert("Is Find My OFF?", isPresented: $showFindMyAlert) {
            Button("Find My is OFF — continue") {
                GoldenNuggetEngine.shared.confirmFindMyOff()
                beginRun()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Find My must be OFF before this run. The app cannot read Find My from the device — if it is ON, a restore later in this run will be refused with error 211 after the backup has already run. Turn it off in Settings → your name → Find My → Find My iPhone, then confirm.")
        }
        .onAppear {
            refreshFreeSpace()
        }
        .task {
            await refreshDetectedVersion()
        }
        .onChange(of: methodRaw) { _ in
            refreshFreeSpace()
        }
        .onChange(of: status.unlocked) { _ in
            Task { await refreshDetectedVersion() }
        }
        .overlay {
            if let kind = encryptionPopupKind {
                encryptionPopup(kind: kind)
            }
        }
    }

    // MARK: - State

    /// The selected Apply method (persisted as `methodRaw`).
    /// An unknown stored value falls back to `.normal` — and so does a
    /// stored `.getBackupFile` value from before its UI was removed
    /// (2026-10-31): nothing that can still hold that raw value may
    /// reactivate the method through this view.
    private var method: ApplyMethod {
        let stored = ApplyMethod(rawValue: methodRaw) ?? .normal
        return stored == .getBackupFile ? .normal : stored
    }

    private var hasStagedContent: Bool {
        !selection.staged.isEmpty || !iconStage.staged.isEmpty
            || statusBarSelection.isActive
    }

    /// True when the only staged content is PosterBoard, which general
    /// Apply never delivers (it has its own Apply on the PosterBoard
    /// page). Display only; the run path reports the same pointer in
    /// the log when a PB-only staged set reaches `beginApplyRun`.
    private var isPosterBoardOnlyStaged: Bool {
        !selection.staged.isEmpty
            && selection.staged.allSatisfy { $0 == "pb-tendies" || $0 == "pb-reset" }
            && iconStage.staged.isEmpty && !statusBarSelection.isActive
    }

    /// Product rule (user, 2026-10-24; gate retargeted in build 13
    /// when the old no-backup method was deleted): on iOS 27 the status
    /// bar may only be applied through iOS 27 Partial Restore — the
    /// Normal method must not run it. True exactly when this selection would
    /// do that. An unread version does not block here (no speculation):
    /// the engine's run-layer gate decides on the resolved version.
    private var statusBarBlockedOnNormal27: Bool {
        method == .normal && detectedMajor == 27 && statusBarSelection.isActive
    }

    /// Step 3 (OTA iOS 27, surfacing only): true exactly when the
    /// selected run would carry Disable OTA on a device detected as
    /// iOS 27, through Normal or iOS 27 Partial Restore. Display
    /// only — it gates no run, changes no gate, and says nothing
    /// about whether the daemons end up disabled (not device-proven
    /// on iOS 27; see the note text itself). `selection.staged`
    /// holds feature ids, and "dm-ota" is the Disable OTA feature.
    private var ota27NoteShown: Bool {
        detectedMajor == 27
            && (method == .normal || method == .ios27PartialRestore)
            && selection.staged.contains("dm-ota")
    }

    private var canStart: Bool {
        guard status.unlocked, !running else { return false }
        if statusBarBlockedOnNormal27 { return false }
        switch method {
        case .getBackupFile, .allDataBackup, .restoreAllData:
            // Standalone actions: no tweaks need to be staged.
            // Restore All Data opens the import picker instead of
            // running the engine straight away (see beginRun).
            return true
        case .ios27PartialRestore:
            // The card button already disables this method off iOS 27;
            // this is the same gate at the button, for a method stored
            // before the version was read (or on another iOS) — and an
            // unread version refuses outright (nil is not 27). The
            // domain ban and the PosterBoard refusal are enforced by
            // the engine run, which sees the compiled payloads; the
            // PosterBoard-only staged set is refused here, where the
            // staged set is visible.
            return hasStagedContent && detectedMajor == 27 && !isPosterBoardOnlyStaged
        case .normal:
            return hasStagedContent
        }
    }

    /// Why the run button is disabled, in plain terms, shown under
    /// the button so a first-time user is never left guessing.
    /// Mirrors `canStart` exactly — display only.
    /// Job 4 fase 3E-fix2: LocalizedStringKey (was String) so the
    /// blocker lines go through xcstrings lookup.
    private var blockerText: LocalizedStringKey? {
        guard !canStart, !running else { return nil }
        if !status.unlocked {
            if !status.pairingImported {
                return "Import a pairing file first — the pairing controls are on Home."
            }
            return "Connect the VPN tunnel first — the tunnel status is on Home."
        }
        if statusBarBlockedOnNormal27 {
            return "Status Bar tweaks on iOS 27 can only be applied with iOS 27 Partial Restore — switch the method above to iOS 27 Partial Restore."
        }
        if method == .ios27PartialRestore {
            if detectedMajor == nil {
                return "Could not read this device's iOS version — reconnect the tunnel and try again."
            }
            if detectedMajor != 27 {
                return "This method needs iOS 27 — this device reports iOS \(detectedVersion)."
            }
            if isPosterBoardOnlyStaged {
                return "PosterBoard does not run through iOS 27 Partial Restore — use the PosterBoard page's own Apply for PosterBoard."
            }
        }
        switch method {
        case .getBackupFile, .allDataBackup, .restoreAllData:
            return nil
        case .normal, .ios27PartialRestore:
            if isPosterBoardOnlyStaged {
                return "Stage tweaks first — or use the PosterBoard page's own Apply for PosterBoard."
            }
            return "Stage tweaks first — pick tweaks, icon themes, or status bar overrides on Home, then come back here."
        }
    }

    /// Job 4 fase 3E-fix2: LocalizedStringKey (was String) so the
    /// run button title goes through xcstrings lookup.
    private var runButtonTitle: LocalizedStringKey {
        if running {
            if method == .getBackupFile { return "Getting backup…" }
            if method == .allDataBackup { return "Backing up all data…" }
            if method == .restoreAllData { return "Restoring all data…" }
            return "Applying…"
        }
        switch method {
        case .getBackupFile: return "Get Backup File"
        case .allDataBackup: return "All Data Backup"
        case .restoreAllData: return "Restore All Data"
        default: return "Apply now"
        }
    }

    /// Each card shows its own method's warning text, word for
    /// word as the picker section did. Factual only — what the
    /// method does and what it costs.
    // Job 4 fase 3E: LocalizedStringKey (was String) so the five method
    // warning paragraphs go through xcstrings lookup; Text(String) never did.
    private func methodWarning(for candidate: ApplyMethod) -> LocalizedStringKey {
        switch candidate {
        case .normal:
            return "Takes a protective backup on this phone first, then restores it with your tweaks. iOS only allows the backup when free space is larger than the backup's computed size — if it stops over space, free real space (empty Recently Deleted, restart) and try again."
        case .ios27PartialRestore:
            return "RISKY — iOS 27 Partial Restore builds a legacy partial backup from nothing and restores it WITHOUT pulling a protective backup first. Photos/videos can be lost, and the iPhone can bootloop or brick. Back up the device fully before using this. This method is a diagnostic switch, not a fix, and is expected to fail at the restore step on a real iOS 27 device. It can sign you out of iCloud, and can delete files in your apps and Files. If you lose data, import your All Data Backup zip in Restore All Data to get it back — only what was in that backup will come back."
        case .getBackupFile:
            return "Copies a backup package onto this phone as a safety copy you keep outside any restore. It changes nothing on the phone, but it needs free space while it runs and the package stays in WorkSlop's storage until you delete it. After the pull, WorkSlop zips the package and offers it in Files, so you can keep a copy outside the app."
        case .allDataBackup:
            return "Copies an UNFILTERED backup of this phone — including photos, videos and app data — as a safety copy you keep outside any restore. It changes nothing on the phone, but it can be tens of gigabytes, takes a long time. This can take minutes, even hours, because this is a full backup of your iPhone. iOS only allows the backup when free space is larger than the backup's computed size. It is UNENCRYPTED, so keychain data is skipped and Health data (encrypted-only) is excluded. After the pull, WorkSlop zips the package and offers it in Files."
        case .restoreAllData:
            return "Restores a zip made by All Data Backup, picked in Files. The zip is verified first (All Data marker, made from this iPhone, CameraRoll payloads present) — protective Get Backup File zips are rejected. Restoring REPLACES the Photos on this phone with the backup's Photos, and files created after the backup are NOT deleted (RemoveItemsNotRestored is sent as false). Find My must be OFF, the VPN tunnel must be up, and you must not interrupt the restore."
        }
    }

    /// Major version of the lockdown-read iOS version, or nil when
    /// the device has not answered yet ("not read yet").
    private var detectedMajor: Int? {
        guard let first = detectedVersion.split(separator: ".").first else { return nil }
        return Int(String(first))
    }

    /// True when the version is readable and is not iOS 27: the
    /// iOS-27-only method is disabled on its card in that state. When
    /// the version is not yet readable the option stays enabled — the
    /// engine refuses precisely if it still cannot read it at run
    /// time.
    private var ios27OnlyDisabledByVersion: Bool {
        guard let major = detectedMajor else { return false }
        return major != 27
    }

    /// The method that will actually run, for the preflight: the
    /// selected method's label, plus — for `.normal` — the branch
    /// the version resolves to when it is readable. Display only;
    /// the engine re-checks before running.
    /// Job 4 fase 3D: LocalizedStringKey (was String) so the
    /// template goes through xcstrings lookup; the method label
    /// itself is localised via NSLocalizedString, the branch
    /// suffixes are part of the template keys.
    private var willRunText: LocalizedStringKey {
        let label = NSLocalizedString(method.label, comment: "")
        if method == .normal, let major = detectedMajor {
            return major >= 27
                ? "Will run: \(label) (protective backup)"
                : "Will run: \(label) (partial restore)"
        }
        return "Will run: \(label)"
    }

    /// Job 4 fase 3D: display text for the lockdown-read version,
    /// with the "not read yet" fallback localised (was a hard-coded
    /// English literal inside the Text interpolation).
    private var detectedVersionDisplay: String {
        detectedVersion.isEmpty
            ? NSLocalizedString("not read yet", comment: "")
            : detectedVersion
    }

    /// Job 4 fase 3D: display text for the free-space probe, with
    /// the "unknown" fallback localised (was a hard-coded English
    /// literal inside the Text interpolation).
    private var freeSpaceDisplay: String {
        freeSpaceBytes.map { formattedBytes($0) }
            ?? NSLocalizedString("unknown", comment: "")
    }

    private func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - Preflight snapshots

    private func refreshFreeSpace() {
        freeSpaceBytes = FreeSpaceGuard.containerFreeBytes()
        mediaStoreBytes = FreeSpaceGuard.mediaStoreBytes()
        lastFailureSummary = FreeSpaceGuard.lastFailureSummary()
    }

    private func clearMediaCopies() {
        do {
            _ = try FreeSpaceGuard.clearMediaStore()
            mediaClearError = nil
        } catch {
            mediaClearError = String(format: NSLocalizedString("Could not clear media copies: %@", comment: ""), error.localizedDescription)
        }
        refreshFreeSpace()
    }

    /// The Files picker saved the zip. For Get Backup File,
    /// exporting copies — it does not move — so the result is
    /// the zip still in WorkSlop's storage, and the log line
    /// proves a copy left the app. For All Data only, the Files
    /// copy is the kept copy: the local package + zip are
    /// deleted now (the pull staging in AllDataBackups was
    /// never the kept copy), the freed bytes are logged, and
    /// the result names the Files destination, not local
    /// storage. Get Backup File's local copy is never deleted
    /// by this flow.
    private func exportPickerSaved(to destination: URL) {
        guard let zipURL = exportZipURL else { return }
        exportPickerAnswered = true
        exportZipURL = nil
        showExportPicker = false
        if let packageURL = exportAllDataPackageURL {
            exportAllDataPackageURL = nil
            shareZipURL = nil
            let zipSize = BackupExportStore.size(of: zipURL)
            var freed: Int64 = 0
            var failed = false
            for url in [packageURL, zipURL] {
                let bytes = BackupExportStore.size(of: url)
                do {
                    try FileManager.default.removeItem(at: url)
                    freed += bytes
                } catch {
                    failed = true
                    logLines.append("[WorkSlop] Could not delete local All Data copy \(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
            if failed {
                logLines.append("[WorkSlop] Saved to Files: \(destination.lastPathComponent) — local All Data cleanup was partial (\(formattedBytes(freed)) freed; see the deletion error above).")
            } else {
                logLines.append("[WorkSlop] Saved to Files: \(destination.lastPathComponent) — deleted local All Data package and zip (\(formattedBytes(freed)) freed).")
            }
            result = .allDataExportedToFiles(name: destination.lastPathComponent, size: zipSize, note: allDataPruneNote)
            allDataPruneNote = nil
            return
        }
        logLines.append("[WorkSlop] Saved a copy to Files: \(destination.lastPathComponent)")
        result = .backupExported(name: zipURL.lastPathComponent, size: BackupExportStore.size(of: zipURL))
    }

    /// The Files picker was dismissed without saving. The zip stays
    /// in WorkSlop's storage, so the result is the same shape as a
    /// save — the package is saved, only the Files copy did not
    /// happen — and the log says exactly that. For All Data this
    /// is only a temporary hold: the backup is not in Files yet,
    /// and a copy left in WorkSlop's storage is lost if the app
    /// is removed, so the share item stays available.
    private func exportPickerCancelled() {
        guard let zipURL = exportZipURL else { return }
        exportPickerAnswered = true
        showExportPicker = false
        let wasAllData = exportAllDataPackageURL != nil
        // Root-fix #8: an All Data cancel KEEPS the export state so
        // the Files picker can be re-offered from the result (the
        // share item alone is not a verified export). A Get Backup
        // File cancel still clears it — its local copy is never
        // deleted by any export path, so nothing is at risk.
        if !wasAllData {
            exportZipURL = nil
            exportAllDataPackageURL = nil
        }
        logLines.append("[WorkSlop] Files export cancelled — the zip stays in WorkSlop's storage.")
        if wasAllData {
            logLines.append("[WorkSlop] All Data backup is still local only — it is not in Files yet. Share or save it to Files; it will be lost if the app is removed.")
        }
        result = .backupExported(name: zipURL.lastPathComponent, size: BackupExportStore.size(of: zipURL), note: allDataPruneNote)
    }

    /// Sheet dismissal with no delegate answer (a swipe the delegate
    /// never reported). The delegate always answers first in the
    /// normal flows, so this only covers the gap — a run must never
    /// end with no result at all.
    private func exportPickerDismissed() {
        // Only when the delegate never answered (a swipe the
        // delegate never reported). With the answered flag, a
        // normal cancel no longer double-fires here — which would
        // otherwise log the cancel twice and, for All Data, fight
        // the kept export state the re-offer button relies on.
        if exportZipURL != nil, !exportPickerAnswered { exportPickerCancelled() }
    }

    /// Re-read the device version through lockdown — the same
    /// one-shot read a run makes (`DeviceIdentity.read()` in
    /// `beginApplyRun`). An empty answer leaves the previous value
    /// (or "not read yet") in place instead of inventing one.
    private func refreshDetectedVersion() async {
        let identity = await DeviceIdentity.read()
        guard !identity.version.isEmpty else { return }
        await MainActor.run { detectedVersion = identity.version }
    }

    /// The stored status-bar selection the Status Bar page saved, in
    /// engine shape. Empty (inactive) when the page was never used.
    private var statusBarSelection: StatusBarSelection {
        var loaded = StatusBarSelection()
        if let stored = StatusBarPreferences.storedSelection() {
            loaded.restore(from: stored)
        }
        return loaded
    }

    /// Job 4 fase 3D: LocalizedStringKey (was String) so the
    /// template goes through xcstrings lookup. The 27-branch
    /// template is new; the 26-branch template already existed.
    /// (A pre-existing xcstrings key with "full backup" wording
    /// does NOT match this code's "protective backup" wording and
    /// was never wired — it stays untouched as an orphan.)
    private var routeText: LocalizedStringKey {
        let major = DeviceInfo.iosVersion.major
        if major >= 27 {
            return "This device runs iOS \(major): protective backup → modify → restore, then restart manually."
        }
        return "This device runs iOS \(major): partial (sparse) restore, no wipe."
    }

    /// Job 4 fase 3E-fix: title/detail are LocalizedStringKey (were
    /// String), so preflight rows go through xcstrings lookup.
    /// Numeric details are interpolated keys that fall back to
    /// themselves; BuildSupport display values are existing keys.
    private func preflightRow(_ title: LocalizedStringKey, ok: Bool, detail: LocalizedStringKey?) -> some View {
        HStack {
            Label(title, systemImage: ok ? "checkmark.circle" : "xmark.circle")
                .foregroundStyle(ok ? Color.green : Color.red)
            Spacer()
            if let detail {
                Text(detail).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Run

    /// The run button's entry point. Every method runs straight
    /// away; the RISKY text for iOS 27 Partial Restore is on its card
    /// itself, shown before the method can be chosen.
    private func startApply() {
        guard canStart, !running else { return }
        // Root-fix #2: no run starts without an explicit Find My
        // confirmation — the app cannot read Find My from the device.
        showFindMyAlert = true
    }

    /// Dispatch to the selected method's run. Get Backup File and
    /// All Data Backup are standalone copies, not applies: they
    /// share the running / log / progress machinery but stage
    /// nothing, record no applied tweaks and never show the
    /// restart sheet. Restore All Data opens the import picker
    /// instead of running the engine — the engine only runs once
    /// a zip has been picked.
    private func beginRun() {
        guard canStart, !running else { return }
        switch method {
        case .getBackupFile:
            beginBackupExportRun()
        case .allDataBackup:
            beginAllDataBackupRun()
        case .restoreAllData:
            showImportPicker = true
        default:
            beginApplyRun()
        }
    }

    /// All Data Backup run: same shape as
    /// `beginBackupExportRun` — pull, zip the wrapper, offer it in
    /// Files — but through `engine.allDataBackup`. The wrapper
    /// holds the All Data marker plus the `<udid>/` device
    /// directory, so the zip keeps exactly the shape Restore All
    /// Data verifies.
    private func beginAllDataBackupRun() {
        BackendBootstrap.start()
        running = true
        cancelling = false
        result = nil
        encryptionPopupKind = nil
        shareZipURL = nil
        exportAllDataPackageURL = nil
        allDataPruneNote = nil
        progressPercent = nil
        etaText = ""
        fileStatus = nil
        lastLoggedPercent = -1
        logLines = ["[WorkSlop] All Data Backup started — iOS \(DeviceInfoEx.fullVersion) (\(DeviceInfoEx.buildNumber))",
                    "[WorkSlop] Method: \(ApplyMethod.allDataBackup.label)"]
        installEngineCallbacks()

        let engine = GoldenNuggetEngine.shared
        applyTask = Task {
            let identity = await DeviceIdentity.read()
            let version = identity.version.isEmpty ? DeviceInfoEx.fullVersion : identity.version
            do {
                let (package, pruneNote) = try await engine.allDataBackup(deviceVersion: version)
                let dirSize = BackupExportStore.size(of: package)
                do {
                    let zipURL = try BackupExportZip.zip(package: package)
                    let zipSize = BackupExportStore.size(of: zipURL)
                    await MainActor.run {
                        finishRun()
                        refreshFreeSpace()
                        logLines.append("[100%] Done — all data package saved: \(package.lastPathComponent)")
                        if let pruneNote { logLines.append("[WorkSlop] \(pruneNote)") }
                        logLines.append("[WorkSlop] Zipped package: \(zipURL.lastPathComponent) (\(formattedBytes(zipSize))) — choose where to save it in Files.")
                        allDataPruneNote = pruneNote
                        exportZipURL = zipURL
                        exportAllDataPackageURL = package
                        shareZipURL = zipURL
                        exportPickerAnswered = false
                        showExportPicker = true
                    }
                } catch {
                    let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    await MainActor.run {
                        finishRun()
                        refreshFreeSpace()
                        logLines.append("[100%] Done — all data package saved: \(package.lastPathComponent)")
                        if let pruneNote { logLines.append("[WorkSlop] \(pruneNote)") }
                        logLines.append("[WorkSlop] Could not zip the package: \(message). The directory package stays in WorkSlop's storage.")
                        result = .backupExported(name: package.lastPathComponent, size: dirSize, note: pruneNote)
                    }
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                await MainActor.run {
                    let wasCancelling = cancelling
                    finishRun()
                    refreshFreeSpace()
                    if wasCancelling {
                        result = .cancelled
                    } else {
                        result = .failed(message)
                        encryptionPopupKind = EncryptionFailureKind(message: message)
                    }
                }
            }
        }
    }

    /// The import picker answered with a zip. The URL is
    /// security-scoped: hold access for the whole run and stop
    /// it when the run ends, success or failure — the engine
    /// reads the zip straight from Files, with no tens-of-
    /// gigabytes copy first. Keep WorkSlop in the foreground
    /// for the run.
    private func importPickerPicked(_ url: URL) {
        showImportPicker = false
        importZipURL = url
        importAccessHeld = url.startAccessingSecurityScopedResource()
        if !importAccessHeld {
            logLines.append("[WorkSlop] Restore All Data — could not access the picked file in Files. Pick it again.")
            result = .failed(NSLocalizedString("Could not access the picked file in Files. Pick it again.", comment: ""))
            return
        }
        beginRestoreAllDataRun(zipURL: url)
    }

    private func importPickerCancelled() {
        GoldenNuggetEngine.shared.clearFindMyConfirmation()
        showImportPicker = false
        logLines.append("[WorkSlop] Restore All Data — no file picked, nothing was restored.")
    }

    private func stopImportAccess() {
        if importAccessHeld, let url = importZipURL {
            url.stopAccessingSecurityScopedResource()
        }
        importAccessHeld = false
        importZipURL = nil
    }

    private func beginRestoreAllDataRun(zipURL: URL) {
        BackendBootstrap.start()
        running = true
        cancelling = false
        result = nil
        encryptionPopupKind = nil
        progressPercent = nil
        etaText = ""
        fileStatus = nil
        lastLoggedPercent = -1
        logLines = ["[WorkSlop] Restore All Data started — iOS \(DeviceInfoEx.fullVersion) (\(DeviceInfoEx.buildNumber))",
                    "[WorkSlop] Method: \(ApplyMethod.restoreAllData.label)",
                    "[WorkSlop] Picked file: \(zipURL.lastPathComponent)"]
        installEngineCallbacks()

        let engine = GoldenNuggetEngine.shared
        applyTask = Task {
            do {
                try await engine.restoreAllData(zipURL: zipURL)
                await MainActor.run {
                    finishRun()
                    refreshFreeSpace()
                    stopImportAccess()
                    logLines.append("[100%] Done — the device confirmed the restore. Restart your iPhone manually.")
                    result = .restoredAllData
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                await MainActor.run {
                    let wasCancelling = cancelling
                    finishRun()
                    refreshFreeSpace()
                    stopImportAccess()
                    if wasCancelling {
                        result = .cancelled
                    } else {
                        result = .failed(message)
                        encryptionPopupKind = EncryptionFailureKind(message: message)
                    }
                }
            }
        }
    }

    private func beginBackupExportRun() {
        // Make sure the connection bootstrap has had its chance: it
        // is a no-op when the core is already up.
        BackendBootstrap.start()
        running = true
        cancelling = false
        result = nil
        encryptionPopupKind = nil
        shareZipURL = nil
        exportAllDataPackageURL = nil
        allDataPruneNote = nil
        progressPercent = nil
        etaText = ""
        fileStatus = nil
        lastLoggedPercent = -1
        logLines = ["[WorkSlop] Get Backup File started — iOS \(DeviceInfoEx.fullVersion) (\(DeviceInfoEx.buildNumber))",
                    "[WorkSlop] Method: \(ApplyMethod.getBackupFile.label)"]
        installEngineCallbacks()

        let engine = GoldenNuggetEngine.shared
        applyTask = Task {
            // Same version source as an apply run: lockdown first,
            // this phone's system version as the fallback.
            let identity = await DeviceIdentity.read()
            let version = identity.version.isEmpty ? DeviceInfoEx.fullVersion : identity.version
            do {
                let package = try await engine.getBackupFile(deviceVersion: version)
                let dirSize = BackupExportStore.size(of: package)
                // Zip first, then offer the zip in Files. The
                // directory package is never deleted by this flow —
                // it stays, and so does the zip, whatever the user
                // picks in the picker.
                do {
                    let zipURL = try BackupExportZip.zip(package: package)
                    let zipSize = BackupExportStore.size(of: zipURL)
                    await MainActor.run {
                        finishRun()
                        refreshFreeSpace()
                        logLines.append("[100%] Done — backup package saved: \(package.lastPathComponent)")
                        logLines.append("[WorkSlop] Zipped package: \(zipURL.lastPathComponent) (\(formattedBytes(zipSize))) — choose where to save it in Files.")
                        // The result waits for the picker: it is set
                        // by its saved / cancelled callback, never here.
                        exportZipURL = zipURL
                        exportAllDataPackageURL = nil
                        shareZipURL = zipURL
                        exportPickerAnswered = false
                        showExportPicker = true
                    }
                } catch {
                    let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    await MainActor.run {
                        finishRun()
                        refreshFreeSpace()
                        logLines.append("[100%] Done — backup package saved: \(package.lastPathComponent)")
                        logLines.append("[WorkSlop] Could not zip the package: \(message). The directory package stays in WorkSlop's storage.")
                        result = .backupExported(name: package.lastPathComponent, size: dirSize)
                    }
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                await MainActor.run {
                    let wasCancelling = cancelling
                    finishRun()
                    refreshFreeSpace()
                    if wasCancelling {
                        result = .cancelled
                    } else {
                        result = .failed(message)
                        encryptionPopupKind = EncryptionFailureKind(message: message)
                    }
                }
            }
        }
    }

    private func beginApplyRun() {
        guard canStart, !running else { return }
        // Make sure the connection bootstrap has had its chance: it
        // is a no-op when the core is already up.
        BackendBootstrap.start()

        let runMethod = method
        let input = GNSelectionBuilder.build(staged: selection.staged)
        let iconBuild = WebClipPayloads.build(staged: iconStage.staged)
        running = true
        cancelling = false
        result = nil
        encryptionPopupKind = nil
        progressPercent = nil
        etaText = ""
        fileStatus = nil
        lastLoggedPercent = -1
        logLines = ["[WorkSlop] Apply started — iOS \(DeviceInfoEx.fullVersion) (\(DeviceInfoEx.buildNumber))"]
        if runMethod != .normal {
            logLines.append("[WorkSlop] Method: \(runMethod.label)")
        }
        for name in input.tendieFailures {
            logLines.append("[WorkSlop] Skipped unreadable .tendies file: \(name)")
        }
        for skip in input.tendieLimitSkips {
            logLines.append("[WorkSlop] Skipped .tendies file: \(skip)")
        }
        // PosterBoard is still offered — on its own page — it just
        // never rides general Apply, so it gets its own dropped line
        // instead of the generic "no longer offered" wording.
        let droppedPB = input.droppedFeatureIDs.filter { $0 == "pb-tendies" || $0 == "pb-reset" }
        if !droppedPB.isEmpty {
            logLines.append("[WorkSlop] PosterBoard is not delivered by general Apply — use the PosterBoard page's own Apply (\(droppedPB.joined(separator: ", "))).")
        }
        let droppedOther = input.droppedFeatureIDs.filter { $0 != "pb-tendies" && $0 != "pb-reset" }
        if !droppedOther.isEmpty {
            logLines.append("[WorkSlop] Not delivered (no longer offered): \(droppedOther.joined(separator: ", "))")
        }
        if !iconBuild.payloads.isEmpty {
            logLines.append("[WorkSlop] Icon themes: \(iconBuild.payloads.count / 2) web clip(s) ride this apply.")
        }
        for name in iconBuild.skipped {
            logLines.append("[WorkSlop] Icon theme skipped (pack artwork unreadable): \(name)")
        }
        let statusBar = statusBarSelection
        guard input.mappedFeatures > 0 || !iconBuild.payloads.isEmpty || statusBar.isActive else {
            running = false
            result = .failed(NSLocalizedString("Nothing deliverable is staged — none of the staged tweaks exist in the current engine and no icon theme could be built. Unstage them and pick from the current list.", comment: ""))
            return
        }
        let engine = GoldenNuggetEngine.shared
        installEngineCallbacks()

        applyTask = Task {
            // The engine wants the device's own version line: read it
            // from lockdownd when the connection is up, and fall back
            // to this phone's system version (the device IS this
            // phone) when it is not.
            let identity = await DeviceIdentity.read()
            let version = identity.version.isEmpty ? DeviceInfoEx.fullVersion : identity.version
            let isIPhone = identity.productType.isEmpty
                ? DeviceStatus.model.hasPrefix("iPhone")
                : identity.isIPhone
            do {
                switch runMethod {
                case .normal:
                    try await engine.applyTweaks(selection: input.selection,
                                                 posterBoard: input.posterBoard,
                                                 statusBar: statusBar,
                                                 deviceVersion: version,
                                                 isIPhone: isIPhone,
                                                 extraPayloads: iconBuild.payloads)
                case .ios27PartialRestore:
                    try await engine.applyIOS27PartialRestore(selection: input.selection,
                                                              posterBoard: input.posterBoard,
                                                              statusBar: statusBar,
                                                              deviceVersion: version,
                                                              isIPhone: isIPhone,
                                                              extraPayloads: iconBuild.payloads)
                case .getBackupFile:
                    // Unreachable: beginRun routes Get Backup File
                    // to beginBackupExportRun, never here.
                    throw GoldenNuggetError("Get Backup File does not run through the apply path.")
                case .allDataBackup:
                    // Unreachable: beginRun routes All Data Backup
                    // to beginAllDataBackupRun, never here.
                    throw GoldenNuggetError("All Data Backup does not run through the apply path.")
                case .restoreAllData:
                    // Unreachable: beginRun routes Restore All Data
                    // to the import picker, never here.
                    throw GoldenNuggetError("Restore All Data does not run through the apply path.")
                }
                await MainActor.run {
                    finishRun()
                    // Record what this run put on the device — the
                    // data Remove Tweaks works from. Dropped features
                    // and the PosterBoard items are not tweaks left on
                    // the device for Remove Tweaks: the reset action
                    // removes rather than installs, and tendies
                    // wallpapers are managed on the PosterBoard page
                    // (its files list and its reset). Recording either
                    // one left an entry no removal could ever clear.
                    AppliedTweaksStore.recordApply(
                        featureIDs: Array(selection.staged
                            .subtracting(input.droppedFeatureIDs)
                            .subtracting(["pb-reset", "pb-tendies"])),
                        statusBarActive: statusBar.isActive,
                        iconBundleIDs: iconStage.staged.map(\.bundleID),
                        pairingFingerprint: PairingStore.fingerprint)
                    logLines.append("[100%] Done — the engine finished and the device confirmed.")
                    result = .succeeded
                    showRestartSheet = true
                    refreshFreeSpace()
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                await MainActor.run {
                    let wasCancelling = cancelling
                    finishRun()
                    refreshFreeSpace()
                    if wasCancelling {
                        result = .cancelled
                    } else {
                        result = .failed(message)
                        encryptionPopupKind = EncryptionFailureKind(message: message)
                    }
                }
            }
        }
    }

    /// Wire the engine's log / progress / ETA callbacks into this
    /// view's state. Shared by every run (applies and Get Backup
    /// File alike); `finishRun` clears them again.
    private func installEngineCallbacks() {
        let engine = GoldenNuggetEngine.shared
        engine.onLog = { line in
            DispatchQueue.main.async {
                logLines.append(line)
            }
        }
        engine.onProgress = { percent in
            DispatchQueue.main.async {
                if percent.isNaN {
                    progressPercent = nil
                } else {
                    progressPercent = percent
                    let pct = Int(percent)
                    if pct != lastLoggedPercent {
                        lastLoggedPercent = pct
                        logLines.append("[\(pct)%]")
                    }
                }
            }
        }
        engine.onEta = { eta in
            DispatchQueue.main.async { etaText = eta }
        }
        engine.onFileStatus = { status in
            DispatchQueue.main.async {
                fileStatus = status
            }
        }
    }

    /// Sets the engine's cancel flag. The run stops at the engine's
    /// next checkpoint and the awaiting call throws, which lands in
    /// the cancelled result — the button does not fake an instant stop.
    private func cancelApply() {
        guard running, !cancelling else { return }
        cancelling = true
        logLines.append("[WorkSlop] Cancel requested — the engine stops at its next checkpoint…")
        GoldenNuggetEngine.shared.requestCancel()
    }

    private func finishRun() {
        applyTask = nil
        running = false
        cancelling = false
        let engine = GoldenNuggetEngine.shared
        engine.onLog = nil
        engine.onProgress = nil
        engine.onEta = nil
        engine.onFileStatus = nil
    }

    // MARK: - Backup-encryption failure popup

    /// Which backup-encryption preflight failure a run died on.
    /// Detected from the engine error's text: the preflight throws
    /// GoldenNuggetError with these exact phrases (Diagnostics.swift).
    /// Any other failure message yields nil — the popup never fires
    /// for unrelated failures.
    private enum EncryptionFailureKind {
        case enabled
        case unreadable

        init?(message: String) {
            if message.contains("Encrypt local backup\" turned on") {
                self = .enabled
            } else if message.contains("Could not read the backup-encryption state") {
                self = .unreadable
            } else {
                return nil
            }
        }

        var title: String {
            switch self {
            case .enabled: return "Encrypted Backup — Apply Stopped"
            case .unreadable: return "Backup Setting Unreadable — Apply Stopped"
            }
        }

        var body: String {
            switch self {
            case .enabled:
                return "This iPhone has “Encrypt local backup” turned ON. WorkSlop cannot apply while it is on.\n\nPlug this iPhone into a computer, open Finder (Mac) or iTunes / Apple Devices (Windows) → Backups, turn OFF “Encrypt local backup”, enter the backup password when asked, then run Apply again."
            case .unreadable:
                return "WorkSlop could not read this iPhone's backup-encryption setting.\n\nCheck the VPN tunnel, make sure the iPhone is unlocked and awake, then run again. If the setting becomes readable and encryption is on, turn “Encrypt local backup” OFF on a computer first (Finder / iTunes / Apple Devices → Backups)."
            }
        }
    }

    /// Full-screen popup with big text, shown only for a
    /// backup-encryption failure. Testers do not read the log, so
    /// the remedy is here, large, with one dismiss button. The
    /// full error text stays in the Result section and the log.
    private func encryptionPopup(kind: EncryptionFailureKind) -> some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(kind.title)
                        .font(.largeTitle.weight(.bold))
                    Text(kind.body)
                        .font(.title3)
                    Button("I Understand") {
                        encryptionPopupKind = nil
                    }
                    .buttonStyle(.borderedProminent)
                    .font(.title3)
                    .frame(maxWidth: .infinity)
                }
                .padding(24)
            }
            .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 20))
            .padding(24)
        }
        .accessibilityIdentifier("encryption-popup")
    }
}
