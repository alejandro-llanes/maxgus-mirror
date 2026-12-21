import AppKit
import CoreVideo
import MaxgusProtocol

/// Manages native macOS `NSWindow` instances backed by `MetalSurfaceView` for a single
/// remote Linux Wayland application session.
@MainActor
public final class RemoteSessionWindowManager: NSObject, NSWindowDelegate {
    public let sessionID: String
    public let appName: String
    public let hostLabel: String
    public let appIcon: NSImage?
    public let representedBundleURL: URL?
    public var mapCommandToControl: Bool = true
    public var sendDataMessage: (@Sendable (DataMessage) -> Void)?
    public var onRemoteClipboard: ((DataClipboardUpdate) -> Void)?
    public var onAllWindowsClosed: (() -> Void)?

    private var windows: [UInt32: NSWindow] = [:]
    private var popupParents: [UInt32: UInt32] = [:]
    private var views: [UInt32: MetalSurfaceView] = [:]
    private var surfaceIDByWindow: [ObjectIdentifier: UInt32] = [:]
    private var pendingResizeTask: [UInt32: Task<Void, Never>] = [:]
    private var liveResizingSurfaces: Set<UInt32> = []
    private var programmaticResizingSurfaces: Set<UInt32> = []
    private var lastUserResizeAt: [UInt32: Date] = [:]
    private var lastAppliedLogicalSize: [UInt32: CGSize] = [:]
    private var lastClampedConfigureSize: [UInt32: CGSize] = [:]

    public init(
        sessionID: String,
        mapCommandToControl: Bool = true,
        appName: String = "",
        hostLabel: String = "",
        appIcon: NSImage? = nil,
        representedBundleURL: URL? = nil
    ) {
        self.sessionID = sessionID
        self.mapCommandToControl = mapCommandToControl
        self.appName = appName
        self.hostLabel = hostLabel
        self.appIcon = appIcon
        self.representedBundleURL = representedBundleURL
        super.init()
    }

    public func setMapCommandToControl(_ enabled: Bool) {
        mapCommandToControl = enabled
        for view in views.values {
            view.mapCommandToControl = enabled
        }
    }

    /// Presents a `FrameUpdate` whose LZ4 payload was already decompressed off the main thread.
    public func handlePredecodedFrame(_ update: FrameUpdate, rawPixels: Data) {
        // Ignore stale frames that arrive after `WindowClosed` (or for unmapped surfaces)
        // so dismissing a dialog/popup can never resurrect a black phantom "Linux Window".
        guard let view = views[update.surfaceID] else { return }
        let scale = max(1, Int(update.scale))
        let logicalW = max(1, Int(update.width) / scale)
        let logicalH = max(1, Int(update.height) / scale)
        syncWindowContentSizeFromRemote(
            surfaceID: update.surfaceID,
            logicalWidth: logicalW,
            logicalHeight: logicalH
        )
        view.applyFrameUpdate(update, predecodedPixels: rawPixels)
    }

    /// Presents a `VideoFrame` already hardware-decoded off the main thread into an `IOSurface` `CVPixelBuffer`.
    public func handlePredecodedVideo(_ vf: VideoFrame, pixelBuffer: CVPixelBuffer) {
        guard let view = views[vf.surfaceID] else { return }
        let scale = max(1, Int(vf.scale))
        let logicalW = max(1, Int(vf.width) / scale)
        let logicalH = max(1, Int(vf.height) / scale)
        syncWindowContentSizeFromRemote(
            surfaceID: vf.surfaceID,
            logicalWidth: logicalW,
            logicalHeight: logicalH
        )
        view.applyDecodedPixelBuffer(pixelBuffer, scale: vf.scale)
    }

    public func handle(_ message: DataMessage) {
        switch message {
        case .windowOpened(let opened):
            openWindow(opened)
        case .popupOpened(let popup):
            openPopup(popup)
        case .windowMetadata(let meta):
            if let title = meta.title, let window = windows[meta.surfaceID] {
                applyTitleAndIcon(to: window, remoteTitle: title, fallbackAppID: meta.appID ?? "")
            }
        case .windowHints(let hints):
            applyWindowHints(hints)
        case .cursorShape(let cursor):
            for view in views.values {
                view.applyCursorShape(cursor.shape)
            }
        case .clipboardUpdate(let cb):
            onRemoteClipboard?(cb)
        case .frameUpdate(let update):
            guard let view = views[update.surfaceID] else { return }
            let scale = max(1, Int(update.scale))
            let logicalW = max(1, Int(update.width) / scale)
            let logicalH = max(1, Int(update.height) / scale)
            syncWindowContentSizeFromRemote(
                surfaceID: update.surfaceID,
                logicalWidth: logicalW,
                logicalHeight: logicalH
            )
            view.applyFrameUpdate(update)
        case .videoFrame(let vf):
            guard let view = views[vf.surfaceID] else { return }
            let scale = max(1, Int(vf.scale))
            let logicalW = max(1, Int(vf.width) / scale)
            let logicalH = max(1, Int(vf.height) / scale)
            syncWindowContentSizeFromRemote(
                surfaceID: vf.surfaceID,
                logicalWidth: logicalW,
                logicalHeight: logicalH
            )
            view.applyVideoFrame(vf)
        case .windowClosed(let closed):
            closeWindow(surfaceID: closed.surfaceID)
        case .sessionExited:
            closeAll()
        default:
            break
        }
    }

    /// Keeps `NSWindow` content size synced when a Linux app resizes itself (e.g., KCalc
    /// switching Scientific mode), without feeding `ConfigureWindow` back to the app (which
    /// otherwise causes CSD / snapped-size feedback loops like Firefox growing infinitely).
    private func syncWindowContentSizeFromRemote(
        surfaceID: UInt32,
        logicalWidth: Int,
        logicalHeight: Int
    ) {
        guard !liveResizingSurfaces.contains(surfaceID),
              popupParents[surfaceID] == nil,
              let window = windows[surfaceID] else { return }
        if let lastResize = lastUserResizeAt[surfaceID],
           Date().timeIntervalSince(lastResize) < 0.35 {
            return
        }

        let maxVisible = window.screen?.visibleFrame.size ?? NSScreen.main?.visibleFrame.size
        let clampedW = min(CGFloat(logicalWidth), maxVisible?.width ?? CGFloat(logicalWidth))
        let clampedH = min(CGFloat(logicalHeight), max(120, (maxVisible?.height ?? CGFloat(logicalHeight)) - 32))
        let newSize = CGSize(width: clampedW.rounded(), height: clampedH.rounded())
        let wasClamped = clampedW < CGFloat(logicalWidth) - 4 || clampedH < CGFloat(logicalHeight) - 4

        if lastAppliedLogicalSize[surfaceID] != newSize {
            lastAppliedLogicalSize[surfaceID] = newSize

            let current = window.contentLayoutRect.size
            if abs(current.width - newSize.width) > 2 || abs(current.height - newSize.height) > 2 {
                programmaticResizingSurfaces.insert(surfaceID)
                window.setContentSize(newSize)
                programmaticResizingSurfaces.remove(surfaceID)
            }
        }

        // If the remote app rendered taller/wider than the macOS visible screen, request it
        // to fit once per clamped dimension so pixels stay 1:1 without vertical squishing.
        if wasClamped && lastClampedConfigureSize[surfaceID] != newSize {
            lastClampedConfigureSize[surfaceID] = newSize
            lastUserResizeAt[surfaceID] = Date()
            sendConfigureForCurrentSize(window: window, surfaceID: surfaceID)
        } else if !wasClamped {
            lastClampedConfigureSize.removeValue(forKey: surfaceID)
        }
    }

    private func applyWindowHints(_ hints: WindowHints) {
        guard let window = windows[hints.surfaceID] else { return }
        if hints.minWidth > 0 || hints.minHeight > 0 {
            window.contentMinSize = NSSize(
                width: CGFloat(max(120, Int(hints.minWidth))),
                height: CGFloat(max(80, Int(hints.minHeight)))
            )
        }
        if hints.maxWidth > 0 || hints.maxHeight > 0 {
            window.contentMaxSize = NSSize(
                width: hints.maxWidth > 0 ? CGFloat(hints.maxWidth) : CGFloat.greatestFiniteMagnitude,
                height: hints.maxHeight > 0 ? CGFloat(hints.maxHeight) : CGFloat.greatestFiniteMagnitude
            )
        }
    }

    private func applyTitleAndIcon(to window: NSWindow, remoteTitle: String, fallbackAppID: String) {
        let trimmedRemote = remoteTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedApp = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let primaryTitle: String
        if !trimmedRemote.isEmpty {
            primaryTitle = trimmedRemote
        } else if !trimmedApp.isEmpty {
            primaryTitle = trimmedApp
        } else if !fallbackAppID.isEmpty {
            primaryTitle = fallbackAppID
        } else {
            primaryTitle = "Linux App"
        }

        window.title = primaryTitle
        window.miniwindowTitle = primaryTitle

        // Show subtle native context subtitle (e.g. "Microsoft Edge • fedora-kde") without
        // duplicating the app name when the remote title already includes it.
        var subtitleParts: [String] = []
        if !trimmedApp.isEmpty
            && primaryTitle.localizedCaseInsensitiveCompare(trimmedApp) != .orderedSame
            && !primaryTitle.localizedCaseInsensitiveContains(trimmedApp) {
            subtitleParts.append(trimmedApp)
        }
        if !hostLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            subtitleParts.append(hostLabel)
        }
        window.subtitle = subtitleParts.joined(separator: " • ")

        if let appIcon {
            window.miniwindowImage = appIcon
            if window.representedURL == nil {
                window.representedURL = representedBundleURL ?? Bundle.main.bundleURL
            }
            if let docBtn = window.standardWindowButton(.documentIconButton) {
                let smallIcon = NSImage(size: NSSize(width: 16, height: 16))
                smallIcon.lockFocus()
                appIcon.draw(
                    in: NSRect(x: 0, y: 0, width: 16, height: 16),
                    from: .zero,
                    operation: .sourceOver,
                    fraction: 1.0
                )
                smallIcon.unlockFocus()
                docBtn.image = smallIcon
            }
        }
    }

    private func openWindow(_ opened: WindowOpened) {
        if let existing = windows[opened.surfaceID] {
            if !opened.title.isEmpty {
                applyTitleAndIcon(to: existing, remoteTitle: opened.title, fallbackAppID: opened.appID)
            }
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let rawWidth = CGFloat(max(200, Int(opened.width)))
        let rawHeight = CGFloat(max(120, Int(opened.height)))
        let maxVisible = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let width = min(rawWidth, max(320, (maxVisible.width - 40).rounded()))
        let height = min(rawHeight, max(200, (maxVisible.height - 64).rounded()))
        let wasClamped = width < rawWidth - 1 || height < rawHeight - 1
        let rect = NSRect(x: 0, y: 0, width: width, height: height)

        let window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.delegate = self
        applyTitleAndIcon(to: window, remoteTitle: opened.title, fallbackAppID: opened.appID)

        let surfaceView = MetalSurfaceView(surfaceID: opened.surfaceID, frame: rect)
        surfaceView.mapCommandToControl = mapCommandToControl
        surfaceView.autoresizingMask = [.width, .height]
        surfaceView.onInputEvent = { [weak self] msg in
            Task { @MainActor in
                self?.sendDataMessage?(msg)
            }
        }
        let sid = opened.surfaceID
        surfaceView.onCloseShortcut = { [weak self] in
            self?.sendDataMessage?(.closeWindow(CloseWindow(surfaceID: sid)))
        }

        window.contentView = surfaceView
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(surfaceView)
        NSApp.activate(ignoringOtherApps: true)

        windows[opened.surfaceID] = window
        views[opened.surfaceID] = surfaceView
        lastAppliedLogicalSize[opened.surfaceID] = CGSize(width: width, height: height)
        surfaceIDByWindow[ObjectIdentifier(window)] = opened.surfaceID

        // Immediately grant Wayland keyboard focus + clipboard selection on open.
        sendDataMessage?(.windowFocus(WindowFocus(surfaceID: opened.surfaceID, focused: true)))

        // If the remote app opened larger than the local macOS display (e.g. stale saved
        // geometry), tell it to shrink to the clamped macOS window bounds immediately.
        if wasClamped {
            lastUserResizeAt[opened.surfaceID] = Date()
            sendConfigureForCurrentSize(window: window, surfaceID: opened.surfaceID)
        }
    }

    private func openPopup(_ popup: PopupOpened) {
        let width = CGFloat(max(16, Int(popup.width)))
        let height = CGFloat(max(16, Int(popup.height)))

        let origin: NSPoint
        if let parentWindow = windows[popup.parentSurfaceID] {
            let parentContentScreen = parentWindow.convertToScreen(parentWindow.contentLayoutRect)
            origin = NSPoint(
                x: parentContentScreen.origin.x + CGFloat(popup.x),
                y: parentContentScreen.maxY - CGFloat(popup.y) - height
            )
        } else {
            origin = NSPoint(x: 200, y: 200)
        }

        let rect = NSRect(origin: origin, size: NSSize(width: width, height: height))

        if let existing = windows[popup.surfaceID] {
            existing.setFrame(rect, display: true)
            existing.orderFront(nil)
            return
        }

        let panel = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        // Non-zero alpha prevents macOS WindowServer from treating a transparent Metal-backed
        // borderless popup panel as click-through while remaining visually invisible.
        panel.backgroundColor = NSColor(white: 0, alpha: 0.001)
        panel.hasShadow = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.worksWhenModal = true
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        panel.level = .popUpMenu

        let surfaceView = MetalSurfaceView(
            surfaceID: popup.surfaceID,
            frame: NSRect(origin: .zero, size: rect.size),
            isPopupSurface: true
        )
        surfaceView.mapCommandToControl = mapCommandToControl
        surfaceView.autoresizingMask = [.width, .height]
        surfaceView.onInputEvent = { [weak self] msg in
            Task { @MainActor in
                self?.sendDataMessage?(msg)
            }
        }

        panel.contentView = surfaceView
        if let parentWindow = windows[popup.parentSurfaceID] {
            parentWindow.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)

        windows[popup.surfaceID] = panel
        popupParents[popup.surfaceID] = popup.parentSurfaceID
        views[popup.surfaceID] = surfaceView
        lastAppliedLogicalSize[popup.surfaceID] = CGSize(width: width, height: height)
        surfaceIDByWindow[ObjectIdentifier(panel)] = popup.surfaceID
    }

    private func closeWindow(surfaceID: UInt32) {
        pendingResizeTask.removeValue(forKey: surfaceID)?.cancel()
        liveResizingSurfaces.remove(surfaceID)
        programmaticResizingSurfaces.remove(surfaceID)
        lastUserResizeAt.removeValue(forKey: surfaceID)
        lastAppliedLogicalSize.removeValue(forKey: surfaceID)
        lastClampedConfigureSize.removeValue(forKey: surfaceID)
        views.removeValue(forKey: surfaceID)
        let parentID = popupParents.removeValue(forKey: surfaceID)
        if let window = windows.removeValue(forKey: surfaceID) {
            if let pid = parentID, let parent = windows[pid] {
                parent.removeChildWindow(window)
            }
            surfaceIDByWindow.removeValue(forKey: ObjectIdentifier(window))
            window.delegate = nil
            window.close()
        }
        // Only trigger session teardown when no top-level windows remain.
        let hasTopLevel = windows.keys.contains { popupParents[$0] == nil }
        if !hasTopLevel {
            onAllWindowsClosed?()
        }
    }

    public func closeAll() {
        for task in pendingResizeTask.values { task.cancel() }
        pendingResizeTask.removeAll()
        liveResizingSurfaces.removeAll()
        programmaticResizingSurfaces.removeAll()
        lastUserResizeAt.removeAll()
        lastAppliedLogicalSize.removeAll()
        lastClampedConfigureSize.removeAll()
        for (sid, pid) in popupParents {
            if let child = windows[sid], let parent = windows[pid] {
                parent.removeChildWindow(child)
            }
        }
        popupParents.removeAll()
        for window in windows.values {
            window.delegate = nil
            window.close()
        }
        windows.removeAll()
        views.removeAll()
        surfaceIDByWindow.removeAll()
        onAllWindowsClosed?()
    }

    // MARK: - NSWindowDelegate

    public func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let surfaceID = surfaceIDByWindow[ObjectIdentifier(window)] else { return }
        sendDataMessage?(.windowFocus(WindowFocus(surfaceID: surfaceID, focused: true)))
    }

    public func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let surfaceID = surfaceIDByWindow[ObjectIdentifier(window)] else { return }
        sendDataMessage?(.windowFocus(WindowFocus(surfaceID: surfaceID, focused: false)))
    }

    public func windowWillStartLiveResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let surfaceID = surfaceIDByWindow[ObjectIdentifier(window)] else { return }
        liveResizingSurfaces.insert(surfaceID)
    }

    public func windowDidEndLiveResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let surfaceID = surfaceIDByWindow[ObjectIdentifier(window)] else { return }
        liveResizingSurfaces.remove(surfaceID)
        lastUserResizeAt[surfaceID] = Date()
        sendConfigureForCurrentSize(window: window, surfaceID: surfaceID)
    }

    public func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let surfaceID = surfaceIDByWindow[ObjectIdentifier(window)],
              !programmaticResizingSurfaces.contains(surfaceID) else { return }

        let contentSize = window.contentLayoutRect.size
        let target = CGSize(
            width: CGFloat(max(1, Int(contentSize.width.rounded()))),
            height: CGFloat(max(1, Int(contentSize.height.rounded())))
        )
        if lastAppliedLogicalSize[surfaceID] == target {
            return
        }

        lastUserResizeAt[surfaceID] = Date()
        pendingResizeTask[surfaceID]?.cancel()
        pendingResizeTask[surfaceID] = Task { @MainActor [weak self, weak window] in
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled, let self, let window else { return }
            self.sendConfigureForCurrentSize(window: window, surfaceID: surfaceID)
        }
    }

    private func sendConfigureForCurrentSize(window: NSWindow, surfaceID: UInt32) {
        let contentSize = window.contentLayoutRect.size
        let width = UInt32(max(1, Int(contentSize.width.rounded())))
        let height = UInt32(max(1, Int(contentSize.height.rounded())))
        lastAppliedLogicalSize[surfaceID] = CGSize(width: Int(width), height: Int(height))
        let scale = WaylandScale.toFixed120(window.backingScaleFactor)
        sendDataMessage?(.configureWindow(ConfigureWindow(
            surfaceID: surfaceID,
            width: width,
            height: height,
            scaleFactor: scale
        )))
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let surfaceID = surfaceIDByWindow[ObjectIdentifier(sender)] {
            sendDataMessage?(.closeWindow(CloseWindow(surfaceID: surfaceID)))
        }
        return false
    }
}
