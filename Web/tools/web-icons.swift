// Video Loader – PNG icons of the web app, rendered from the app icon (Icon/VideoLoader.icon) at build time.
//
//   swift Web/tools/web-icons.swift <output dir>      (build.sh web calls it for <package>/app)
//
// Writes, all with a transparent background:
//   apple-touch-icon.png   180×180  iOS home screen (Safari)
//   icon-192.png, icon-512.png       manifest
// and, opaque and full-bleed:
//   icon-maskable.png      1024×1024  manifest for Safari on the Mac only (serve_manifest in server/lib/core.php)
// The background layer is left out and the glass layers use their "(dark)" artwork (blue sphere, light blue triangle,
// like icon.svg), which reads on light and dark home screens alike.
//
// ictool (Icon Composer, part of Xcode) always puts a fill under the layers. So the icon is rendered twice, on solid
// black and on solid white, and the difference gives each pixel's opacity: glass, shadows and highlights stay
// semi-transparent instead of being cut out. The glass rim of the (now empty) icon shape is faded out.
import AppKit // NSImage renders the SVG background
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let fm = FileManager.default
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let iconDoc = root.appendingPathComponent("Icon/VideoLoader.icon")
let developer = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] ?? "/Applications/Xcode.app/Contents/Developer"
let ictool = URL(fileURLWithPath: developer).deletingLastPathComponent()
    .appendingPathComponent("Applications/Icon Composer.app/Contents/Executables/ictool")
let size = 1024

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("web-icons: error: \(message)\n".utf8))
    exit(1)
}

guard CommandLine.arguments.count == 2 else { fail("usage: swift web-icons.swift <output dir>") }
let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

let work = fm.temporaryDirectory.appendingPathComponent("videoloader-web-icons-\(UUID().uuidString)")
defer { try? fm.removeItem(at: work) }

/// A copy of the icon document without the background group, with a solid fill of `gray` (0 or 1) and the dark
/// artwork on every layer.
func variant(gray: Int) -> URL {
    let doc = work.appendingPathComponent("fill-\(gray).icon")
    do {
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.copyItem(at: iconDoc, to: doc)
        let jsonURL = doc.appendingPathComponent("icon.json")
        guard var json = try JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any],
              let groups = json["groups"] as? [[String: Any]] else { fail("\(iconDoc.path)/icon.json has no groups") }
        let g = "\(gray).00000"
        json["fill"] = ["solid": "srgb:\(g),\(g),\(g),1.00000"]
        json["groups"] = groups.filter { ($0["name"] as? String) != "Background" }.map { group -> [String: Any] in
            var group = group
            group["layers"] = (group["layers"] as? [[String: Any]] ?? []).map { layer -> [String: Any] in
                var layer = layer
                let specs = layer["image-name-specializations"] as? [[String: Any]] ?? []
                let dark = specs.first { ($0["appearance"] as? String) == "dark" } ?? specs.first { $0["appearance"] == nil }
                if let dark { layer["image-name-specializations"] = [["value": dark["value"] ?? ""]] }
                return layer
            }
            return group
        }
        try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted]).write(to: jsonURL)
    } catch {
        fail("cannot prepare \(iconDoc.path): \(error.localizedDescription)")
    }
    return doc
}

/// Renders `doc` with ictool and returns premultiplied sRGB RGBA pixels, composited onto `gray`.
func render(_ doc: URL, gray: Int) -> [UInt8] {
    let png = work.appendingPathComponent("fill-\(gray).png")
    let p = Process()
    p.executableURL = ictool
    p.arguments = [doc.path, "--export-image", "--output-file", png.path, "--platform", "iOS", "--rendition", "Default",
                   "--width", "\(size)", "--height", "\(size)", "--scale", "1"]
    p.standardOutput = FileHandle.nullDevice
    do { try p.run() } catch { fail("cannot start ictool at \(ictool.path) (Xcode with Icon Composer needed)") }
    p.waitUntilExit()
    guard p.terminationStatus == 0, let src = CGImageSourceCreateWithURL(png as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { fail("ictool could not render \(iconDoc.path)") }
    var pixels = [UInt8](repeating: 0, count: size * size * 4)
    let ctx = CGContext(data: &pixels, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let full = CGRect(x: 0, y: 0, width: size, height: size)
    ctx.setFillColor(CGColor(gray: CGFloat(gray), alpha: 1))
    ctx.fill(full) // ictool leaves the outside of the icon shape transparent
    ctx.draw(image, in: full)
    return pixels
}

let onBlack = render(variant(gray: 0), gray: 0)
let onWhite = render(variant(gray: 1), gray: 1)

// Over black a pixel shows colour·α, over white colour·α + (1 − α): the difference is 1 − α.
var matte = [UInt8](repeating: 0, count: size * size * 4)
for y in 0..<size {
    // Superellipse distance from the centre (≈ the icon shape): 1 at its edge. The rim of the empty shape sits
    // there; the artwork (tray and its shadow included) ends well inside 0.9.
    let ny = abs(2 * (Double(y) + 0.5) / Double(size) - 1)
    for x in 0..<size {
        let nx = abs(2 * (Double(x) + 0.5) / Double(size) - 1)
        let d = pow(pow(nx, 5) + pow(ny, 5), 0.2)
        let keep = min(1, max(0, (0.95 - d) / 0.04))
        let o = (y * size + x) * 4
        var diff = 0.0
        for c in 0..<3 { diff += Double(onWhite[o + c]) - Double(onBlack[o + c]) }
        let alpha = min(255, max(0, 255 - diff / 3)) * keep
        for c in 0..<3 { matte[o + c] = UInt8(min(Double(onBlack[o + c]) * keep, alpha).rounded()) }
        matte[o + 3] = UInt8(alpha.rounded())
    }
}
let mctx = CGContext(data: &matte, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                     space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
let icon = mctx.makeImage()!

// Safari on the Mac bakes the manifest icon into the web app as a fixed picture: a transparent icon ends up on a
// white tile, in dark mode too. It prefers a "maskable" icon, so it gets the Mac app's dark look: the dark background
// of the icon document, full-bleed, under the artwork above. Safari cuts its own icon shape out of it; an icon
// rendered by ictool would show ictool's slightly different shape as a dark border in the corners.
func maskable() -> CGImage {
    let svg = iconDoc.appendingPathComponent("Assets/Background (dark).svg")
    var rect = CGRect(x: 0, y: 0, width: size, height: size)
    guard let background = NSImage(contentsOf: svg)?.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
        fail("cannot render \(svg.path)")
    }
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.draw(background, in: rect)
    ctx.draw(icon, in: rect)
    return ctx.makeImage()!
}

func write(_ px: Int, _ name: String, _ image: CGImage = icon) {
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: px, height: px))
    let url = out.appendingPathComponent(name)
    guard let image = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { fail("cannot write \(url.path)") }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fail("cannot write \(url.path)") }
}

do { try fm.createDirectory(at: out, withIntermediateDirectories: true) } catch { fail("cannot create \(out.path)") }
write(180, "apple-touch-icon.png")
write(192, "icon-192.png")
write(512, "icon-512.png")
write(size, "icon-maskable.png", maskable())
