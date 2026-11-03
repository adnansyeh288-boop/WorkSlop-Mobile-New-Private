import SwiftUI

/// Settings: version/device info, credits, license.
/// Language lives on Home (job 4, user order 2026-10-27), not here:
/// see AppLanguage. Localizable.xcstrings carries the translations.
struct SettingsView: View {
    /// Mirrors `SkipSetupSettings.shared` (an @AppStorage flag with no
    /// observable publisher the row could bind to); the toggle writes
    /// through `setSkipSetup`, the flag's own setter.
    @State private var skipSetupEnabled = SkipSetupSettings.shared.skipSetupEnabled
    @State private var mediaStoreBytes: Int64 = 0
    @State private var containerFree: Int64?
    @State private var showClearMediaConfirmation = false
    @State private var lastFreedText: String?
    @State private var clearErrorText: String?

    var body: some View {
        ZStack {
            SkyBackground()
            List {
                Section {
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
                LabeledContent("This device's iOS", value: DeviceInfoEx.fullVersion)
                LabeledContent("Build", value: DeviceInfoEx.buildNumber)
                LabeledContent("Build support", value: NSLocalizedString(BuildSupport.currentDisplayText, comment: ""))
                Text("iOS 26: Partial restore (sparse restore, no wipe). iOS 27: a protective backup of all data is taken first, the tweaks are injected into it, and the modified backup is restored.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("A running restore cannot be cancelled mid-flight. If it stalls, turn off the VPN tunnel, then force-restart (Volume Up, Volume Down, hold Side button).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("This app cannot reboot your iPhone. After an apply you restart manually.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Info")
            }

            Section {
                LabeledContent("iOS 16", value: "Full access")
                Text("16.0 (20A362) – 16.7.16 (20H392).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                LabeledContent("iOS 17", value: "Full access")
                Text("17.0 (21A329) – 17.7.x (~21H221).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                LabeledContent("iOS 18", value: "Full access")
                Text("18.0 (22A3354) – 18.7.x (22H20 – 22H384).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                LabeledContent("iOS 26", value: "Full access")
                Text("26.0 (23A341, preinstall 23A330) – 26.7.2 (23H128), including 26.6.1 (23G83), 26.6.2 (23G90), 26.7 (23H24), 26.7.1 (23H30).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                LabeledContent("iOS 27.0 – 27.0.1", value: "Potential Supported")
                Text("27.0 (24A437), 27.0.1 (24A446). Adjusted per WorkSlop's iOS 27 gates.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                LabeledContent("iOS 27.2 beta 1 – beta 2", value: "Partially Supported")
                Text("Beta 1 (24B5084k), beta 2 (24B5089g).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                LabeledContent("iOS 27.2 beta 3 and later", value: "Patched")
                Text("AirCard channel closed; PosterBoard via AirCard is blocked.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("Per-feature blocks still apply — for example, PosterBoard via AirCard runs only on iOS 26.6.1 – 27.2 beta 2. This app itself requires iOS 26.0 or later to install; lines below 26 describe the support scope.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Supported iOS")
            }

            Section {
                Toggle("Skip Setup", isOn: $skipSetupEnabled)
                    .onChange(of: skipSetupEnabled) { _, newValue in
                        SkipSetupSettings.shared.setSkipSetup(newValue)
                    }
                Text("When on, every apply also writes the two skip-setup files, ahead of the tweaks, so the device skips the Setup Assistant screens after a restore. On by default — the same default as the reference.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Apply")
            }

            Section {
                LabeledContent("Developer", value: "adnan.120hz")
                Link("TikTok @adnan.120hz", destination: URL(string: "https://www.tiktok.com/@adnan.120hz")!)
                Text("Beta testers: rfrz1d_, Davy, uggtx, Fayaz, alfndv1")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("iOS 18 icon pack: catwithabaloon (v2.0)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Credits")
            }

            Section {
                Text("WorkSlop Mobile is free software, licensed under the GNU Affero General Public License v3.0 or later.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Link("Read the full license (AGPL-3.0)",
                     destination: URL(string: "https://www.gnu.org/licenses/agpl-3.0.html")!)
                Text("Upstream licenses — what each part of this app runs under, and what it does:")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                LabeledContent("Normal method engine (iOS 27)", value: "AGPL-3.0")
                Text("The iOS 27 apply path: protective backup, modified restore, plus WorkSlop's own SQLite root logging on top.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                LabeledContent("PosterBoard Apply, passcode themes, wallet skins", value: "MIT")
                Text("Ported from the AirCard-iOS fork: PosterBoard flashing over AirLift, the passcode theme slicer, and wallet skins.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                LabeledContent("PosterBoard backup/restore", value: "AGPL-3.0")
                Text("The PosterBoard backup and restore path, ported from upstream.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                LabeledContent("Photo to .tendies format", value: "MIT")
                Text("The .tendies pack layout the photo generator writes follows the open-source CAPlayground editor's export format.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("Everything else in this app is WorkSlop's own code, under the app's AGPL-3.0 above.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("License")
            }

            Section {
                LabeledContent("Media copies held by WorkSlop",
                               value: formatBytes(mediaStoreBytes))
                LabeledContent("Free space on this iPhone",
                               value: containerFree.map { formatBytes($0) } ?? "unknown")
                Text("These are safety copies of photos and videos WorkSlop pulled during earlier applies. The originals stay on the phone — clearing only removes WorkSlop's copies, and frees space the iOS 27 backup check counts.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let lastFreedText {
                    Text(lastFreedText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let clearErrorText {
                    Text(clearErrorText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Button("Clear media copies", role: .destructive) {
                    showClearMediaConfirmation = true
                }
                .disabled(mediaStoreBytes == 0)
            } header: {
                Text("Media store")
            }
            }
            .scrollContentBackground(.hidden)
            .onAppear { refreshMediaStore() }
            .confirmationDialog("Clear media copies?",
                                isPresented: $showClearMediaConfirmation,
                                titleVisibility: .visible) {
                Button("Clear media copies", role: .destructive) {
                    performClearMediaStore()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes WorkSlop's safety copies of your photos and videos (\(formatBytes(mediaStoreBytes))). The originals on this iPhone are not touched.")
            }
        }
        .navigationTitle(LocalizedStringKey("Settings"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func refreshMediaStore() {
        mediaStoreBytes = FreeSpaceGuard.mediaStoreBytes()
        containerFree = FreeSpaceGuard.containerFreeBytes()
    }

    private func performClearMediaStore() {
        do {
            let freed = try FreeSpaceGuard.clearMediaStore()
            lastFreedText = String(format: NSLocalizedString("Freed %@ of media copies.", comment: ""), formatBytes(freed))
            clearErrorText = nil
        } catch {
            clearErrorText = String(format: NSLocalizedString("Could not clear the media copies: %@", comment: ""), error.localizedDescription)
            lastFreedText = nil
        }
        refreshMediaStore()
    }
}
