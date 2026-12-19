import AppKit
import Foundation

/// Monitors `NSPasteboard.general` on macOS and synchronizes text/PNG clipboard
/// updates bidirectionally with the remote Linux daemon while preventing echo loops.
@MainActor
public final class ClipboardBridge {
    public static let maxClipboardBytes = 4 * 1024 * 1024

    public var isEnabled: Bool = true
    public var onLocalClipboardChanged: ((_ mimeType: String, _ data: Data) -> Void)?

    private var timer: Timer?
    private var lastSyncedChangeCount: Int

    public init() {
        self.lastSyncedChangeCount = NSPasteboard.general.changeCount
    }

    public func start() {
        stop()
        lastSyncedChangeCount = NSPasteboard.general.changeCount
        timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollPasteboard()
            }
        }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Pushes the current macOS clipboard immediately (e.g., right after connecting).
    public func syncCurrentClipboardNow() {
        guard isEnabled else { return }
        lastSyncedChangeCount = NSPasteboard.general.changeCount
        if let (mime, data) = readLocalPasteboard() {
            onLocalClipboardChanged?(mime, data)
        }
    }

    /// Applies clipboard data copied inside a remote Linux Wayland app onto macOS `NSPasteboard`.
    public func applyRemoteClipboard(mimeType: String, data: Data) {
        guard isEnabled, !data.isEmpty, data.count <= Self.maxClipboardBytes else { return }
        let pb = NSPasteboard.general
        if mimeType.hasPrefix("text/plain") {
            guard let text = String(data: data, encoding: .utf8) else { return }
            pb.clearContents()
            pb.setString(text, forType: .string)
            lastSyncedChangeCount = pb.changeCount
        } else if mimeType == "image/png" {
            pb.clearContents()
            pb.setData(data, forType: .png)
            lastSyncedChangeCount = pb.changeCount
        }
    }

    private func pollPasteboard() {
        guard isEnabled else { return }
        let currentCount = NSPasteboard.general.changeCount
        guard currentCount != lastSyncedChangeCount else { return }
        lastSyncedChangeCount = currentCount
        if let (mime, data) = readLocalPasteboard() {
            onLocalClipboardChanged?(mime, data)
        }
    }

    private func readLocalPasteboard() -> (String, Data)? {
        let pb = NSPasteboard.general
        if let text = pb.string(forType: .string), !text.isEmpty {
            let data = Data(text.utf8)
            if data.count <= Self.maxClipboardBytes {
                return ("text/plain;charset=utf-8", data)
            }
        }
        if let png = pb.data(forType: .png), !png.isEmpty, png.count <= Self.maxClipboardBytes {
            return ("image/png", png)
        }
        return nil
    }
}
