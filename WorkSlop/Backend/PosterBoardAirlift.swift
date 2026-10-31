import Foundation

/// PosterBoard Apply through the AirCard channel — a port of the forked
/// AirCard-iOS repo's `TendiesEngine.flashTendies` (akun2 fork HEAD `40640c4`,
/// `ios-app/TendiesEngine.swift`), delivered through WorkSlop's existing
/// vendored AirliftFFI wrappers (`Airlift.appContainer` / `injectFolder` /
/// `writeDir` / `respring`).
///
/// ## What this is, and what it is not
///
/// This is the fork's mode, not WorkSlop's backup/restore PosterBoard mode:
/// descriptors are injected straight into the PosterBoard container and a
/// refresh-preferences plist is written, then the store is resprung. No
/// backup is pulled, no database is fetched or stitched — the fork never
/// touches the store database, and neither does this port. A wallpaper
/// appears because PosterBoard re-indexes the injected descriptors after
/// the refresh, not because a row was written for it.
///
/// That is also why this file handles ONLY wallpaper tendies. The fork has
/// no device-side PosterBoard removal (its only `delete` removes a local
/// `.tendies` file from the app), so Reset and Remove stay on WorkSlop's
/// existing backup/restore code, unchanged — see `PosterBoardFilesView`
/// for the routing. Claiming an AirCard remove would be inventing one.
///
/// ## Divergences from the fork (deliberate, listed)
/// - The fork flashes, then leaves respring to a separate UI button. This
///   port resprings at the end (`Airlift.respring`, NeoSpring), so the
///   wallpapers go live without a second tap; if the respring fails, the
///   run still succeeds and the log says to reboot manually.
/// - The fork stores the detected container in UserDefaults. This port
///   resolves it fresh every run (`Airlift.appContainer`): the UUID changes
///   on reinstall and on some OS updates, so a stored path is a path to
///   nothing.
/// - No legacy-pack conversion: the fork installs packs as extracted, and
///   WorkSlop's legacy conversion belongs to the backup/restore compile
///   path, which this run never enters.
/// - Structure version follows the fork's formula (59 at iOS <= 16, else
///   61). The gate below only admits iOS >= 26.6.1, so in practice this
///   is always 61 here; the formula is kept so the port reads true.

// MARK: - Gate

/// PosterBoard (AirCard) runs only on iOS 26.6.1 (stable and RC — both
/// report version "26.6.1") through iOS 27.2 beta 2, per the user's order
/// 2026-10-31. 27.2 beta 3 and later are proven patched (the fork's own
/// README), so they are blocked. A bare version number cannot tell 27.2
/// beta 1/2 from beta 3 or the 27.2 final, so a 27.2 device is admitted
/// only when its build is in the evidenced beta set below — fail-closed.
/// Builds below are the user's own list, supplied 2026-10-31 (not
/// independently re-verified against firmware on disk — no 27.2 IPSW
/// is held here); add a build here only from such a user-supplied or
/// device-reported value, never a guess.
enum PosterBoardAirliftGate {
    static let lowerBound = "26.6.1"

    /// Evidenced iOS 27.2 beta builds (user list 2026-10-31):
    /// beta 1 = 24B5084k (16 Sep 2026), beta 2 = 24B5089g (21 Sep 2026).
    static let betaBuilds27_2: Set<String> = ["24B5084k", "24B5089g"]

    static func isSupported(version: String, build: String) -> Bool {
        guard let low = PosterBoard.compareVersion(version, lowerBound),
              low >= 0,
              let upper = PosterBoard.compareVersion(version, "27.2")
        else { return false }
        if upper < 0 { return true }
        if upper == 0 { return betaBuilds27_2.contains(build) }
        return false
    }

    static func refusalReason(version: String, build: String) -> String {
        if PosterBoard.compareVersion(version, "27.2") == 0
            && !betaBuilds27_2.contains(build) {
            return "PosterBoard (AirCard) on iOS 27.2 needs an evidenced 27.2 "
                + "beta 1 (24B5084k) or beta 2 (24B5089g) build; this device "
                + "reports build \(build), which is not in that set (27.2 "
                + "beta 3 and later are patched). No PosterBoard run was started."
        }
        return "PosterBoard (AirCard) runs only on iOS 26.6.1 through iOS 27.2 "
            + "beta 2; this device reports iOS \(version) (\(build)). No "
            + "PosterBoard run was started."
    }
}

// MARK: - Apply

enum PosterBoardAirlift {
    /// Flashes tendies into the PosterBoard container via AirCard.
    /// `deviceVersion` / `deviceBuild` are the device's own values (the app
    /// runs on the phone it tweaks); the gate is checked before anything
    /// touches the device.
    static func apply(tendies: [PosterBoardTendie],
                      deviceVersion: String,
                      deviceBuild: String,
                      log: @escaping (String) -> Void) async throws {
        guard PosterBoardAirliftGate.isSupported(version: deviceVersion,
                                                 build: deviceBuild) else {
            throw GoldenNuggetError(
                PosterBoardAirliftGate.refusalReason(version: deviceVersion,
                                                    build: deviceBuild))
        }
        guard !tendies.isEmpty else {
            throw GoldenNuggetError(
                "PosterBoard (AirCard): no .tendies staged to flash.")
        }
        let pairingPath = AppPaths.pairingFile.path
        guard FileManager.default.fileExists(atPath: pairingPath) else {
            throw GoldenNuggetError(
                "PosterBoard (AirCard): no pairing file. Import a pairing file first.")
        }

        let major = Int(deviceVersion.split(separator: ".").first ?? "0") ?? 0
        let structVersion = major <= 16 ? 59 : 61

        let container = try await Airlift.appContainer(
            pairingPath: pairingPath, bundleID: "com.apple.PosterBoard")
        var normalizedContainer = container.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedContainer.hasSuffix("/") { normalizedContainer.removeLast() }
        log("PosterBoard (AirCard): injecting into \(normalizedContainer)")
        log("PosterBoard (AirCard): structure version \(structVersion) (iOS \(deviceVersion))")

        let fm = FileManager.default
        let workDir = fm.temporaryDirectory
            .appendingPathComponent("posterboard-airlift-\(UUID().uuidString)")
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        for (index, tendie) in tendies.enumerated() {
            log("PosterBoard (AirCard): [\(index + 1)/\(tendies.count)] '\(tendie.name)'…")
            if tendie.isUnsafeContainer {
                log("PosterBoard (AirCard): container pack — its descriptors are "
                    + "injected, but its database snapshot is NOT shipped (the fork "
                    + "never ships one either).")
            }
            let destination = workDir.appendingPathComponent(
                String(format: "%03d-%@", index, PosterBoard.sanitised(tendie.name)),
                conformingTo: .data)
            try tendie.extract(to: destination)

            let descriptors = findDescriptors(
                in: destination,
                defaultExt: tendie.posterType.extensionBundleID)
            log("PosterBoard (AirCard): found \(descriptors.count) descriptor(s)")

            for desc in descriptors {
                let targetUUID = UUID().uuidString.uppercased()
                let randomizedID = Int.random(in: 10_000...99_999)
                updatePlistIdentifiers(in: desc.url, randomizedID: randomizedID)

                let primaryParent = "\(normalizedContainer)/Library/Application Support/"
                    + "PRBPosterExtensionDataStore/\(structVersion)/Extensions/"
                    + "\(desc.ext)/descriptors"
                try await Airlift.injectFolder(
                    pairingPath: pairingPath,
                    folderPath: desc.url.path,
                    targetParentDir: primaryParent,
                    destName: targetUUID)
                log("PosterBoard (AirCard): injected \(targetUUID) for \(desc.ext)")

                // Fork's dual-inject on iOS 18+: the same descriptor under the
                // modern .Posters.<Name>App extension. Best-effort, like the fork.
                var modernExt: String?
                if desc.ext == "com.apple.WallpaperKit.CollectionsPoster" {
                    modernExt = "com.apple.Posters.CollectionsPosterApp"
                } else if desc.ext == "com.apple.MercuryPoster" {
                    modernExt = "com.apple.Posters.MercuryPosterApp"
                }
                if let modernExt, major >= 18 {
                    let modernParent = "\(normalizedContainer)/Library/Application Support/"
                        + "PRBPosterExtensionDataStore/\(structVersion)/Extensions/"
                        + "\(modernExt)/descriptors"
                    try? await Airlift.injectFolder(
                        pairingPath: pairingPath,
                        folderPath: desc.url.path,
                        targetParentDir: modernParent,
                        destName: targetUUID)
                }
            }
        }

        // Fork's refresh preferences, verbatim keys: force the cache refresh
        // and file-protections reset, then the persisted / migrated bundle
        // lists. Written to the container's Preferences and (best-effort)
        // to the mobile global Preferences, exactly like the fork.
        log("PosterBoard (AirCard): forcing PosterBoard cache refresh…")
        let stagePrefDir = workDir.appendingPathComponent("prefs")
        try fm.createDirectory(at: stagePrefDir, withIntermediateDirectories: true)
        let prefDict: [String: Any] = [
            "PBF_RESET_FILE_PROTECTIONS": true,
            "PBF_LOCALE_DID_CHANGE": true,
            "PersistedPosterContainerBundleIdentifiers": [
                "com.apple.Posters.CollectionsPosterApp",
                "com.apple.WallpaperKit.CollectionsPoster",
                "com.apple.MercuryPoster",
                "com.apple.Posters.MercuryPosterApp",
                "com.apple.PhotosUIPrivate.PhotosPosterProvider",
            ],
            "CompletedPosterBundleIdentifierMigrations": [
                "com.apple.Posters.UnityPosterApp.ExtragalacticPoster",
                "com.apple.Posters.WeatherPosterApp.WeatherPoster",
                "com.apple.Posters.UnityPosterApp.Unity2025Poster",
                "com.apple.Posters.UnityPosterApp.UnityPosterExtension",
                "com.apple.Posters.UnityPosterApp.RhizomePoster",
                "com.apple.Posters.KaleidoscopePosterApp.KaleidoscopePoster",
            ],
        ]
        let prefData = try PropertyListSerialization.data(
            fromPropertyList: prefDict, format: .binary, options: 0)
        try prefData.write(to: stagePrefDir.appendingPathComponent(
            "com.apple.PosterBoard.unprotectedUserDefaults.plist"))
        try await Airlift.writeDir(
            pairingPath: pairingPath,
            sourceDir: stagePrefDir.path,
            targetDir: "\(normalizedContainer)/Library/Preferences")
        try? await Airlift.writeDir(
            pairingPath: pairingPath,
            sourceDir: stagePrefDir.path,
            targetDir: "/var/mobile/Library/Preferences")

        // The fork leaves respring to a separate button; this port resprings
        // here so the wallpapers go live without a second tap. A failed
        // respring does not fail the run — the files already landed — but
        // the user must then reboot manually.
        do {
            try await Airlift.respring()
            log("PosterBoard (AirCard): resprung — open Lock Screen settings or "
                + "long-press the lock screen to choose the new wallpaper.")
        } catch {
            log("PosterBoard (AirCard): injected, but the respring failed "
                + "(\(error.localizedDescription)) — reboot the device manually "
                + "so the store picks the new wallpapers up.")
        }
    }

    // MARK: - Descriptor discovery (fork's findDescriptorsWithExtensions)

    private static func isDescriptorFolder(_ url: URL) -> Bool {
        let fm = FileManager.default
        let name = url.lastPathComponent
        // Folders that merely group descriptors are not descriptors.
        // (Names as read in the fork; the list there is longer than the
        // fragment quoted here, but only evidenced names are used.)
        if ["mercury-descriptors", "mercurydescriptors",
            "video-descriptors", "videodescriptors"].contains(name.lowercased()) {
            return false
        }
        if fm.fileExists(atPath: url.appendingPathComponent("versions").path) { return true }
        if fm.fileExists(atPath: url.appendingPathComponent("providerInfo.plist").path) { return true }
        if fm.fileExists(atPath: url.appendingPathComponent(
            "com.apple.posterkit.provider.descriptor.identifier").path) { return true }
        if fm.fileExists(atPath: url.appendingPathComponent("Wallpaper.plist").path) { return true }
        if url.pathExtension.lowercased() == "wallpaper" { return true }
        return false
    }

    private static func determineExtension(for folderURL: URL,
                                           defaultExt: String) -> String {
        let pathLower = folderURL.path.lowercased()
        let components = folderURL.pathComponents
        for i in 0..<components.count {
            if components[i].lowercased() == "extensions", i + 1 < components.count,
               components[i + 1].contains(".") {
                return components[i + 1]
            }
            if components[i].lowercased() == "descriptors", i > 0 {
                let cand = components[i - 1]
                if cand.contains(".") && !cand.lowercased().contains("store") {
                    return cand
                }
            }
        }
        let metadataURL = folderURL.appendingPathComponent(
            "com.apple.posterkit.provider.identifierURL.suggestionMetadata.plist")
        if let data = try? Data(contentsOf: metadataURL),
           let plist = try? PropertyListSerialization.propertyList(
               from: data, options: [], format: nil) as? [String: Any],
           let objects = plist["$objects"] as? [Any] {
            for obj in objects {
                if let str = obj as? String, str.hasPrefix("com.apple."),
                   str.contains("Poster") {
                    return str
                }
            }
        }
        let descIdURL = folderURL.appendingPathComponent(
            "com.apple.posterkit.provider.descriptor.identifier")
        if let descId = try? String(contentsOf: descIdURL, encoding: .utf8) {
            let trimmed = descId.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("v6") || trimmed.hasPrefix("v5")
                || trimmed.hasPrefix("v4") || trimmed.contains(".color") {
                return "com.apple.MercuryPoster"
            }
        }
        if pathLower.contains("mercury") { return "com.apple.MercuryPoster" }
        if pathLower.contains("video") || pathLower.contains("photo") {
            return "com.apple.PhotosUIPrivate.PhotosPosterProvider"
        }
        if pathLower.contains("collection") || pathLower.contains("wallpaperkit") {
            return "com.apple.WallpaperKit.CollectionsPoster"
        }
        if pathLower.contains("kaleidoscope") {
            return "com.apple.Posters.KaleidoscopePosterApp.KaleidoscopePoster"
        }
        if pathLower.contains("unity") {
            return "com.apple.Posters.UnityPosterApp.UnityPosterExtension"
        }
        return defaultExt
    }

    private static func findDescriptors(in rootURL: URL,
                                        defaultExt: String) -> [(ext: String, url: URL)] {
        if isDescriptorFolder(rootURL) {
            return [(ext: determineExtension(for: rootURL, defaultExt: defaultExt),
                     url: rootURL)]
        }
        let fm = FileManager.default
        var results: [(ext: String, url: URL)] = []
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]) else {
            return [(ext: defaultExt, url: rootURL)]
        }
        while let itemURL = enumerator.nextObject() as? URL {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: itemURL.path, isDirectory: &isDir),
                  isDir.boolValue else { continue }
            if itemURL.lastPathComponent.hasPrefix(".")
                || itemURL.lastPathComponent == "__MACOSX" {
                enumerator.skipDescendants()
                continue
            }
            if isDescriptorFolder(itemURL) {
                results.append((ext: determineExtension(for: itemURL,
                                                        defaultExt: defaultExt),
                                url: itemURL))
                enumerator.skipDescendants()
            }
        }
        return results.isEmpty ? [(ext: defaultExt, url: rootURL)] : results
    }

    // MARK: - Plist identifier randomization (fork's updatePlistIdentifiers)

    private static func updatePlistIdentifiers(in folderURL: URL,
                                               randomizedID: Int) {
        // A descriptor WITH suggestion metadata is pre-packaged with matching
        // descriptor/wallpaper identifiers — randomizing only Wallpaper.plist
        // would desynchronize PosterKit's suggestion lookup, so the fork
        // leaves such descriptors alone, and so does this port.
        let suggestionMetadataURL = folderURL.appendingPathComponent(
            "com.apple.posterkit.provider.identifierURL.suggestionMetadata.plist")
        if FileManager.default.fileExists(atPath: suggestionMetadataURL.path) { return }

        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]) else { return }
        while let fileURL = enumerator.nextObject() as? URL {
            let fileName = fileURL.lastPathComponent
            if fileName == "com.apple.posterkit.provider.descriptor.identifier" {
                // ONLY randomize a pure-integer identifier. Mercury/Unity/
                // Kaleidoscope identifiers are required string symbols
                // ("v6x.colorA", "Unity2025") — overwriting them breaks lookup.
                if let content = try? String(contentsOf: fileURL, encoding: .utf8),
                   Int(content.trimmingCharacters(in: .whitespacesAndNewlines)) != nil {
                    try? "\(randomizedID)".data(using: .utf8)?.write(to: fileURL)
                }
            } else if fileName == "com.apple.posterkit.provider.contents.userInfo" {
                if let data = try? Data(contentsOf: fileURL),
                   var plist = (try? PropertyListSerialization.propertyList(
                       from: data, options: .mutableContainers,
                       format: nil)) as? [String: Any],
                   plist["wallpaperRepresentingIdentifier"] != nil {
                    plist["wallpaperRepresentingIdentifier"] = randomizedID
                    if let updated = try? PropertyListSerialization.data(
                        fromPropertyList: plist, format: .binary, options: 0) {
                        try? updated.write(to: fileURL)
                    }
                }
            } else if fileName.hasSuffix("Wallpaper.plist") {
                if let data = try? Data(contentsOf: fileURL),
                   var plist = (try? PropertyListSerialization.propertyList(
                       from: data, options: .mutableContainers,
                       format: nil)) as? [String: Any] {
                    plist["identifier"] = randomizedID
                    if let updated = try? PropertyListSerialization.data(
                        fromPropertyList: plist, format: .binary, options: 0) {
                        try? updated.write(to: fileURL)
                    }
                }
            }
        }
    }
}
