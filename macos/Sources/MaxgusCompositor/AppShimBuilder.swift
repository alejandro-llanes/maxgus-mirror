import AppKit
import CoreGraphics
import Foundation

/// Cross-process notification names shared between `MaxgusMirrorApp` and launched
/// `MaxgusAppProxy` runtime bundles so live settings (stream mode, Cmd->Ctrl,
/// clipboard sync, server disconnect) propagate instantly.
public enum MaxgusProxyIPC {
    public static let settingsChangedNotification = Notification.Name("com.maxgus.mirror.proxy.settingsChanged")
    public static let disconnectHostNotification = Notification.Name("com.maxgus.mirror.proxy.disconnectHost")
}

/// Pure-Swift Apple `.icns` encoder (PNG-compressed `ic07`/`ic08`/`ic09` chunks)
/// so runtime app shims display crisp Retina icons in the macOS Dock & Cmd+Tab switcher
/// without shelling out to `sips` or `iconutil`.
public enum ICNSEncoder {
    private static let chunkSpecs: [(ostype: String, pixels: Int)] = [
        ("ic07", 128),
        ("ic08", 256),
        ("ic09", 512),
    ]

    /// Encodes `image` into a valid Apple `.icns` file payload.
    public static func encode(image: NSImage) -> Data? {
        var chunks = Data()
        for (ostype, px) in chunkSpecs {
            guard let png = renderSquarePNG(image: image, pixels: px),
                  let tagBytes = ostype.data(using: .ascii),
                  tagBytes.count == 4 else {
                continue
            }
            let chunkLen = UInt32(8 + png.count)
            var lenBE = chunkLen.bigEndian
            chunks.append(tagBytes)
            withUnsafeBytes(of: &lenBE) { chunks.append(contentsOf: $0) }
            chunks.append(png)
        }
        guard !chunks.isEmpty else { return nil }

        var out = Data(capacity: 8 + chunks.count)
        out.append(contentsOf: [0x69, 0x63, 0x6E, 0x73]) // "icns"
        var totalBE = UInt32(8 + chunks.count).bigEndian
        withUnsafeBytes(of: &totalBE) { out.append(contentsOf: $0) }
        out.append(chunks)
        return out
    }

    /// Renders `image` scaled proportionally into a transparent square `pixels x pixels` PNG.
    public static func renderSquarePNG(image: NSImage, pixels: Int) -> Data? {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixels,
            height: pixels,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high

        var proposedRect = NSRect(x: 0, y: 0, width: pixels, height: pixels)
        guard let cgSrc = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
            return nil
        }

        // Preserve aspect ratio with slight optical margin so icons sit cleanly in the macOS Dock.
        let srcW = CGFloat(max(1, cgSrc.width))
        let srcH = CGFloat(max(1, cgSrc.height))
        let pad = CGFloat(pixels) * 0.06
        let maxSide = CGFloat(pixels) - pad * 2
        let scale = min(maxSide / srcW, maxSide / srcH)
        let drawW = srcW * scale
        let drawH = srcH * scale
        let drawRect = CGRect(
            x: (CGFloat(pixels) - drawW) * 0.5,
            y: (CGFloat(pixels) - drawH) * 0.5,
            width: drawW,
            height: drawH
        )
        ctx.draw(cgSrc, in: drawRect)

        guard let outCG = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: outCG)
        return rep.representation(using: .png, properties: [:])
    }

    /// Generates a clean macOS-style fallback icon when a Linux app has no `.desktop` icon.
    public static func makeFallbackIcon(appName: String, pixels: Int = 256) -> NSImage {
        let size = NSSize(width: pixels, height: pixels)
        let img = NSImage(size: size)
        img.lockFocus()
        defer { img.unlockFocus() }

        let inset = CGFloat(pixels) * 0.08
        let rect = NSRect(x: inset, y: inset, width: size.width - inset * 2, height: size.height - inset * 2)
        let radius = rect.width * 0.22
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        let gradient = NSGradient(
            starting: NSColor(calibratedRed: 0.16, green: 0.34, blue: 0.68, alpha: 1.0),
            ending: NSColor(calibratedRed: 0.10, green: 0.56, blue: 0.68, alpha: 1.0)
        )
        gradient?.draw(in: path, angle: -45)

        let letter = String(appName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()
        let glyph = letter.isEmpty ? "L" : letter
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: CGFloat(pixels) * 0.44, weight: .bold),
            .foregroundColor: NSColor.white,
        ]
        let str = NSAttributedString(string: glyph, attributes: attrs)
        let strSize = str.size()
        str.draw(at: NSPoint(
            x: (size.width - strSize.width) * 0.5,
            y: (size.height - strSize.height) * 0.5
        ))
        return img
    }
}

/// Builds lightweight per-app macOS runtime `.app` shim bundles under
/// `~/Library/Application Support/MaxgusMirror/AppShims/` so every launched remote Linux
/// application displays its own icon and name in the macOS Dock, Cmd+Tab switcher,
/// Menu Bar, and Window Titlebar without adding anything to `/Applications`.
public enum AppShimBuilder {
    public enum ShimError: LocalizedError {
        case proxyBinaryMissing(String)
        case plistWriteFailed(String)

        public var errorDescription: String? {
            switch self {
            case .proxyBinaryMissing(let path):
                "MaxgusAppProxy executable not found (searched near \(path))"
            case .plistWriteFailed(let msg):
                "Failed to write runtime app Info.plist: \(msg)"
            }
        }
    }

    public static func defaultShimsDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport
            .appendingPathComponent("MaxgusMirror", isDirectory: true)
            .appendingPathComponent("AppShims", isDirectory: true)
    }

    /// Locates the bundled `MaxgusAppProxy` executable next to the running `MaxgusMirrorApp` binary.
    public static func locateProxyBinary() -> URL? {
        if let exeDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            let candidate = exeDir.appendingPathComponent("MaxgusAppProxy")
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        let arg0Dir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let sibling = arg0Dir.appendingPathComponent("MaxgusAppProxy")
        if FileManager.default.isExecutableFile(atPath: sibling.path) {
            return sibling
        }
        return nil
    }

    public static func sanitizeIdentifierComponent(_ raw: String) -> String {
        let mapped = raw.lowercased().map { ch -> Character in
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-") {
                return ch
            }
            return "-"
        }
        let collapsed = String(mapped)
            .replacingOccurrences(of: "--+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return collapsed.isEmpty ? "app" : collapsed
    }

    /// Creates or updates a runtime `.app` shim bundle for `(host, appID)` with the app's
    /// real display name and `.icns` icon.
    public static func prepareRuntimeShim(
        host: String,
        appID: String,
        appName: String,
        icon: NSImage?,
        proxyBinaryURL: URL,
        shimsDirectory: URL = defaultShimsDirectory()
    ) throws -> URL {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: proxyBinaryURL.path) else {
            throw ShimError.proxyBinaryMissing(proxyBinaryURL.path)
        }

        let safeHost = sanitizeIdentifierComponent(host)
        let safeApp = sanitizeIdentifierComponent(appID)
        let cleanDisplayName = appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? appID
            : appName.trimmingCharacters(in: .whitespacesAndNewlines)

        let bundleName = "\(safeHost)-\(safeApp).app"
        let bundleURL = shimsDirectory.appendingPathComponent(bundleName, isDirectory: true)
        let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSDir = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        let resourcesDir = contentsURL.appendingPathComponent("Resources", isDirectory: true)

        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

        // Copy `MaxgusAppProxy` into the shim bundle when missing or updated.
        let destBinary = macOSDir.appendingPathComponent("MaxgusAppProxy")
        var needsCopy = !fm.fileExists(atPath: destBinary.path)
        if !needsCopy,
           let srcAttrs = try? fm.attributesOfItem(atPath: proxyBinaryURL.path),
           let dstAttrs = try? fm.attributesOfItem(atPath: destBinary.path) {
            let srcSize = srcAttrs[.size] as? NSNumber
            let dstSize = dstAttrs[.size] as? NSNumber
            let srcMod = srcAttrs[.modificationDate] as? Date
            let dstMod = dstAttrs[.modificationDate] as? Date
            if srcSize != dstSize || srcMod != dstMod {
                needsCopy = true
            }
        }
        if needsCopy {
            if fm.fileExists(atPath: destBinary.path) {
                try? fm.removeItem(at: destBinary)
            }
            try fm.copyItem(at: proxyBinaryURL, to: destBinary)
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destBinary.path)
        }

        // Write `AppIcon.icns` and `AppIcon.png` from the Linux app's icon (or clean fallback).
        let effectiveIcon = icon ?? ICNSEncoder.makeFallbackIcon(appName: cleanDisplayName)
        let icnsURL = resourcesDir.appendingPathComponent("AppIcon.icns")
        if let icnsData = ICNSEncoder.encode(image: effectiveIcon) {
            try? icnsData.write(to: icnsURL, options: [.atomic])
        }
        let pngURL = resourcesDir.appendingPathComponent("AppIcon.png")
        if let pngData = ICNSEncoder.renderSquarePNG(image: effectiveIcon, pixels: 256) {
            try? pngData.write(to: pngURL, options: [.atomic])
        }

        // Write `Info.plist` with the Linux app's own name & unique bundle identifier.
        let bundleID = "com.maxgus.mirror.shim.\(safeHost).\(safeApp)"
        let plist: [String: Any] = [
            "CFBundleDevelopmentRegion": "en",
            "CFBundleDisplayName": cleanDisplayName,
            "CFBundleExecutable": "MaxgusAppProxy",
            "CFBundleIconFile": "AppIcon",
            "CFBundleIdentifier": bundleID,
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": cleanDisplayName,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0.0",
            "CFBundleVersion": "1",
            "LSMinimumSystemVersion": "15.0",
            "NSHighResolutionCapable": true,
            "NSPrincipalClass": "NSApplication",
            "NSLocalNetworkUsageDescription": "Maxgus-mirror connects over your local network via QUIC + mTLS to stream \(cleanDisplayName).",
        ]
        do {
            let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try plistData.write(to: contentsURL.appendingPathComponent("Info.plist"), options: [.atomic])
        } catch {
            throw ShimError.plistWriteFailed(error.localizedDescription)
        }

        // Touch bundle timestamp so macOS Dock picks up updated icons immediately.
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: bundleURL.path)
        return bundleURL
    }
}
