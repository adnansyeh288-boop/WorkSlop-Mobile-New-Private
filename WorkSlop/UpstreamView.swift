import SwiftUI

/// Upstream: the parts of WorkSlop that come from other projects,
/// what each one does in this app, and the license it runs under.
/// Reached from the single "Upstream" row in Settings → License.
struct UpstreamView: View {
    var body: some View {
        ZStack {
            SkyBackground()
            List {
                Section {
                    Text("The iOS 27 apply path: takes a protective backup of all data, injects the tweaks into it, and restores the modified backup. WorkSlop's own SQLite root logging sits on top of it.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Normal method engine (iOS 27)")
                } footer: {
                    Text("License: AGPL-3.0")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Text("PosterBoard flashing over AirLift: the PosterBoard page's own Apply, pushing .tendies packs into the PosterBoard container. Also the passcode theme slicer and the wallet skins.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("PosterBoard Apply, passcode themes, wallet skins")
                } footer: {
                    Text("License: MIT (AirCard-iOS fork)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Text("The PosterBoard backup and restore path: saving and restoring PosterBoard descriptors around an apply.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("PosterBoard backup/restore")
                } footer: {
                    Text("License: AGPL-3.0")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Text("The .tendies pack layout the photo generator writes — descriptor tree, Clownfish planes, depth plists — follows the open-source CAPlayground editor's export format.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Photo to .tendies format")
                } footer: {
                    Text("License: MIT (CAPlayground)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Text("The AirTraffic sandbox escape behind Get Pairing File and PosterBoard flashing: takes a pairing file, opens its own tunnel, and writes files outside the app's own container.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("AirLift delivery")
                } footer: {
                    Text("License: MIT (0xjohnnydev)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Text("The stack that talks to the phone over the tunnel: pairing, lockdownd sessions, AFC file access, and the backup protocol. Minimuxer (Swift) plus the idevice and EMProxy Rust FFI, with a patched TCP stack (jktcp) underneath.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Device connection stack (Minimuxer)")
                } footer: {
                    Text("Licenses: AGPL-3.0 (SideStore Minimuxer) · MIT (idevice, EMProxy, jktcp — Jackson Coxson)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Text("Reads and writes the ZIP packages this app handles: .tendies wallpaper packs and backup packages.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("ZIP archives (ZIPFoundation)")
                } footer: {
                    Text("License: MIT")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Text("The userspace restart (respring) after an apply, using the NeoSpring payload verbatim.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Respring (NeoSpring)")
                } footer: {
                    Text("By neonmodder123 & skadz108 (rooootdev/neospring) — no license stated upstream")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Text("The built-in Home Screen icon themes, delivered as web clips — the original app icons are never modified.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("iOS 18 icon pack")
                } footer: {
                    Text("By catwithabaloon (v2.0)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Text("Everything else in this app is WorkSlop's own code, under the app's AGPL-3.0.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .scrollContentBackground(.hidden)
        }
        .navigationTitle("Upstream")
    }
}
