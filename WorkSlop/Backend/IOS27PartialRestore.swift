import CryptoKit
import Foundation
import Minimuxer

/// iOS 27 Partial Restore (WorkSlop v4, build 13): a fresh port of
/// GoldenNugget-mobile's force-partial-restore method, built as its own
/// construction — NOT a rename of the deleted no-backup method, and
/// NOT a call into the iOS 26 partial-restore path.
///
/// Read the clone mapping before touching this file: the clone's method
/// is not an iOS-27 method of its own. It is a dev switch that hijacks
/// the normal Apply/Reset onto the iOS 26 branch — a legacy MBDB
/// manifest, iOS 26 host-manifest numbers, no backup, no domain ban,
/// no import variant. Porting it "100% original Golden Nugget" while
/// keeping it totally separate from the iOS 26 path is only consistent
/// one way: DUPLICATE the clone's branch into this file, under this
/// method's own names, without calling any of the iOS 26 path's
/// functions. That is what this file does:
///
///   * its own MBDB encode / rows / fileID (`IOS27MBDBManifest` below,
///     duplicated from the clone's `MBDBManifest` — it never calls the
///     tree's `MBDBManifest`, `partialRestore()`, or the `!ios27`
///     branch of `BackupInjector.pruneAndInject`);
///   * its own host manifests, written here with the iOS 26 numbers
///     (Status 2.4 / Manifest 9.1 / SystemDomainsVersion 20.0) — it
///     never calls `HostManifests.ensure`, whose shared writer is the
///     same call the iOS 26 branch makes;
///   * its own restore root (`AppPaths.ios27PartialRestoreRoot`), wiped
///     and rebuilt on every run, so it never reaches the protective
///     backup tree or the deleted method's leftovers;
///   * payloads written flat in the device directory, named by fileID,
///     and any `Manifest.db` removed — exactly the clone's MBDB branch;
///   * no prune step at all (`prune: false` is structural here, not a
///     flag: a backup built from nothing has no device content to
///     reconcile against).
///
/// What this file deliberately does NOT copy from the clone, and why
/// (each is a deliberate safety divergence, recorded here and in the
/// build-13 report — not an oversight):
///
///   * DOMAIN WHITELIST (root-fix #6): the ban below is no longer
///     the only check. `validate` now refuses every payload whose
///     domain is not one the tweak compiler actually emits, so a
///     future payload source in an unknown domain is refused by
///     default instead of passing. The three-name ban is retained
///     as defence in depth (it fires first, with its own message).
///   * POSTERBOARD: the clone lets PosterBoard ride this branch. This
///     method refuses any active PosterBoard selection — the engine
///     entry gate stays, AND `validate` itself now refuses any
///     `AppDomain-*` payload (root-fix #6, B-25), so a future caller
///     cannot bypass the gate by calling `makeBackup` directly.
///     PosterBoard behaviour on top of an MBDB branch on a 27 device
///     is unproven, and its own Apply on the PosterBoard page is the
///     only entry that carries it.
///   * VERSION GATE: the clone's switch works on any major version. The
///     engine entry gates this method to major == 27 exactly, and
///     refuses an unreadable version — a method named "iOS 27" must
///     not run on 26, where it would be indistinguishable from the
///     proven partial restore.
///   * NO RESET HIJACK: the clone's switch also bends Reset/Remove onto
///     this branch. This file stays an Apply construction only — it does
///     not bend Reset onto itself. Remove gained its OWN separate
///     Partial-27 entry in step 5 (2026-10-27, explicit user order
///     replacing the 2026-10-24 "protective only" decision):
///     `GoldenNuggetEngine.removeAppliedTweaksPartial27`, which builds
///     the Remove reset plan and calls `makeBackup`/`validate` here as
///     a caller. The protective Remove fork is untouched and remains
///     the default; nothing here reroutes it.
///
/// OPEN QUESTION (carried from the clone mapping, not resolved here):
/// the status-bar mechanism is still chosen from the device version
/// (`StatusBarMechanism.mechanism(for:)`), so on a 27 device this MBDB
/// run carries the iOS 27 status-bar archive. Whether a 27 device
/// accepts that archive on top of a legacy MBDB manifest is unproven —
/// the first device test must answer it, on a sacrificial device.
///
/// RISKY, by the clone's own words and by the beta-1 loss on the
/// no-backup family this replaces: this method pulls NO protective
/// backup and NO AFC media first. The card text says so before the
/// user can choose it, and the engine entry logs it again. The clone
/// calls this method "a diagnostic switch, not a fix", "expected to
/// fail at the restore step on a real iOS 27 device" — wire
/// `RemoveItemsNotRestored=false` (now sent explicitly by code for
/// every method, root-fix #1; wire capture still pending) does not
/// make it safe.
///
/// The restore itself is the shared stack: the engine entry hands the
/// built root to its `runRestore`, i.e. `RestoreRunner` with
/// `shouldReboot: false, systemFiles: true` — the user reboots
/// manually after success. That downstream stack is the one piece
/// shared with every other method, exactly as in the clone.

// MARK: - The domain ban

enum IOS27PartialRestore {
    /// Checked FIRST, always throwing, however the payload was produced.
    ///
    /// From the firmware's own `Domains.plist` remove-on-restore lists:
    /// `CameraRollDomain` removes `Media/Photos` (plus PhotoData caches /
    /// sharing / Sync subtrees) on restore, `HealthDomain` removes the
    /// whole `Health` subtree, and `MediaDomain` is in the same
    /// remove-list family. Restoring any of them is subtree replacement,
    /// not a file write.
    static let bannedDomains: Set<String> = [
        "CameraRollDomain",
        "MediaDomain",
        "HealthDomain",
    ]

    /// The domains the tweak compiler actually emits, and the only
    /// domains this method will restore (root-fix #6, A F10).
    /// Derived from the live spec locations plus SkipSetup's two
    /// files: `ManagedPreferencesDomain` (springboard, airdrop,
    /// global preferences, app store, backboardd, core motion,
    /// pasteboard, notes, uikit, and SkipSetup's managed file),
    /// `HomeDomain` (nanoregistry, status-bar archive, screentime,
    /// home global preferences), `DatabaseDomain` (daemon
    /// `disabled.plist`), and
    /// `SysSharedContainerDomain-systemgroup.com.apple.configurationprofiles`
    /// (footnote and SkipSetup's configuration file). Deliberately
    /// NOT included: `SystemPreferencesDomain` — the only location
    /// mapping there is the DEAD `.featureflags` location (root-fix
    /// #4), which no live spec uses. Adding a spec in a new location
    /// requires extending this set deliberately, in the same commit.
    static let allowedDomains: Set<String> = [
        "ManagedPreferencesDomain",
        "HomeDomain",
        "DatabaseDomain",
        "SysSharedContainerDomain-systemgroup.com.apple.configurationprofiles",
    ]

    /// Refuse a payload set this method must not restore.
    ///
    /// Throws `GoldenNuggetError` naming the domain and the payload, so
    /// the log says exactly which file was refused. Runs before any
    /// device work in the engine entry, and again here, so no caller of
    /// this function can put a banned or unknown-domain payload into
    /// a manifest. Checks, in order: the three-name ban (defence in
    /// depth, own message), the PosterBoard refusal, then the
    /// whitelist — an unknown domain is refused by default.
    static func validate(_ payloads: [TweakPayload]) throws {
        for payload in payloads {
            if bannedDomains.contains(payload.domain) {
                throw GoldenNuggetError(
                    "iOS 27 Partial Restore refuses \(payload.label): "
                    + "\(payload.domain) is banned — restoring it replaces a whole "
                    + "subtree on the device (its firmware remove-on-restore list), "
                    + "it does not just write this file. Use the Normal Method for "
                    + "anything that targets \(payload.domain).")
            }
            if payload.domain.hasPrefix("AppDomain-") {
                throw GoldenNuggetError(
                    "iOS 27 Partial Restore refuses \(payload.label): "
                    + "\(payload.domain) is a PosterBoard payload, and PosterBoard "
                    + "on top of an MBDB branch on a 27 device is unproven. "
                    + "Use the PosterBoard page's own Apply for it.")
            }
            if !allowedDomains.contains(payload.domain) {
                throw GoldenNuggetError(
                    "iOS 27 Partial Restore refuses \(payload.label): "
                    + "\(payload.domain) is not a domain the tweak compiler emits, "
                    + "so this method cannot vouch for what restoring it would do. "
                    + "Use the Normal Method for anything outside the known tweak domains.")
            }
        }
    }

    // MARK: - The synthesis

    /// Synthesise a complete, restorable legacy partial backup at
    /// `AppPaths.ios27PartialRestoreRoot(udid:)` and return that root,
    /// ready for the engine's `runRestore`.
    ///
    /// Steps, in order — the clone's forced branch, duplicated:
    ///
    ///   1. Wipe + create the device directory.
    ///   2. Register any `AppDomain-*` payload bundle in
    ///      `Manifest.plist`'s `Applications` (without it the device
    ///      refuses the restore with MBErrorDomain/205 "Unknown domain
    ///      name in file record") — the clone's registration step,
    ///      written here.
    ///   3. Write the host manifests with the iOS 26 numbers: Status
    ///      2.4, Manifest 9.1, SystemDomainsVersion 20.0,
    ///      `IsFullBackup false` (a backup built from nothing must not
    ///      declare itself full).
    ///   4. Write the legacy `Manifest.mbdb` and the payloads flat in
    ///      the device directory, each named by its fileID.
    ///   5. Remove `Manifest.db` if one is present: the MBDB branch
    ///      speaks no sqlite at all.
    ///
    /// There is no prune step and no sqlite manifest anywhere here.
    ///
    /// - Parameter log: the run's log sink. Every line this emits
    ///   carries the `[iOS27PartialRestore]` prefix itself.
    static func makeBackup(udid: String,
                           payloads: [TweakPayload],
                           log: (String) -> Void) async throws -> URL {
        // Defence in depth: the engine validates before synthesis, and
        // the synthesis validates again.
        try validate(payloads)

        log("[iOS27PartialRestore] synthesis start — building a legacy "
            + "MBDB partial backup from nothing (no protective backup "
            + "phase, no AFC media pull, no prune)")

        let backupRoot = AppPaths.ios27PartialRestoreRoot(udid: udid)
        let deviceDir = AppPaths.deviceDir(backupRoot: backupRoot, udid: udid)
        let fm = FileManager.default
        try? fm.removeItem(at: backupRoot)
        try fm.createDirectory(at: deviceDir, withIntermediateDirectories: true)

        let applications = try await registeredApplications(for: payloads, log: log)
        try writeHostManifests(deviceDir: deviceDir, udid: udid, applications: applications)
        log("[iOS27PartialRestore] host manifests written: Status.plist "
            + "(Version 2.4, SnapshotState \"finished\", IsFullBackup false), "
            + "Manifest.plist (Version 9.1, SystemDomainsVersion 20.0), "
            + "Info.plist")

        let rows = try IOS27MBDBManifest.rows(for: payloads)
        try IOS27MBDBManifest.encode(rows).write(
            to: deviceDir.appendingPathComponent("Manifest.mbdb"), options: .atomic)
        for payload in payloads {
            let name = IOS27MBDBManifest.fileID(domain: payload.domain,
                                                relativePath: payload.relativePath)
            try payload.bytes().write(to: deviceDir.appendingPathComponent(name),
                                      options: .atomic)
        }
        try? fm.removeItem(at: deviceDir.appendingPathComponent("Manifest.db"))
        log("[iOS27PartialRestore] \(rows.count) MBDB row(s), "
            + "\(payloads.count) payload(s) flat, Manifest.db removed")

        let domains = Set(payloads.map(\.domain)).sorted()
        log("[iOS27PartialRestore] domain(s): "
            + "\(domains.isEmpty ? "(none)" : domains.joined(separator: ", "))")
        log("[iOS27PartialRestore] synthesis complete at "
            + "\(backupRoot.lastPathComponent) — handing the backup to the shared restore")
        return backupRoot
    }

    /// The `Applications` registration for any `AppDomain-*` payload,
    /// in the compact shape the device needs to resolve the domain.
    ///
    /// Mirrors the clone's registration step (factory record fetched
    /// from the device, only the identity/path fields kept). With no
    /// `AppDomain-*` payload there is nothing to register and this
    /// returns nil without touching the device.
    private static func registeredApplications(
        for payloads: [TweakPayload],
        log: (String) -> Void
    ) async throws -> [String: [String: Any]]? {
        let prefix = "AppDomain-"
        let bundleIDs = Set(payloads.compactMap { payload -> String? in
            guard payload.domain.hasPrefix(prefix) else { return nil }
            let bundleID = String(payload.domain.dropFirst(prefix.count))
            return bundleID.isEmpty ? nil : bundleID
        }).sorted()
        guard !bundleIDs.isEmpty else { return nil }
        var records: [String: [String: Any]] = [:]
        for bundleID in bundleIDs {
            let entry = try await Minimuxer.shared().appFactoryEntry(bundleId: bundleID)
            var app: [String: Any] = [
                "CFBundleIdentifier": entry["CFBundleIdentifier"] as? String ?? bundleID,
            ]
            for key in ["CFBundleVersion", "Path", "ContainerContentClass"] {
                if let value = entry[key] { app[key] = value }
            }
            records[bundleID] = app
            log("[iOS27PartialRestore] Registered restore AppDomain for \(bundleID) "
                + "(\(entry.keys.count) installation_proxy field(s))")
        }
        return records
    }

    /// The three host-side backup metadata files, with the iOS 26
    /// numbers the clone's forced branch declares. Written here, not
    /// through the shared `HostManifests.ensure` — that writer is the
    /// same call the iOS 26 branch makes, and this method must not
    /// route through it.
    private static func writeHostManifests(
        deviceDir: URL,
        udid: String,
        applications: [String: [String: Any]]?
    ) throws {
        let status: [String: Any] = [
            "BackupState": "new",
            "Date": Date(),
            "IsFullBackup": false,
            "Version": "2.4",
            "SnapshotState": "finished",
            "UUID": UUID().uuidString.uppercased(),
        ]
        try PropertyListSerialization.data(fromPropertyList: status,
                                           format: .binary, options: 0)
            .write(to: deviceDir.appendingPathComponent("Status.plist"))

        var manifest: [String: Any] = [
            "DataProtection": true,
            "BackupKeyBag": backupKeyBag,
            "Lockdown": [:],
            "SystemDomainsVersion": "20.0",
            "Version": "9.1",
            "Applications": [:],
        ]
        if let applications { manifest["Applications"] = applications }
        try PropertyListSerialization.data(fromPropertyList: manifest,
                                           format: .xml, options: 0)
            .write(to: deviceDir.appendingPathComponent("Manifest.plist"))

        var info: [String: Any] = [
            "Unique Identifier": udid.uppercased(),
            "Target Type": "Device",
            "Target Identifier": udid,
            "Build Version": "",
            "Product Version": "",
            "Product Type": "",
            "Serial Number": "",
            "Applications": [:],
        ]
        if let applications, !applications.isEmpty {
            info["Applications"] = applications
            info["Installed Applications"] = applications.keys.sorted()
        }
        try PropertyListSerialization.data(fromPropertyList: info,
                                           format: .xml, options: 0)
            .write(to: deviceDir.appendingPathComponent("Info.plist"))
    }

    /// The `BackupKeyBag` blob for `Manifest.plist`, byte for byte what
    /// the reference hardcodes (`src/restore/backup.py:244`) — the same
    /// constant the shared host-manifest writer carries, duplicated
    /// here so this file stands alone.
    ///
    /// It is libimobiledevice's backup keybag: `VERS`/`TYPE`/`UUID`/`HMCK`
    /// followed by 16 `SALT`+`ITER`+`UUID`+`CLAS`+`WRAP`+`KTYP`+`WPKY` entries,
    /// 1336 bytes once decoded. It carries no device identity — the UUIDs are
    /// keybag-entry identifiers, not the UDID — so the same blob serves every
    /// device. Omit it and the device pulls all the payloads, then refuses
    /// the restore with `MBErrorDomain/205 — No keybag in manifest`.
    private static let backupKeyBag = Data(base64Encoded: backupKeyBagBase64)!
    private static let backupKeyBagBase64 =
        """
        VkVSUwAAAAQAAAAFVFlQRQAAAAQAAAABVVVJRAAAABDud41d1b9NBICR1BH9JfVtSE1DSwAAACgAAAAAAAAAAAAAAAAAAAAA\
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAV1JBUAAAAAQAAAAAU0FMVAAAABRY5Ne2bthGQ5rf4O3gikep1e6tZUlURVIAAAAE\
        AAAnEFVVSUQAAAAQB7R8awiGR9aba1UuVahGPENMQVMAAAAEAAAAAVdSQVAAAAAEAAAAAktUWVAAAAAEAAAAAFdQS1kAAAAo\
        N3kQAJloFg+ukEUY+v5P+dhc/Welw/oucsyS40UBh67ZHef5ZMk9UVVVSUQAAAAQgd0cg0hSTgaxR3PVUbcEkUNMQVMAAAAE\
        AAAAAldSQVAAAAAEAAAAAktUWVAAAAAEAAAAAFdQS1kAAAAoMiQTXx0SJlyrGJzdKZQ+SfL124w+2Tf/3d1R2i9yNj9zZCHN\
        JhnorVVVSUQAAAAQf7JFQiBOS12JDD7qwKNTSkNMQVMAAAAEAAAAA1dSQVAAAAAEAAAAAktUWVAAAAAEAAAAAFdQS1kAAAAo\
        SEelorROJA46ZUdwDHhMKiRguQyqHukotrxhjIfqiZ5ESBXX9txi51VVSUQAAAAQfF0G/837QLq01xH9+66vx0NMQVMAAAAE\
        AAAABFdSQVAAAAAEAAAAAktUWVAAAAAEAAAAAFdQS1kAAAAol0BvFhd5bu4Hr75XqzNf4g0fMqZAie6OxI+x/pgm6Y95XW17\
        N+ZIDVVVSUQAAAAQimkT2dp1QeadMu1KhJKNTUNMQVMAAAAEAAAABVdSQVAAAAAEAAAAA0tUWVAAAAAEAAAAAFdQS1kAAAAo\
        2N2DZarQ6GPoWRgTiy/tdjKArOqTaH0tPSG9KLbIjGTOcLodhx23xFVVSUQAAAAQQV37JVZHQFiKpoNiGmT6+ENMQVMAAAAE\
        AAAABldSQVAAAAAEAAAAA0tUWVAAAAAEAAAAAFdQS1kAAAAofe2QSvDC2cV7Etk4fSBbgqDx5ne/z1VHwmJ6NdVrTyWi80Sy\
        869DM1VVSUQAAAAQFzkdH+VgSOmTj3yEcfWmMUNMQVMAAAAEAAAAB1dSQVAAAAAEAAAAA0tUWVAAAAAEAAAAAFdQS1kAAAAo\
        7kLYPQ/DnHBERGpaz37eyntIX/XzovsS0mpHW3SoHvrb9RBgOB+WblVVSUQAAAAQEBpgKOz9Tni8F9kmSXd0sENMQVMAAAAE\
        AAAACFdSQVAAAAAEAAAAA0tUWVAAAAAEAAAAAFdQS1kAAAAo5mxVoyNFgPMzphYhm1VG8Fhsin/xX+r6mCd9gByF5SxeolAI\
        T/ICF1VVSUQAAAAQrfKB2uPSQtWh82yx6w4BoUNMQVMAAAAEAAAACVdSQVAAAAAEAAAAA0tUWVAAAAAEAAAAAFdQS1kAAAAo\
        5iayZBwcRa1c1MMx7vh6lOYux3oDI/bdxFCW1WHCQR/Ub1MOv+QaYFVVSUQAAAAQiLXvK3qvQza/mea5inss/0NMQVMAAAAE\
        AAAACldSQVAAAAAEAAAAA0tUWVAAAAAEAAAAAFdQS1kAAAAoD2wHX7KriEe1E31z7SQ7/+AVymcpARMYnQgegtZD0Mq2U55u\
        xwNr2FVVSUQAAAAQ/Q9feZxLS++qSe/a4emRRENMQVMAAAAEAAAAC1dSQVAAAAAEAAAAA0tUWVAAAAAEAAAAAFdQS1kAAAAo\
        cYda2jyYzzSKggRPw/qgh6QPESlkZedgDUKpTr4ZZ8FDgd7YoALY1g==
        """
}

// MARK: - The legacy MBDB manifest, duplicated from the clone

/// The iOS 26 restore manifest: `Manifest.mbdb`, the legacy binary MBDB
/// format — duplicated from the clone's `MBDBManifest`, not a call to it.
///
/// The record layout is the reference's `src/restore/mbdb.py:26-65`,
/// verbatim, and it is fixed — there is no negotiation and no optional
/// tail, so the field order and widths below are the format:
///
///     u16be len + bytes   domain
///     u16be len + bytes   filename
///     u16be len + bytes   link
///     u16be len + bytes   hash          (raw SHA-1 of the contents, 20 bytes)
///     u16be len + bytes   key
///     u16be               mode          (S_IFREG / S_IFDIR already OR'd in)
///     u64be               inode
///     u32be               user_id
///     u32be               group_id
///     u32be               mtime
///     u32be               atime
///     u32be               ctime
///     u64be               size
///     u8                  flags
///     u8                  propertyCount
///       repeat: u16be len + name, u16be len + value
///
/// File header is `b"mbdb" + b"\x05\x00"`. What is NOT in a record: no
/// ProtectionClass field (that lives in the sqlite `file` blob on iOS
/// 27+) and no extended attributes — the properties list carries plain
/// name/value pairs and this method's rows use none.
///
/// Byte appends are private static helpers here on purpose: the tree's
/// `MBDBManifest` file already defines a `Data.appendBE` extension, and
/// this file must not reuse — or collide with — that file's symbols.
enum IOS27MBDBManifest {
    /// `S_IFREG`, from the reference's `_FileMode`.
    static let sIFREG: UInt16 = 0o100000
    /// `S_IFDIR`, same source.
    static let sIFDIR: UInt16 = 0o040000
    /// `backup.DEFAULT`: rwxr-xr-x. No tweak in the reference ever sets
    /// `FileToRestore.mode`, so this is what every row carries.
    static let defaultMode: UInt16 = 0o755
    /// `ConcreteFile.flags` default is 4 and a `Directory` hardcodes 4 as
    /// well — the MBDB flags byte is not the sqlite `flags` column,
    /// where 1 is a file and 2 a directory.
    static let rowFlags: UInt8 = 4

    struct Row {
        let domain: String
        let path: String
        let isDirectory: Bool
        let owner: UInt32
        let group: UInt32
        let hash: Data
        let size: UInt64
        var inode: UInt64 = 0
    }

    /// Serialise rows into a `Manifest.mbdb` payload.
    ///
    /// Directory rows get `inode = 0` and an empty hash because the
    /// reference does exactly that; file rows get a random 8-byte inode
    /// and the SHA-1 of their contents.
    static func encode(_ rows: [Row], now: UInt32 = UInt32(Date().timeIntervalSince1970)) -> Data {
        var out = Data()
        out.append(contentsOf: Array("mbdb".utf8))
        out.append(contentsOf: [0x05, 0x00])
        for row in rows {
            let mode = (defaultMode | (row.isDirectory ? sIFDIR : sIFREG))
            let inode: UInt64 = row.isDirectory
                ? 0
                : (row.inode != 0 ? row.inode : randomInode())
            appendField(&out, row.domain)
            appendField(&out, row.path)
            appendField(&out, "")            // link
            appendField(&out, row.isDirectory ? Data() : row.hash)
            appendField(&out, Data())        // key
            appendU16BE(&out, mode)
            appendU64BE(&out, inode)
            appendU32BE(&out, row.owner)
            appendU32BE(&out, row.group)
            appendU32BE(&out, now)
            appendU32BE(&out, now)
            appendU32BE(&out, now)
            appendU64BE(&out, row.size)
            out.append(IOS27MBDBManifest.rowFlags)
            out.append(0)                   // property count
        }
        return out
    }

    /// The fileID a payload is stored under in the flat layout — the
    /// same `sha1("<domain>-<relativePath>")` convention the sqlite
    /// path uses, so the device's request for a file resolves to the
    /// bytes written. The SHA-1 itself is the shared generic helper
    /// (`ManifestStore.sha1Hex`), not a manifest-branch function.
    static func fileID(domain: String, relativePath: String) -> String {
        ManifestStore.sha1Hex("\(domain)-\(relativePath)")
    }

    static func hash(_ contents: Data) -> Data {
        Data(Insecure.SHA1.hash(data: contents))
    }

    // MARK: - Rows for a set of payloads

    /// The rows a set of payloads needs: each payload's file, plus the
    /// domain root and every directory component above it.
    ///
    /// Mirrors the reference's `concat_regular_file`, which emits a
    /// `Directory` for the domain root when the domain changes and one
    /// per path component not already covered. The device's rename step
    /// needs those directory rows to exist: dropping them makes the
    /// agent fail with `renameatx` ENOENT.
    static func rows(for payloads: [TweakPayload]) throws -> [Row] {
        var rows: [Row] = []
        var seen: Set<String> = []

        func addDirectory(domain: String, path: String) {
            let key = "\(domain)/\(path)"
            guard !seen.contains(key) else { return }
            seen.insert(key)
            rows.append(Row(domain: domain, path: path, isDirectory: true,
                            owner: 0, group: 0, hash: Data(), size: 0))
        }

        for payload in payloads {
            addDirectory(domain: payload.domain, path: "")
            var accumulated = ""
            for component in payload.relativePath.split(separator: "/").dropLast() {
                accumulated = accumulated.isEmpty ? String(component) : "\(accumulated)/\(component)"
                addDirectory(domain: payload.domain, path: accumulated)
            }
        }

        for payload in payloads {
            let contents = try payload.bytes()
            rows.append(Row(domain: payload.domain, path: payload.relativePath,
                            isDirectory: false,
                            owner: rowOwner(for: payload.domain),
                            group: rowOwner(for: payload.domain),
                            hash: hash(contents), size: UInt64(contents.count)))
        }
        return rows
    }

    /// Owner/group for a row. The reference threads `owner=501, group=501`
    /// through `concat_file` and only the deliberately root-owned tweak,
    /// the launchd `disabled.plist`, uses 0.
    private static func rowOwner(for domain: String) -> UInt32 {
        domain.hasPrefix("DatabaseDomain") ? 0 : 501
    }

    // MARK: - Byte helpers (private to this file — see the header note)

    private static func appendField(_ data: inout Data, _ value: Data) {
        appendU16BE(&data, UInt16(value.count))
        data.append(value)
    }

    private static func appendField(_ data: inout Data, _ value: String) {
        appendField(&data, Data(value.utf8))
    }

    private static func appendU16BE(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendU32BE(_ data: inout Data, _ value: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) {
            data.append(UInt8((value >> UInt32(shift)) & 0xFF))
        }
    }

    private static func appendU64BE(_ data: inout Data, _ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8((value >> UInt64(shift)) & 0xFF))
        }
    }

    private static func randomInode() -> UInt64 {
        var out: UInt64 = 0
        for byte in (0..<8).map({ _ in UInt8.random(in: 0...255) }) {
            out = (out << 8) | UInt64(byte)
        }
        return out
    }
}
