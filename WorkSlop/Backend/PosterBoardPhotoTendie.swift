import Foundation
import UIKit
import ZIPFoundation

/// Photo → .tendies generator (WorkSlop v5, CAPlayground-format pack).
///
/// A .tendies file is a plain ZIP of a `descriptors/` tree — no encryption,
/// no root manifest. This builder writes exactly one descriptor, in the
/// stock Clownfish shape the app's converter already produces, so the
/// generated pack rides the existing PosterBoard page Apply (AirCard)
/// with zero apply-path changes:
///
/// ```
/// descriptors/<UUID>/
///   versions/1/
///     contents/
///       <id>.Clownfish-<class>.wallpaper/
///         Wallpaper.plist
///         <id>.Clownfish_Background-<class>.ca/   (the square, bottom-anchored)
///         <id>.Clownfish_Foreground-<class>.ca/   (synthesised empty plane)
///       com.apple.posterkit.provider.contents.userInfo
///       .com.apple.posterkit.provider.contents.configurableOptions.plist
///     com.apple.posterkit.provider.instance.renderingConfiguration.plist
///   com.apple.posterkit.provider.descriptor.identifier
/// ```
///
/// "Force the bottom square" is geometry, not a plist flag — no square
/// key exists anywhere in the format. The photo is rendered 1:1 and its
/// CAML layer is `side × side` points, anchored so its bottom edge sits
/// on the document's bottom edge. The document itself stays full
/// portrait: the area above the square is whatever PosterKit paints
/// behind a plane that covers only the bottom square, which is exactly
/// what a device test must confirm (it is not claimed here).
///
/// The empty Foreground plane is load-bearing, not decoration: the
/// converter's own comment records that a Clownfish pack with no
/// Foreground leaves the depth renderer with no foreground view
/// provider and traps WallpaperKit system-wide. The depth plists come
/// from the converter's archiver writers, unchanged.
enum PosterBoardPhotoTendie {

    /// The document this device's lock screen wants, in points + scale.
    /// Portrait-forced (min/max of the screen bounds): a wallpaper
    /// document is portrait even if the bounds happen to report
    /// landscape, and the 390×844@3 fallback is the converter's own.
    static func screenDocument() -> (width: Int, height: Int, scale: Int) {
        let bounds = UIScreen.main.bounds
        let scale = max(1, Int(UIScreen.main.scale.rounded()))
        guard !bounds.isEmpty else { return (390, 844, 3) }
        let width = max(1, Int(min(bounds.width, bounds.height).rounded()))
        let height = max(1, Int(max(bounds.width, bounds.height).rounded()))
        return (width, height, scale)
    }

    static func logicalScreenClass(width: Int, height: Int, scale: Int) -> String {
        "\(width)w-\(height)h@\(scale)x~iphone"
    }

    /// Build the pack from a photo and save it into the Tendies store
    /// (the same store the PosterBoard page's Apply reads). Returns the
    /// saved file name. Throws with a plain message on any failure, and
    /// never leaves a half-written pack in the store: the pack is
    /// validated by re-parsing it as a `PosterBoardTendie` (exactly one
    /// descriptor) before it is reported as generated.
    static func generate(from image: UIImage) throws -> String {
        let (docWidth, docHeight, scale) = screenDocument()
        let logicalClass = logicalScreenClass(width: docWidth, height: docHeight, scale: scale)
        let side = docWidth
        let sidePx = side * scale

        let jpeg = try squareJPEG(from: image, pixels: sidePx)

        // A fresh id for both the bundle/plane names and the plist
        // identifier. The apply path randomises identifiers anyway, so
        // this only has to be consistent inside this pack, not global.
        let assetID = Int.random(in: 1000...999_999)
        let family = PosterBoardConverter.clownfishFamily
        let bundle = "\(assetID).\(family)-\(logicalClass).wallpaper"
        let backgroundPlane = "\(assetID).\(family)_Background-\(logicalClass).ca"
        let foregroundPlane = "\(assetID).\(family)_Foreground-\(logicalClass).ca"

        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("posterboard-photo-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        let descriptorDir = work.appendingPathComponent("descriptors", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let versionDir = descriptorDir.appendingPathComponent("versions/1", isDirectory: true)
        let contentsDir = versionDir.appendingPathComponent("contents", isDirectory: true)
        let wallpaperDir = contentsDir.appendingPathComponent(bundle, isDirectory: true)
        let bgDir = wallpaperDir.appendingPathComponent(backgroundPlane, isDirectory: true)
        let bgAssets = bgDir.appendingPathComponent("assets", isDirectory: true)
        try fm.createDirectory(at: bgAssets, withIntermediateDirectories: true)

        // Background plane: one square image layer at the document's
        // bottom. Root is the full document (geometryFlipped, like the
        // converter's flat plane), so the layer's centre sits half a
        // side above the bottom edge and its bottom edge lands exactly
        // on the document's bottom edge.
        let caml = squarePlaneCAML(image: "photo.jpg", docWidth: Double(docWidth),
                                   docHeight: Double(docHeight), side: Double(side))
        try caml.write(to: bgDir.appendingPathComponent("main.caml"), atomically: true, encoding: .utf8)
        let index = PosterBoardTemplates.camlIndex(docWidth: docWidth, docHeight: docHeight,
                                                   layerName: "Background")
        try index.write(to: bgDir.appendingPathComponent("index.xml"), atomically: true, encoding: .utf8)
        try emptyAssetManifest.write(to: bgDir.appendingPathComponent("assetManifest.caml"),
                                     atomically: true, encoding: .utf8)
        try jpeg.write(to: bgAssets.appendingPathComponent("photo.jpg"))

        // Empty Foreground (converter-owned, depth-trap guard) + depth plists.
        _ = PosterBoardConverter.synthesizeForegroundPlane(
            wallpaperDir, docWidth: Double(docWidth), docHeight: Double(docHeight),
            pixelScale: scale, dirName: foregroundPlane)
        try PosterBoardConverter.writeDepthConfigs(wallpaperDir)

        let wallpaperPlist: [String: Any] = [
            "family": family,
            "logicalScreenClass": logicalClass,
            "identifier": assetID,
            "contentVersion": PosterBoardConverter.modernContentVersion,
            "disableAdaptiveTime": true,
            "maximumAdaptiveTimeMultiplier": PosterBoardConverter.defaultMaxAdaptiveTimeMultiplier,
            "assets": [
                "lockAndHome": [
                    "default": [
                        "type": "LayeredAnimation",
                        "identifier": assetID,
                        "backgroundAnimationFileName": backgroundPlane,
                        "foregroundAnimationFileName": foregroundPlane,
                    ] as [String: Any],
                ] as [String: Any],
            ] as [String: Any],
        ]
        // Keep the bundle name echoed in userInfo, the way the
        // converter's skeleton rename does: PosterKit resolves planes
        // through Wallpaper.plist but also relies on the on-disk name.
        try PosterBoardConverter.writePlist(wallpaperPlist,
                                            to: wallpaperDir.appendingPathComponent("Wallpaper.plist"))
        let userInfo: [String: Any] = ["wallpaperRepresentingFileName": bundle]
        try PosterBoardConverter.writePlist(userInfo,
            to: contentsDir.appendingPathComponent("com.apple.posterkit.provider.contents.userInfo"))
        try "\(assetID)".write(to: descriptorDir
            .appendingPathComponent("com.apple.posterkit.provider.descriptor.identifier"),
            atomically: true, encoding: .utf8)

        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "-", with: "")
        let zipName = "Photo-\(stamp).tendies"
        let zipURL = fm.temporaryDirectory.appendingPathComponent(zipName, conformingTo: .data)
        if fm.fileExists(atPath: zipURL.path) { try? fm.removeItem(at: zipURL) }
        do {
            let archive = try Archive(url: zipURL, accessMode: .create)
            // Entries must keep the `descriptors/` prefix: the pack
            // reader counts a descriptor off the `descriptors/` marker
            // in each entry path, so zipping relative to the descriptors
            // folder itself would parse back as zero descriptors.
            guard let walker = fm.enumerator(at: work, includingPropertiesForKeys: nil) else {
                throw GoldenNuggetError("Could not list the generated descriptor to zip it.")
            }
            for case let url as URL in walker {
                let relative = String(url.path.dropFirst(work.path.count + 1))
                try archive.addEntry(with: relative, relativeTo: work,
                                     compressionMethod: .deflate)
            }
        } catch {
            try? fm.removeItem(at: zipURL)
            throw error
        }

        guard TendiesStore.save(url: zipURL, kind: "Tendies") else {
            try? fm.removeItem(at: zipURL)
            throw GoldenNuggetError("The generated .tendies could not be saved into the Tendies store.")
        }
        try? fm.removeItem(at: zipURL)
        let saved = TendiesStore.dir(kind: "Tendies").appendingPathComponent(zipName)
        let parsed = try PosterBoardTendie(url: saved)
        guard parsed.descriptorCount == 1 else {
            try? fm.removeItem(at: saved.path)
            throw GoldenNuggetError(
                "The generated pack parsed back with \(parsed.descriptorCount) descriptors, not 1 — discarded.")
        }
        return zipName
    }

    // MARK: - Square render

    /// Centre-crop the photo to 1:1, then scale to `pixels` × `pixels`
    /// and encode as JPEG. A photo smaller than the target is scaled
    /// up rather than refused: a lock-screen square must be exactly
    /// the document width, and upscaling a small photo is visibly
    /// softer, not broken.
    private static func squareJPEG(from image: UIImage, pixels: Int) throws -> Data {
        guard let cg = image.cgImage else {
            throw GoldenNuggetError("The picked photo has no image data to render.")
        }
        let side = min(cg.width, cg.height)
        let crop = CGRect(x: (cg.width - side) / 2, y: (cg.height - side) / 2,
                          width: side, height: side)
        guard let cropped = cg.cropping(to: crop) else {
            throw GoldenNuggetError("The picked photo could not be cropped to a square.")
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: CGSize(width: pixels, height: pixels),
                                               format: format).image { _ in
            UIImage(cgImage: cropped).draw(in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        }
        guard let data = rendered.jpegData(compressionQuality: 0.95),
              let check = UIImage(data: data)?.cgImage, check.width == pixels else {
            throw GoldenNuggetError("The square photo could not be encoded as JPEG.")
        }
        return data
    }

    // MARK: - CAML

    /// Mirrors the converter's flat plane, except the image layer is
    /// the square at the document's bottom instead of a full-document
    /// layer. Same root attributes, same `assets/` contents reference,
    /// same empty-states shape (a still image has no state animation).
    private static func squarePlaneCAML(image: String, docWidth: Double,
                                        docHeight: Double, side: Double) -> String {
        func g(_ value: Double) -> String { String(format: "%g", value) }
        let centerX = docWidth / 2
        let centerY = docHeight - side / 2
        return """
            <?xml version="1.0" encoding="UTF-8"?>

            <caml xmlns="http://www.apple.com/CoreAnimation/1.0">
              <CALayer id="Background" allowsEdgeAntialiasing="1" allowsGroupOpacity="1" bounds="0 0 \(g(docWidth)) \(g(docHeight))" contentsFormat="RGBA8" cornerCurve="circular" geometryFlipped="1" hidden="0" name="Root Layer" position="\(g(docWidth / 2)) \(g(docHeight / 2))">
                <sublayers>
                  <CALayer allowsEdgeAntialiasing="1" allowsGroupOpacity="1" bounds="0 0 \(g(side)) \(g(side))" contentsFormat="RGBA8" cornerCurve="circular" name="\(PosterBoardConverter.xmlAttr(image))" position="\(g(centerX)) \(g(centerY))">
                    <contents type="CGImage" src="assets/\(PosterBoardConverter.xmlAttr(image))"/>
                  </CALayer>
                </sublayers>
              </CALayer>
            </caml>

            """
    }

    /// The converter's empty Mica manifest, repeated here because that
    /// constant is private: a plane bundle without one is incomplete.
    private static let emptyAssetManifest = """
        <?xml version="1.0" encoding="UTF-8"?>

        <caml xmlns="http://www.apple.com/CoreAnimation/1.0">
          <MicaAssetManifest>
            <modules type="NSArray"/>
          </MicaAssetManifest>
        </caml>

        """
}
