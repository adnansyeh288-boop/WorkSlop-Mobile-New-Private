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

    var body: some View {
        List {
            Section {
                PosterBoardActionsView()
            } header: {
                Text("PosterBoard Apply & Remove")
            } footer: {
                Text("PosterBoard runs through a protective backup and restore, on iOS 26 and 27. It never rides general Apply.")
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

// MARK: - PosterBoard's own Apply and Remove (PosterBoard fix, 2026-10-24)
//
// Two menus, both in the PosterBoard area (this page and the PosterBoard
// tweak list), both running the dedicated `applyPosterBoardOnly` engine
// entry through the original Nugget backup/restore method — never
// general Apply, never iOS 27 Partial Restore, never AirLift.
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
            Text("Delivers what is staged, through a protective backup and restore. Reboot the device when it finishes.")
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
