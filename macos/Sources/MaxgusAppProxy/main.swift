import AppKit
import CoreVideo
import Foundation
import MaxgusCompositor
import MaxgusProtocol
import MaxgusTransport

private struct ProxyLaunchConfig {
    let socketPath: String?
    let sessionID: String
    let host: String
    let port: UInt16
    let hostName: String
    let appID: String
    let appName: String
    let streamMode: String
    let clipboardSyncEnabled: Bool
    let mapCommandToControl: Bool
    let extraArgs: [String]

    static func parse(arguments: [String]) -> ProxyLaunchConfig? {
        var socketPath: String?
        var sessionID = ""
        var host = ""
        var port: UInt16 = HostEndpointConfig.defaultPort
        var hostName = ""
        var appID = ""
        var appName = ""
        var streamMode = "auto"
        var clipboardSyncEnabled = true
        var mapCommandToControl = true
        var extraArgs: [String] = []

        var i = 1
        while i < arguments.count {
            let arg = arguments[i]
            func nextVal() -> String? {
                guard i + 1 < arguments.count else { return nil }
                i += 1
                return arguments[i]
            }
            switch arg {
            case "--socket":
                socketPath = nextVal()
            case "--session-id":
                sessionID = nextVal() ?? ""
            case "--host":
                host = nextVal() ?? ""
            case "--port":
                if let raw = nextVal(), let parsed = UInt16(raw) { port = parsed }
            case "--host-name":
                hostName = nextVal() ?? ""
            case "--app-id":
                appID = nextVal() ?? ""
            case "--app-name":
                appName = nextVal() ?? ""
            case "--stream-mode":
                streamMode = nextVal() ?? "auto"
            case "--clipboard":
                clipboardSyncEnabled = (nextVal() ?? "1") != "0"
            case "--cmd-to-ctrl":
                mapCommandToControl = (nextVal() ?? "1") != "0"
            case "--":
                extraArgs.append(contentsOf: arguments[(i + 1)...])
                i = arguments.count
            default:
                break
            }
            i += 1
        }

        // Either `--socket` (relayed by MaxgusMirrorApp, zero LAN prompts) or `--host` + `--app-id` (standalone).
        let hasSocket = !(socketPath?.isEmpty ?? true)
        let hasDirect = !host.isEmpty && !appID.isEmpty
        guard hasSocket || hasDirect else { return nil }

        let displayApp = appName.isEmpty
            ? (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? (appID.isEmpty ? "Linux App" : appID))
            : appName
        let displayHost = hostName.isEmpty ? host : hostName
        return ProxyLaunchConfig(
            socketPath: hasSocket ? socketPath : nil,
            sessionID: sessionID,
            host: host,
            port: port,
            hostName: displayHost,
            appID: appID,
            appName: displayApp,
            streamMode: streamMode,
            clipboardSyncEnabled: clipboardSyncEnabled,
            mapCommandToControl: mapCommandToControl,
            extraArgs: extraArgs
        )
    }
}

@MainActor
private final class ProxyAppDelegate: NSObject, NSApplicationDelegate {
    private let config: ProxyLaunchConfig
    private let client = QUICControlClient()
    private let identityStore = ClientIdentityStore()
    private let clipboardBridge = ClipboardBridge()
    private let socketWriteQueue = DispatchQueue(label: "com.maxgus.mirror.proxy.write", qos: .userInteractive)

    private var socketConn: ProxySocketConnection?
    private var sessionID: String?
    private var inputSender: QUICInputSender?
    private var windowManager: RemoteSessionWindowManager?
    private var sessionTask: Task<Void, Never>?
    private var clipboardSyncEnabled: Bool
    private var isShuttingDown = false
    private var appIcon: NSImage?

    init(config: ProxyLaunchConfig) {
        self.config = config
        self.clipboardSyncEnabled = config.clipboardSyncEnabled
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        appIcon = loadBundleIcon()
        if let appIcon {
            NSApp.applicationIconImage = appIcon
        }
        installMenuBar(appName: config.appName)
        NSApp.activate(ignoringOtherApps: true)

        subscribeToLauncherNotifications()

        Task { @MainActor in
            if let socketPath = config.socketPath {
                await startRelayedSession(socketPath: socketPath)
            } else {
                setupClipboardBridge()
                await startDirectQUICSession()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isShuttingDown {
            return .terminateNow
        }
        isShuttingDown = true
        Task { @MainActor in
            await tearDownAndQuit(fromShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: - Bundle Icon & Native Menu Bar

    private func loadBundleIcon() -> NSImage? {
        if let pngURL = Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
           let img = NSImage(contentsOf: pngURL) {
            return img
        }
        if let icnsURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let img = NSImage(contentsOf: icnsURL) {
            return img
        }
        return ICNSEncoder.makeFallbackIcon(appName: config.appName)
    }

    private func installMenuBar(appName: String) {
        let mainMenu = NSMenu()

        // Application menu (displays `appName` bold in macOS top-left menu bar)
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: appName)
        let aboutItem = NSMenuItem(
            title: "About \(appName) (via Maxgus-mirror)",
            action: #selector(showAboutPanel),
            keyEquivalent: ""
        )
        aboutItem.target = self
        appMenu.addItem(aboutItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide \(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(
            withTitle: "Hide Others",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Window menu (leave Cmd+C/V/X/A/Z/W unbound so MetalSurfaceView forwards them to Linux)
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    @objc private func showAboutPanel() {
        let alert = NSAlert()
        alert.messageText = config.appName
        let hostText = config.hostName.isEmpty ? config.host : config.hostName
        alert.informativeText = "Running remotely on \(hostText) via Maxgus-mirror."
        alert.icon = appIcon
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: - Live Settings Sync from MaxgusMirrorApp

    private func subscribeToLauncherNotifications() {
        guard !config.host.isEmpty else { return }
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(
            forName: MaxgusProxyIPC.settingsChangedNotification,
            object: config.host,
            queue: .main
        ) { [weak self] note in
            let mode = note.userInfo?["streamMode"] as? String
            let cmdToCtrl = note.userInfo?["mapCommandToControl"] as? Bool
            let clipEnabled = note.userInfo?["clipboardSyncEnabled"] as? Bool
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let mode, self.config.socketPath == nil {
                    self.windowManager?.sendDataMessage?(.setStreamMode(SetStreamMode(mode: mode)))
                }
                if let cmdToCtrl {
                    self.windowManager?.setMapCommandToControl(cmdToCtrl)
                }
                if let clipEnabled {
                    self.clipboardSyncEnabled = clipEnabled
                    self.clipboardBridge.isEnabled = clipEnabled
                }
            }
        }

        dnc.addObserver(
            forName: MaxgusProxyIPC.disconnectHostNotification,
            object: config.host,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isShuttingDown else { return }
                self.isShuttingDown = true
                await self.tearDownAndQuit(fromShouldTerminate: false)
            }
        }
    }

    private func setupClipboardBridge() {
        clipboardBridge.isEnabled = clipboardSyncEnabled
        clipboardBridge.onLocalClipboardChanged = { [weak self] mimeType, data in
            Task { @MainActor [weak self] in
                guard let self, self.clipboardSyncEnabled else { return }
                try? await self.client.sendClipboardUpdate(mimeType: mimeType, data: data)
            }
        }
    }

    // MARK: - Mode 1: Relayed via Local Unix Socket (Zero Local Network Prompts)

    private func startRelayedSession(socketPath: String) async {
        do {
            let conn = try ProxySocketConnection.connect(socketPath: socketPath)
            self.socketConn = conn

            let sid = config.sessionID.isEmpty ? "relayed" : config.sessionID
            self.sessionID = sid

            let wm = RemoteSessionWindowManager(
                sessionID: sid,
                mapCommandToControl: config.mapCommandToControl,
                appName: config.appName,
                hostLabel: config.hostName,
                appIcon: appIcon,
                representedBundleURL: Bundle.main.bundleURL
            )
            let writeQueue = self.socketWriteQueue
            wm.sendDataMessage = { msg in
                writeQueue.async {
                    try? conn.sendMessage(msg)
                }
            }
            wm.onRemoteClipboard = { [weak self] cb in
                guard let self, self.clipboardSyncEnabled else { return }
                // Forward remote clipboard back to MaxgusMirrorApp so a single ClipboardBridge owns NSPasteboard.
                writeQueue.async {
                    try? conn.sendMessage(.clipboardUpdate(cb))
                }
            }
            wm.onAllWindowsClosed = { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.isShuttingDown else { return }
                    self.isShuttingDown = true
                    await self.tearDownAndQuit(fromShouldTerminate: false)
                }
            }
            self.windowManager = wm

            let onSessionEnded: @MainActor @Sendable () -> Void = { [weak self] in
                guard let self, !self.isShuttingDown else { return }
                self.isShuttingDown = true
                Task { @MainActor in
                    await self.tearDownAndQuit(fromShouldTerminate: false)
                }
            }

            sessionTask = Task.detached(priority: .userInitiated) {
                var decoders: [UInt32: H264VideoToolboxDecoder] = [:]
                defer {
                    for dec in decoders.values { dec.invalidate() }
                    conn.close()
                }
                while !Task.isCancelled {
                    do {
                        let msg = try conn.readMessage()
                        await Self.dispatchDecodedMessage(msg, wm: wm, decoders: &decoders)
                        if case .sessionExited = msg {
                            break
                        }
                    } catch {
                        break
                    }
                }
                await onSessionEnded()
            }
        } catch {
            presentLaunchError(error)
        }
    }

    // MARK: - Mode 2: Standalone Direct QUIC Fallback

    private func startDirectQUICSession() async {
        do {
            let endpoint = HostEndpointConfig(host: config.host, port: config.port)
            _ = try await client.connect(endpoint: endpoint, store: identityStore)
            clipboardBridge.start()
            if clipboardSyncEnabled {
                clipboardBridge.syncCurrentClipboardNow()
            }

            let backingScale = NSScreen.main?.backingScaleFactor ?? 2.0
            let fixedScale = WaylandScale.toFixed120(backingScale)
            let launched = try await client.launchApp(
                appID: config.appID,
                args: config.extraArgs,
                scaleFactor: fixedScale
            )
            self.sessionID = launched.sessionID

            let dataStream = try await client.openDataStream(sessionID: launched.sessionID)
            let inputSender = try? await client.openInputStream(sessionID: launched.sessionID)
            self.inputSender = inputSender

            if let inputSender {
                inputSender.enqueue(.setStreamMode(SetStreamMode(mode: config.streamMode)))
            } else {
                try? await dataStream.send(.setStreamMode(SetStreamMode(mode: config.streamMode)))
            }

            let wm = RemoteSessionWindowManager(
                sessionID: launched.sessionID,
                mapCommandToControl: config.mapCommandToControl,
                appName: config.appName,
                hostLabel: config.hostName,
                appIcon: appIcon,
                representedBundleURL: Bundle.main.bundleURL
            )
            if let inputSender {
                wm.sendDataMessage = { msg in
                    inputSender.enqueue(msg)
                }
            } else {
                wm.sendDataMessage = { msg in
                    Task { try? await dataStream.send(msg) }
                }
            }
            wm.onRemoteClipboard = { [weak self] cb in
                guard let self, self.clipboardSyncEnabled else { return }
                self.clipboardBridge.applyRemoteClipboard(mimeType: cb.mimeType, data: cb.data)
            }
            wm.onAllWindowsClosed = { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.isShuttingDown else { return }
                    self.isShuttingDown = true
                    await self.tearDownAndQuit(fromShouldTerminate: false)
                }
            }
            self.windowManager = wm

            let onSessionEnded: @MainActor @Sendable () -> Void = { [weak self] in
                guard let self, !self.isShuttingDown else { return }
                self.isShuttingDown = true
                Task { @MainActor in
                    await self.tearDownAndQuit(fromShouldTerminate: false)
                }
            }

            sessionTask = Task.detached(priority: .userInitiated) {
                var decoders: [UInt32: H264VideoToolboxDecoder] = [:]
                defer {
                    for dec in decoders.values { dec.invalidate() }
                    dataStream.close()
                }
                while !Task.isCancelled {
                    do {
                        let msg = try await dataStream.receive()
                        await Self.dispatchDecodedMessage(msg, wm: wm, decoders: &decoders)
                        if case .sessionExited = msg {
                            break
                        }
                    } catch {
                        break
                    }
                }
                await onSessionEnded()
            }
        } catch {
            presentLaunchError(error)
        }
    }

    private nonisolated static func dispatchDecodedMessage(
        _ msg: DataMessage,
        wm: RemoteSessionWindowManager,
        decoders: inout [UInt32: H264VideoToolboxDecoder]
    ) async {
        switch msg {
        case .videoFrame(let vf):
            let decoder: H264VideoToolboxDecoder
            if let existing = decoders[vf.surfaceID] {
                decoder = existing
            } else {
                let created = H264VideoToolboxDecoder()
                decoders[vf.surfaceID] = created
                decoder = created
            }
            if let pixelBuffer = try? decoder.decodeAnnexB(
                vf.payload,
                codec: vf.codec,
                ptsMs: vf.ptsMs
            ) {
                nonisolated(unsafe) let sendableBuf = pixelBuffer
                await MainActor.run {
                    wm.handlePredecodedVideo(vf, pixelBuffer: sendableBuf)
                }
            }
        case .frameUpdate(let frame):
            let rawPixels: Data? = frame.compression == "lz4"
                ? (try? LZ4Decoder.decompressPrependedSize(frame.payload))
                : frame.payload
            if let rawPixels {
                await MainActor.run {
                    wm.handlePredecodedFrame(frame, rawPixels: rawPixels)
                }
            }
        case .windowClosed(let closed):
            decoders.removeValue(forKey: closed.surfaceID)?.invalidate()
            await MainActor.run { wm.handle(msg) }
        default:
            await MainActor.run { wm.handle(msg) }
        }
    }

    private func presentLaunchError(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Could not launch \(config.appName)"
        alert.informativeText = error.localizedDescription
        alert.icon = appIcon
        alert.addButton(withTitle: "OK")
        alert.runModal()
        isShuttingDown = true
        NSApp.terminate(nil)
    }

    private func tearDownAndQuit(fromShouldTerminate: Bool) async {
        sessionTask?.cancel()
        sessionTask = nil
        socketConn?.close()
        socketConn = nil
        inputSender?.close()
        inputSender = nil
        if config.socketPath == nil, let sid = sessionID {
            sessionID = nil
            _ = try? await client.killApp(sessionID: sid)
        }
        if let wm = windowManager {
            windowManager = nil
            wm.onAllWindowsClosed = nil
            wm.closeAll()
        }
        if config.socketPath == nil {
            client.disconnect()
        }
        if fromShouldTerminate {
            NSApp.reply(toApplicationShouldTerminate: true)
        } else {
            NSApp.terminate(nil)
        }
    }
}

guard let launchConfig = ProxyLaunchConfig.parse(arguments: CommandLine.arguments) else {
    fputs("Usage: MaxgusAppProxy (--socket <unix_path> | --host <host> --app-id <app_id>) [options]\n", stderr)
    exit(1)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = ProxyAppDelegate(config: launchConfig)
    app.delegate = delegate
    app.run()
}
