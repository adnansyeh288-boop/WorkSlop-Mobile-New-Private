import Foundation

/// The manifest-format fork, spelled once (root-fix #6, closes A F07/F08).
///
/// iOS 26 speaks the legacy MBDB manifest and can have a backup built
/// for it from nothing; iOS 27 and later speak the modern sqlite
/// `Manifest.db` and must keep the device's own state. Every site that
/// chooses between those two worlds uses `isModernManifest` on the
/// major component, so a future major can no longer take the
/// protective path in one menu and the legacy path in another.
///
/// This is a FORMAT predicate, not a method-availability gate: the
/// Partial-27 family (`applyIOS27PartialRestore`,
/// `removeAppliedTweaksPartial27`, icon Remove on 27) keeps its own
/// `major == 27` gates, because those methods are named for 27 and
/// unproven anywhere else. On a future major they must refuse, not
/// silently follow this predicate.
///
/// `checkBranchIntegrity` is the one branch-integrity guard, shared by
/// `deliver`, protective Remove, and page reset (previously deliver
/// and Remove each carried their own copy and page reset carried
/// none — A F07). It re-reads the device version through the same
/// path the caller resolved it from, logs the `[BRANCH]` line in the
/// exact format the old copies used, and stops the run BEFORE any
/// backup or restore work when the two reads disagree on the major
/// component or the re-read is unreadable.
enum ManifestFork {
    static func major(of version: String) -> Int {
        Int(version.split(separator: ".").first ?? "0") ?? 0
    }

    static func isModernManifest(major: Int) -> Bool { major >= 27 }

    static func checkBranchIntegrity(resolvedVersion: String) async throws -> (major: Int, branchLine: String) {
        let initialMajor = major(of: resolvedVersion)
        let reread = await DeviceIdentity.read()
        let rereadMajor = major(of: reread.version)
        let fork = isModernManifest(major: initialMajor) ? "protective" : "partial"
        let line = "[BRANCH] initial read: \(resolvedVersion) (major \(initialMajor)); "
            + "pre-fork re-read: \(reread.version.isEmpty ? "unreadable" : reread.version) "
            + "(major \(rereadMajor)); fork: \(fork)"
        guard !reread.version.isEmpty, rereadMajor == initialMajor else {
            throw GoldenNuggetError(
                "Device version read changed during setup (was \(resolvedVersion), now "
                + "\(reread.version.isEmpty ? "unreadable" : reread.version)) "
                + "— run stopped before any backup or restore. Reconnect the tunnel and retry.")
        }
        return (major: initialMajor, branchLine: line)
    }
}
