import Foundation

/// "Skip Setup": the two files upstream's `add_skip_setup` adds to **every**
/// apply, ported so this app can do the same once the switch in Settings is on.
///
/// Reference chain, all in `~/GoldenNugget`:
///
///   * `src/devicemanagement/device_manager.py:324-353` (`add_skip_setup`) —
///     appends the two files, cloud configuration first, and gates the whole
///     block on `pref_manager.skip_setup`;
///   * `src/restore/skip_setup27.py` — `SKIP_ALL_PANES` (the pane list; emitted
///     into `SkipSetupCatalog.swift` by `scripts/gen-skipsetup-from-goldennugget.py`)
///     and `build_cloud_config`, whose seven fixed keys are reproduced here;
///   * `src/restore/restore.py` — on iOS 26 the block rides the legacy
///     domain-delivery path, which is why the two files always carry real
///     domains even though nothing else in the apply does.
///
/// The file/row order is the reference's and is load-bearing only in the sense
/// that the directories must precede the files they contain — which is what
/// `TweakInjector` builds from the two payloads below, in this order:
///
///     SysSharedContainerDomain-systemgroup.com.apple.configurationprofiles
///         "" · Library · Library/ConfigurationProfiles · …/CloudConfigurationDetails.plist
///     ManagedPreferencesDomain
///         "" · mobile · mobile/com.apple.purplebuddy.plist
///
/// **Deliberate divergences from the reference**, both reported as warnings on
/// every run so they cannot be mistaken for parity:
///
///   1. **Merge with the device's existing configuration — only on
///      protective runs.**  Upstream calls
///      `MobileConfigService.get_cloud_configuration()` and passes the result to
///      `build_cloud_config(existing, …)`; this port has no lockdown service for
///      that, so it cannot read the device's file directly. What it does
///      instead, since root-fix #3: on protective runs the injector
///      merges this payload over the `CloudConfigurationDetails.plist`
///      the pulled backup already carries, so existing keys survive
///      and the seven keys below win. On synthesised runs (iOS 26
///      apply, iOS 27 Partial Restore, page reset on 26) there is no
///      pulled file to merge with — a targeted pull would break those
///      methods' no-pull contracts — so the file is written from
///      these seven keys alone and existing keys are NOT preserved.
///      That loss is not silent: every such run logs
///      `mergeNote(merged: false)` in the user-visible run log (the
///      Apply screen's log panel), and protective runs log the
///      merged note instead. The per-run note, not this header, is
///      the source of truth for what a given run did.
///   2. **No `SupervisorHostCertificates`.**  Upstream generates an x509 from a
///      keybag (`pymobiledevice3.ca.create_keybag_file`) when the run is
///      supervised with an organization name; this port has no keybag generator,
///      so it writes `IsSupervised`/`OrganizationName`/`OrganizationMagic`
///      without the certificate and says so.  The app never selects that variant
///      — nothing here supervises a device — but the shape is kept so this code
///      still says plainly what it is not doing.
enum SkipSetup {

    /// Upstream's `cloud_config["SkipSetup"]` — the generated pane list.
    static var panes: [String] { SkipSetupCatalog.panes }

    /// The two payloads, in the reference's order, plus anything the caller
    /// should log about the divergences above.
    struct Build {
        let payloads: [TweakPayload]
        let warnings: [String]
    }

    static func build(supervised: Bool, organizationName: String) -> Build {
        let cloud = cloudConfiguration(supervised: supervised, organizationName: organizationName)
        let payloads = [
            TweakPayload(domain: "SysSharedContainerDomain-systemgroup.com.apple.configurationprofiles",
                         relativePath: "Library/ConfigurationProfiles/CloudConfigurationDetails.plist",
                         contents: xml(cloud.plist)),
            TweakPayload(domain: "ManagedPreferencesDomain",
                         relativePath: "mobile/com.apple.purplebuddy.plist",
                         contents: xml(purpleBuddy)),
        ]
        return Build(payloads: payloads, warnings: cloud.warnings)
    }

    /// `build_cloud_config(existing: [:], supervised:, organization_name:)`,
    /// without the keybag half (see divergence 2 above).
    ///
    /// The seven literals below are the function's own assignments; the pane list
    /// is generated.  `scripts/skipsetup-check.swift` compares the result against
    /// the reference's output for this device, which is the guard for both.
    static func cloudConfiguration(supervised: Bool,
                                   organizationName: String) -> (plist: [String: Any], warnings: [String]) {
        var config: [String: Any] = [
            "SkipSetup": panes,
            "AllowPairing": true,
            "ConfigurationWasApplied": true,
            "CloudConfigurationUIComplete": true,
            "IsSupervised": false,
            "ConfigurationSource": 0,
            "PostSetupProfileWasInstalled": true,
        ]
        // Root-fix #7: the no-merge warning is NOT a build-time
        // warning any more — it is path-dependent (protective runs
        // merge since fix #3, synthesised runs do not), so it lives
        // in `mergeNote(merged:)`, logged by the engine after the
        // fork is known. A build-time warning here would lie on
        // protective runs. Only path-independent warnings stay here.
        var warnings: [String] = []

        if supervised {
            config["IsSupervised"] = true
            let name = organizationName.trimmingCharacters(in: .whitespaces)
            if name.isEmpty {
                // Upstream drops the keybag fields in this case and warns nothing;
                // it is a state it does not produce on purpose.
                warnings.append("skip setup: supervised with no organization name — upstream strips "
                    + "the keybag fields here, so no certificate is written either.")
            } else {
                config["OrganizationName"] = name
                // `str(uuid4())` is lowercase, and the value round-trips into the
                // device's own state, so the case is kept as upstream writes it.
                config["OrganizationMagic"] = UUID().uuidString.lowercased()
                config["IsMDMUnremovable"] = false
                warnings.append("skip setup: SupervisorHostCertificates is NOT written — upstream "
                    + "generates an x509 from a keybag (pymobiledevice3 create_keybag_file) and this "
                    + "port has no generator, so the device gets a supervised flag with no certificate.")
            }
        }
        return (config, warnings)
    }

    /// Upstream's literal dict (`device_manager.py:344-348`).
    static var purpleBuddy: [String: Any] {
        ["SetupDone": true, "SetupFinishedAllSteps": true, "UserChoseLanguage": true]
    }

    /// The user-visible run-log note for what this run did with the
    /// device's existing `CloudConfigurationDetails.plist` (root-fix
    /// #7). Logged by the engine after the manifest fork is known,
    /// on every run that carries Skip Setup payloads — including
    /// page reset, which previously logged no Skip Setup warning at
    /// all. `merged: true` means the protective injector merged this
    /// payload over the pulled file (fix #3); `false` means the run
    /// synthesised its backup, so existing keys are not preserved.
    static func mergeNote(merged: Bool) -> String {
        if merged {
            return "Skip Setup: CloudConfigurationDetails.plist was merged over the file from "
                + "the pulled protective backup — existing keys on the device are preserved, "
                + "the 7 Skip Setup keys win."
        }
        return "⚠️ Skip Setup WARNING: this run builds CloudConfigurationDetails.plist from its "
            + "7 keys alone — the device's existing keys in that file are NOT preserved on "
            + "this run, because it synthesises its backup instead of pulling the device's. "
            + "There is no MobileConfigService read path in this app."
    }

    /// `plistlib.dumps(plist)` — XML, which is the reference's default format and
    /// the one the device is given for every other injected plist here.
    ///
    /// Force-try is safe for the same reason it is in `buildMBFileBlob`: the graph
    /// is one flat dict of strings, booleans and integers, all plist-native.
    static func xml(_ plist: [String: Any]) -> Data {
        try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }
}
