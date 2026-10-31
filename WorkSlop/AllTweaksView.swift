import SwiftUI

/// All Tweaks: one row per tweak group. Tapping a row opens that
/// group's tweak options as a plain list.
struct AllTweaksView: View {
    /// Groups shown in the list. Two user orders 2026-10-31 shape it:
    /// - Status Bar is REMOVED from the menu on iOS 27 (menu only — the
    ///   engine code is shared with iOS 26 and is NOT deleted).
    /// - The Recommended group is removed entirely; its one switch
    ///   (dm-recommended) was a bundle of daemon toggles that already
    ///   exist individually in the Daemons group, so nothing is lost.
    private var groups: [TweakGroup] {
        var list: [TweakGroup] = [
            TweakGroup(id: "Liquid Glass", icon: "sparkles",
                       footer: "Partial restore on iOS 26; on iOS 27 a protective backup is taken first, then the modified backup is restored."),
            TweakGroup(id: "SpringBoard", icon: "square.grid.2x2", footer: nil),
            TweakGroup(id: "Daemons", icon: "gearshape.2",
                       footer: "Daemon toggles stage the same disabled-daemons list the desktop manages."),
            TweakGroup(id: "Apple Internal", icon: "hammer", footer: nil),
            TweakGroup(id: "PosterBoard", icon: "rectangle.on.rectangle", footer: nil),
            TweakGroup(id: "Custom Icons", icon: "apps.iphone",
                       footer: "The iOS 18 icon pack by catwithabaloon, delivered as Home Screen web clips — the original app icons are never modified."),
        ]
        if DeviceInfo.iosVersion.major < 27 {
            list.insert(TweakGroup(id: "Status Bar", icon: "antenna.radiowaves.left.and.right",
                                   footer: "Carrier name, fake 5G, signal bars, custom time text and per-item show/hide — written by the status bar override engine and delivered with Apply."),
                        at: 1)
        }
        return list
    }

    var body: some View {
        ZStack {
            SkyBackground()
            List {
                ForEach(groups) { group in
                    NavigationLink {
                        if group.id == "Custom Icons" {
                            IconThemesView()
                        } else if group.id == "Status Bar" {
                            StatusBarView()
                        } else {
                            TweakListView(group: group)
                        }
                    } label: {
                        HStack {
                            Label {
                                Text(LocalizedStringKey(group.id))
                            } icon: {
                                RowIcon(name: group.icon)
                            }
                            Spacer()
                            Text("\(group.id == "Status Bar" ? StatusBarGroupHelper.activeCount : group.count)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("tweak-group-\(group.id)")
                }
            }
            .scrollContentBackground(.hidden)
        }
        .navigationTitle(LocalizedStringKey("All Tweaks"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct TweakGroup: Identifiable, Hashable {
    let id: String
    let icon: String
    let footer: String?

    /// The catalog section this row reads. The menu label stays
    /// user-facing ("Apple Internal"); the catalog calls it
    /// "Internal Options".
    var catalogSection: String {
        id == "Apple Internal" ? "Internal Options" : id
    }

    var count: Int {
        if id == "Custom Icons" { return IOS18IconCatalog.all.count }
        return FeatureCatalog.features(in: catalogSection).count
    }
}

/// The tweak options of one group: plain toggles, never sliders.
/// `embedded` is set when the view is a page of the slider shell:
/// the shell's floating chrome owns the title then, and the list
/// gains clearances so rows never hide behind the sliders.
struct TweakListView: View {
    let group: TweakGroup
    var embedded = false
    /// The separate iOS 27 Liquid Glass menu (step 2): on iOS 27 the
    /// Liquid Glass page shows ONLY the explicit 27 set, never the
    /// iOS 26 list. On iOS 26 this is false, so the page below
    /// renders exactly as before.
    private var isLiquidGlass27: Bool {
        group.id == "Liquid Glass" && DeviceInfo.iosVersion.major >= 27
    }
    @EnvironmentObject private var selection: SelectionStore
    /// The corner-radius number the Flat Square Corners row shows.
    /// The store is UserDefaults, which nothing observes, so a body
    /// that read it directly kept showing the pre-edit value after
    /// the editor popped back — the tweak looked unsaved when it
    /// was saved all along. Refreshed from the store on every
    /// appear, which includes the pop back from the editor.
    @State private var cornerRadiusShown = CornerRadiusStore.value
    /// The saved Lock Screen Footnote text, refreshed on appear for
    /// the same reason as the corner radius above — the store is
    /// UserDefaults, which nothing observes.
    @State private var footnoteShown = FootnoteStore.text
    /// The saved white-point value, refreshed on appear for the same
    /// reason as the two stores above.
    @State private var highlightWhiteShown = HighlightWhiteStore.value
    var body: some View {
        ZStack {
            SkyBackground()
            List {
                if group.id == "Liquid Glass" {
                    Section {
                        LiquidGlassPreviewCard()
                            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    } header: {
                        Text(isLiquidGlass27 ? "Liquid Glass (iOS 27)" : "Liquid Glass Enable/Disable")
                            .textCase(nil)
                            .foregroundStyle(
                                LiquidGlassPreviewCard.isDisabled(selection)
                                    ? .secondary : .primary)
                    }
                }
                Section {
                    ForEach(isLiquidGlass27 ? FeatureCatalog.liquidGlass27Features() : FeatureCatalog.features(in: group.catalogSection)) { feature in
                        if feature.id == "lg-corner-radius" {
                            // The corner tweak is a number the user
                            // types by hand (as on the desktop), so its
                            // row opens the number page instead of a
                            // plain toggle.
                            NavigationLink {
                                CornerRadiusView()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(LocalizedStringKey(feature.title))
                                    Text("SolariumCornerRadius = \(cornerRadiusShown) (tap to set the number)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            .accessibilityIdentifier("nav-corner-radius")
                        } else if feature.id == "sb-lock-screen-footnote" {
                            // The footnote is text the user types, so
                            // its row opens the text editor instead of
                            // a plain toggle — same shape as the
                            // corner-radius row above.
                            NavigationLink {
                                FootnoteView()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(LocalizedStringKey(feature.title))
                                    Text(footnoteShown.isEmpty
                                         ? NSLocalizedString("LockScreenFootnote (tap to set the text)", comment: "")
                                         : String(format: NSLocalizedString("LockScreenFootnote = \u{201C}%@\u{201D}", comment: ""), footnoteShown))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            .accessibilityIdentifier("nav-lock-screen-footnote")
                        } else if feature.id == "lg-highlight-white" {
                            // The white point is a number (0.0–1.0),
                            // so its row opens the number page instead
                            // of a plain toggle — same shape as the
                            // corner-radius row above. As a toggle it
                            // could only ever write the default 1.0.
                            NavigationLink {
                                HighlightWhiteView()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(LocalizedStringKey(feature.title))
                                    Text("SolariumHighlightWhite = \(String(format: "%.2f", highlightWhiteShown)) (tap to set the number)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                    if isLiquidGlass27 {
                                        Text("Not device-proven on iOS 27.")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                            .lineLimit(2)
                                    }
                                }
                            }
                            .accessibilityIdentifier("nav-highlight-white")
                        } else {
                            FeatureToggleRow(feature: feature, proofNote: isLiquidGlass27 ? LocalizedStringKey("Not device-proven on iOS 27.") : nil)
                        }
                    }
                    if group.id == "PosterBoard" {
                        NavigationLink {
                            PosterBoardFilesView()
                        } label: {
                            Label {
                                Text("PosterBoard files")
                            } icon: {
                                RowIcon(name: "rectangle.on.rectangle")
                            }
                        }
                        .accessibilityIdentifier("nav-posterboard-files")
                    }
                } footer: {
                    if isLiquidGlass27 {
                        Text("iOS 27 method only: per-component material keys, not a system-wide Liquid Glass off switch. Control Center does not necessarily follow these keys. Nothing in this menu is device-proven on iOS 27 yet.")
                    } else if let footer = group.footer { Text(LocalizedStringKey(footer)) }
                }
                if group.id == "PosterBoard" {
                    // PosterBoard's own Apply and Remove live here and on
                    // the PosterBoard files page — never on general Apply.
                    Section {
                        PosterBoardActionsView()
                    } header: {
                        Text("PosterBoard Apply & Remove")
                    } footer: {
                        Text("Wallpapers apply directly through AirCard (iOS 26.6.1–27.2 beta 2). Reset/Remove still uses WorkSlop's backup/restore code. It never rides general Apply.")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .modifier(ShellListInsets(enabled: embedded))
            .deferredMount(memoryKey: "tweaklist-\(group.id)")
        }
        .navigationTitle(LocalizedStringKey(embedded ? "" : group.id))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            cornerRadiusShown = CornerRadiusStore.value
            footnoteShown = FootnoteStore.text
            highlightWhiteShown = HighlightWhiteStore.value
        }
    }
}
