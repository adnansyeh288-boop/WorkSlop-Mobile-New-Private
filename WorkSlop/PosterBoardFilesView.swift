import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Import-first PosterBoard file management: the user brings
/// .tendies files; the engine's PosterBoard stage delivers them
/// through the PosterBoard page's own Apply (below), never through
/// general Apply. Plain table, no animation behind the content.
struct PosterBoardFilesView: View {
    @State private var importing = false
    @State private var note: String?
    @State private var files: [String] = TendiesStore.list(kind: "Tendies")
    @State private var photoItem: PhotosPickerItem?
    @State private var generating = false

    var body: some View {
        List {
            Section {
                PosterBoardActionsView()
            } header: {
                Text("PosterBoard Apply & Remove")
            } footer: {
                Text("Wallpapers apply directly through AirCard (iOS 26.6.1–27.2 beta 2). Reset/Remove still uses WorkSlop's backup/restore code. It never rides general Apply.")
            }

            Section {
                Button("Import PosterBoard file (.tendies)") { importing = true }
                    .accessibilityIdentifier("pb-import")
                if files.isEmpty {
                    Text("Nothing imported. PosterBoard delivers nothing until at least one .tendies is here.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(files, id: \.self) { name in
                        Label(name, systemImage: "doc")
                            .font(.footnote)
                    }
                    .onDelete { offsets in
                        TendiesStore.delete(at: offsets, from: files, kind: "Tendies")
                        files = TendiesStore.list(kind: "Tendies")
                    }
                }
            } header: {
                Text("PosterBoard (.tendies)")
            } footer: {
                Text("Imported files ride the PosterBoard page's own Apply when the Tendies toggle is staged. One apply carries at most 5 files and 10 descriptors in total — files past the limit stay here for a later apply and are named in the apply log.")
            }

            Section {
                Text("A flat, iOS 18-style lock screen: a square photo poster forced flat at the bottom of the lock screen, sitting past the fluid glass line instead of blending into it. No glass, no depth tricks — just the photo, square, at the bottom.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("How to get it: use Generate from photo below. Your photo is centre-cropped to a square and forced to the bottom when the .tendies is built. A .tendies file you import by hand is different: it applies exactly as it was made, with no forcing — that one stays normal.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("iOS 18 Flat Lock Screen")
            }

            Section {
                PhotosPicker(selection: $photoItem, matching: .images) {
                    Label("Choose photo", systemImage: "photo")
                }
                .accessibilityIdentifier("pb-photo-picker")
                Button("Generate .tendies (square at bottom)") { generateFromPhoto() }
                    .accessibilityIdentifier("pb-generate")
                    .disabled(photoItem == nil || generating)
                if generating {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Generating — rendering the square and packing the tendies.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Generate from photo")
            } footer: {
                Text("The photo is centre-cropped to a square, packed as a .tendies file, and listed above with the imports. It then applies exactly like an imported file: stage the Tendies toggle and use Apply PosterBoard. The square is forced to the bottom of the lock screen; what shows above it is what a device test will confirm.")
            }

            if let note {
                Section {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(LocalizedStringKey("PosterBoard Files"))
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [UTType(filenameExtension: "tendies") ?? .data],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                var imported = 0
                for url in urls {
                    guard url.pathExtension.lowercased() == "tendies" else { continue }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    if TendiesStore.save(url: url, kind: "Tendies") { imported += 1 }
                }
                files = TendiesStore.list(kind: "Tendies")
                note = imported > 0
                    ? String(format: NSLocalizedString("Imported %lld .tendies file(s). Stage the Tendies toggle, then use Apply PosterBoard above.", comment: ""), imported)
                    : NSLocalizedString("Nothing imported - this table takes .tendies only.", comment: "")
            case .failure:
                note = NSLocalizedString("Import cancelled.", comment: "")
            }
        }
    }

    /// Photo → square → .tendies, off the main thread: the render,
    /// the descriptor build and the zip all run in the task, and only
    /// the list refresh and the note touch the UI afterwards.
    private func generateFromPhoto() {
        guard let item = photoItem, !generating else { return }
        generating = true
        Task {
            defer { generating = false }
            do {
                guard let image = await item.loadAirCardImage() else {
                    throw GoldenNuggetError("The picked photo could not be loaded.")
                }
                let name = try PosterBoardPhotoTendie.generate(from: image)
                files = TendiesStore.list(kind: "Tendies")
                note = String(format: NSLocalizedString("Generated %@. Stage the Tendies toggle, then use Apply PosterBoard above.", comment: ""), name)
            } catch {
                note = String(format: NSLocalizedString("Generate failed: %@", comment: ""), error.localizedDescription)
            }
        }
    }
}

// MARK: - Tendies store (PosterBoard imports)

enum TendiesStore {
    static func dir(kind: String) -> URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(kind, isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func list(kind: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: dir(kind: kind).path))?.sorted() ?? []
    }

    static func save(url: URL, kind: String) -> Bool {
        // No import-time cap: imports are never refused; the
        // engine decides how much rides one apply.
        let dest = dir(kind: kind).appendingPathComponent(url.lastPathComponent)
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: url, to: dest)
            return true
        } catch {
            return false
        }
    }

    static func urls(kind: String) -> [URL] {
        list(kind: kind).map { dir(kind: kind).appendingPathComponent($0) }
    }

    static func delete(at offsets: IndexSet, from files: [String], kind: String) {
        for i in offsets {
            try? FileManager.default.removeItem(at: dir(kind: kind).appendingPathComponent(files[i]))
        }
    }
}

// MARK: - PosterBoard's own Apply and Remove (routed 2026-10-31)
//
// Two menus, both in the PosterBoard area (this page and the PosterBoard
// tweak list). Routing since 2026-10-31 (user order): wallpaper tendies
// go DIRECTLY through the AirCard channel (`PosterBoardAirlift`, ported
// from the forked AirCard-iOS repo), gated to iOS 26.6.1–27.2 beta 2 —
// never general Apply, never iOS 27 Partial Restore, never backup/restore.
// Reset/Remove has no AirCard equivalent in the fork, so it stays on
// WorkSlop's existing backup/restore code, unchanged (user order
// 2026-10-31: current WorkSlop code can do Remove, leave it alone).
//
// Apply keeps the staged-toggle selection model (D1): it runs exactly
// what is staged — `pb-tendies` (imported .tendies, capped) and/or
// `pb-reset` (all three selective modes). A combined staged selection
// keeps the engine's compile-order rule: reset beats tendies, never
// mixed in one run.
//
// Remove is a separate menu with its own mode multi-select (D3/D4):
// it runs a selective-reset selection only — never `fullReset`, which
// stays engine-dead with zero UI setters (D2). Its confirmation names
// the subtrees and says plainly that it clears everything in them,
// including stock descriptors, and that per-wallpaper removal is
// impossible (delivered descriptors are randomised, no delivered-ID
// record exists). It writes nothing to `AppliedTweaksStore` and never
// touches general Remove Tweaks, which already excludes PosterBoard.
struct PosterBoardActionsView: View {
    @EnvironmentObject private var selection: SelectionStore
    @EnvironmentObject private var status: StatusStore

    @State private var running = false
    @State private var outcome: String?
    @State private var outcomeIsError = false
    @State private var confirmingReset = false
    /// Root-fix #2: the staged PosterBoard apply waiting on the
    /// Find My confirmation alert. Nil when no apply is pending.
    @State private var pendingApply: PendingPosterBoardRun?
    /// Root-fix #2: same shape for the reset path is unnecessary —
    /// its own dialog arms the confirmation (see below).
    private struct PendingPosterBoardRun {
        let selection: PosterBoardSelection
        let successNote: String
        let notes: [String]
    }
    @State private var resetModes: Set<PosterBoardResetMode> = Set(PosterBoardResetMode.allCases)
    @State private var runTask: Task<Void, Never>?

    private var tendiesStaged: Bool { selection.isOn("pb-tendies") }
    private var resetStaged: Bool { selection.isOn("pb-reset") }
    private var posterBoardStaged: Bool { tendiesStaged || resetStaged }

    // Job 4 fase 3E: LocalizedStringKey (was String). Each part is
    // localised first via NSLocalizedString, then joined as the %@
    // argument of the "Staged: %@." template.
    private var applySummary: LocalizedStringKey {
        var parts: [String] = []
        if tendiesStaged {
            parts.append(String(format: NSLocalizedString("%lld imported .tendies file(s)", comment: ""), TendiesStore.list(kind: "Tendies").count))
        }
        if resetStaged { parts.append(NSLocalizedString("Reset PosterBoard (all three areas)", comment: "")) }
        if parts.isEmpty {
            return "Nothing staged. Stage Tendies wallpapers and/or Reset PosterBoard above first."
        }
        return "Staged: \(parts.joined(separator: "; "))."
    }

    // Job 4 fase 3E: mode names/details localised at build time, so
    // the alert template that embeds resetDetail shows them translated.
    // rawValue/detail themselves are NOT renamed (they stay the mode ids).
    private var resetDetail: String {
        resetModes.sorted(by: { $0.rawValue < $1.rawValue })
            .map { "\(NSLocalizedString($0.rawValue, comment: "")) — \(NSLocalizedString($0.detail, comment: ""))" }
            .joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // MARK: Apply
            Text("Apply PosterBoard")
                .font(.headline)
            Text("Wallpapers deliver directly through AirCard (iOS 26.6.1–27.2 beta 2). A staged reset still goes through backup/restore. Reboot the device when it finishes if the respring did not pick the change up.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text(applySummary)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button("Apply PosterBoard") { runApply() }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("pb-apply")
                .disabled(!status.unlocked || running || !posterBoardStaged)
            if !status.unlocked {
                Text("Connect first: import the pairing file and open the VPN tunnel (same gate as Apply).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Divider()

            // MARK: Remove (selective reset)
            Text("Remove PosterBoard wallpapers")
                .font(.headline)
            Text("Clears the areas below from the PosterBoard store. This is a reset, not per-wallpaper removal: it clears all descriptors in the selected areas, including stock wallpapers, and PosterBoard rebuilds its index from what remains after a reboot.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            ForEach(PosterBoardResetMode.allCases) { mode in
                Toggle(isOn: Binding(
                    get: { resetModes.contains(mode) },
                    set: { on in
                        if on { resetModes.insert(mode) } else { resetModes.remove(mode) }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(LocalizedStringKey(mode.rawValue))
                        Text(LocalizedStringKey(mode.detail))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("pb-reset-mode-\(mode.rawValue)")
            }
            Button("Remove PosterBoard wallpapers", role: .destructive) {
                confirmingReset = true
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("pb-remove")
            .disabled(!status.unlocked || running || resetModes.isEmpty)
            if resetModes.isEmpty {
                Text("Select at least one area to clear.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if running {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Running — progress is on the Log page.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Cancel") { GoldenNuggetEngine.shared.requestCancel() }
                        .font(.footnote)
                }
            }
            if let outcome {
                Text(outcome)
                    .font(.footnote)
                    .foregroundStyle(outcomeIsError ? .red : .secondary)
            }
        }
        .alert("Remove PosterBoard wallpapers?", isPresented: $confirmingReset) {
            Button("Remove", role: .destructive) {
                // Root-fix #2: this dialog is the explicit Find My
                // confirmation for the reset run.
                GoldenNuggetEngine.shared.confirmFindMyOff()
                runReset()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This clears ALL descriptors in these areas, including stock wallpapers — not just wallpapers this app delivered:\n\(resetDetail)\n\nPosterBoard rebuilds its index from what remains after a reboot. Per-wallpaper removal is not possible: delivered descriptors are randomised and no record maps them back to packs.\n\nFind My must be OFF — the app cannot read Find My from the device, and if it is ON the restore will be refused with error 211 after the work has already run.")
        }
        .alert("Is Find My OFF?", isPresented: Binding(
            get: { pendingApply != nil },
            set: { if !$0 { pendingApply = nil } })) {
            Button("Find My is OFF — continue") {
                GoldenNuggetEngine.shared.confirmFindMyOff()
                if let pending = pendingApply {
                    pendingApply = nil
                    startRun(pending.selection, successNote: pending.successNote,
                             notes: pending.notes)
                }
            }
            Button("Cancel", role: .cancel) { pendingApply = nil }
        } message: {
            Text("Find My must be OFF before this run. The app cannot read Find My from the device — if it is ON, a restore later in this run will be refused with error 211 after the backup has already run. Turn it off in Settings → your name → Find My → Find My iPhone, then confirm.")
        }
    }

    private func runApply() {
        let build = GNSelectionBuilder.buildPosterBoard(staged: selection.staged)
        guard build.selection.isActive else {
            outcome = NSLocalizedString("Nothing staged to apply — stage Tendies wallpapers and/or Reset PosterBoard first.", comment: "")
            outcomeIsError = true
            return
        }
        var notes: [String] = []
        for name in build.tendieFailures { notes.append(String(format: NSLocalizedString("Skipped unreadable .tendies file: %@", comment: ""), name)) }
        for skip in build.tendieLimitSkips { notes.append(String(format: NSLocalizedString("Skipped .tendies file: %@", comment: ""), skip)) }
        // Reset takes precedence in `PosterBoard.compile` (reset modes
        // return before tendies are compiled), so a combined staged
        // selection delivers the reset only — say so up front rather
        // than letting the success note imply new wallpapers landed.
        let hasReset = !build.selection.resetModes.isEmpty
        if hasReset && !build.selection.tendies.isEmpty {
            notes.insert(NSLocalizedString("Reset takes precedence: the tendies in this run are not delivered — run Apply again with Reset unstaged to deliver them.", comment: ""), at: 0)
        }
        let successNote = hasReset
            ? NSLocalizedString("PosterBoard areas cleared — reboot the device, then PosterBoard rebuilds from what remains.", comment: "")
            : NSLocalizedString("PosterBoard applied — reboot the device so the store picks the new wallpapers up.", comment: "")
        // Root-fix #2: no run starts without an explicit Find My
        // confirmation — the app cannot read Find My from the device.
        pendingApply = PendingPosterBoardRun(selection: build.selection,
                                              successNote: successNote, notes: notes)
    }

    private func runReset() {
        var reset = PosterBoardSelection()
        reset.resetModes = resetModes
        startRun(reset, successNote: NSLocalizedString("PosterBoard areas cleared — reboot the device, then PosterBoard rebuilds from what remains.", comment: ""),
                 notes: [])
    }

    private func startRun(_ pbSelection: PosterBoardSelection,
                          successNote: String, notes: [String]) {
        guard !running else { return }
        BackendBootstrap.start()
        running = true
        outcome = nil
        outcomeIsError = false
        runTask = Task {
            let identity = await DeviceIdentity.read()
            let version = identity.version.isEmpty ? DeviceInfoEx.fullVersion : identity.version
            do {
                // Routing (user order 2026-10-31): wallpaper tendies go
                // DIRECTLY through the AirCard channel (PosterBoardAirlift),
                // never through backup/restore. Reset/Remove has no AirCard
                // equivalent in the fork, so it stays on WorkSlop's existing
                // backup/restore code, unchanged — as does any run carrying
                // a video plan or a full reset, which the AirCard port does
                // not implement. A tendies run outside the AirCard gate
                // (iOS 26.6.1–27.2 beta 2) is refused, not silently rerouted
                // to the old path: "only" means only.
                if !pbSelection.tendies.isEmpty
                    && pbSelection.resetModes.isEmpty
                    && pbSelection.video == nil
                    && !pbSelection.fullReset {
                    try await PosterBoardAirlift.apply(
                        tendies: pbSelection.tendies,
                        deviceVersion: version,
                        deviceBuild: DeviceInfoEx.buildNumber,
                        log: { AppLog.write($0) })
                    await MainActor.run {
                        running = false
                        outcome = ([NSLocalizedString(
                            "PosterBoard applied via AirCard — open Lock Screen settings or long-press the lock screen to choose the new wallpaper.", comment: "")]
                            + notes).joined(separator: " ")
                        outcomeIsError = false
                    }
                    return
                }
                try await GoldenNuggetEngine.shared.applyPosterBoardOnly(pbSelection, deviceVersion: version)
                await MainActor.run {
                    running = false
                    outcome = ([successNote] + notes).joined(separator: " ")
                    outcomeIsError = false
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                await MainActor.run {
                    running = false
                    outcome = ([message] + notes).joined(separator: " ")
                    outcomeIsError = true
                }
            }
        }
    }
}
