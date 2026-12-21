import AppKit
import MaxgusCompositor
import MaxgusProtocol
import MaxgusTransport
import SwiftUI

final class MaxgusAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@main
struct MaxgusMirrorApp: App {
    @NSApplicationDelegateAdaptor(MaxgusAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("Maxgus-mirror") {
            MainWorkspaceView()
                .frame(minWidth: 960, minHeight: 620)
        }
        .windowToolbarStyle(.unified)
    }
}

struct ActiveAppSession: Identifiable {
    let id: String
    let serverID: UUID
    let serverName: String
    let appName: String
    let appID: String
    let waylandDisplay: String
}

enum AppCategoryFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case internet = "Internet"
    case development = "Development"
    case office = "Office"
    case media = "Media"
    case system = "System"
    case utilities = "Utilities"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .all: "square.grid.2x2"
        case .internet: "globe"
        case .development: "chevron.left.forwardslash.chevron.right"
        case .office: "doc.text"
        case .media: "play.rectangle"
        case .system: "gearshape.2"
        case .utilities: "wrench.and.screwdriver"
        }
    }

    func matches(_ app: AppEntry) -> Bool {
        if self == .all { return true }
        let cats = Set(app.categories.map { $0.lowercased() })
        switch self {
        case .all: return true
        case .internet: return !cats.isDisjoint(with: ["network", "webbrowser", "email", "instantmessaging", "chat"])
        case .development: return !cats.isDisjoint(with: ["development", "ide", "debugger", "texteditor", "revisioncontrol"])
        case .office: return !cats.isDisjoint(with: ["office", "wordprocessor", "spreadsheet", "presentation", "math", "science"])
        case .media: return !cats.isDisjoint(with: ["audiovideo", "audio", "video", "graphics", "player", "photography"])
        case .system: return !cats.isDisjoint(with: ["system", "settings", "terminalemulator", "filemanager", "monitor"])
        case .utilities: return !cats.isDisjoint(with: ["utility", "accessories", "calculator", "archiving"])
        }
    }
}

enum AppLayoutStyle: String, CaseIterable {
    case grid
    case list
}

/// Manages a single remote Linux application server's lifecycle:
/// - Connection 1 (`maxgus-mirror/1`): Control Plane + per-app Video/LZ4 streams
/// - Connection 2 (`maxgus-mirror-input/1`): Dedicated low-latency Input QUIC/UDP connection
/// - Connection 3 (`maxgus-mirror-audio/1`): Optional Dedicated Bidirectional Audio QUIC/UDP connection
@MainActor
@Observable
final class ServerController: Identifiable {
    nonisolated let id: UUID
    var profile: ServerProfile {
        didSet { onProfileChanged?() }
    }

    var connectionState: HostConnectionState = .disconnected
    var isPaired = false
    var apps: [AppEntry] = []
    var icons: [String: NSImage] = [:]
    var activeSessions: [ActiveAppSession] = []
    var capabilities: [String] = []
    var rttMs: UInt64?
    var statusDetail = ""
    var hasDedicatedInputConnection = false

    // Audio forwarding live state
    var isAudioConnected = false
    var isAudioConnecting = false
    var audioStatusText = "Off"
    var audioError: String?

    // Camera forwarding live state
    var isCameraConnected = false
    var isCameraConnecting = false
    var cameraStatusText = "Off"
    var cameraError: String?

    // Shared folders live state
    var isSharedFoldersConnected = false
    var isSharedFoldersConnecting = false
    var sharedFoldersStatusText = "Off"
    var sharedFoldersMountPoint = ""
    var sharedFoldersError: String?

    var onProfileChanged: (() -> Void)?
    var onRemoteClipboard: ((String, Data) -> Void)?

    private let identityStore: ClientIdentityStore
    private let client = QUICControlClient()
    private var iconLoaderTask: Task<Void, Never>?
    private var sessionTasks: [String: Task<Void, Never>] = [:]
    private var proxyUpstreamTasks: [String: Task<Void, Never>] = [:]
    private var proxySockets: [String: ProxySocketConnection] = [:]
    private var inputSenders: [String: QUICInputSender] = [:]
    private var windowManagers: [String: RemoteSessionWindowManager] = [:]
    private var proxyApps: [String: NSRunningApplication] = [:]
    private var proxyTerminationObserver: NSObjectProtocol?

    private var audioConnection: QUICAudioConnection?
    private var audioBridge = MacAudioBridge()
    private var audioRecvTask: Task<Void, Never>?

    private var cameraConnection: QUICCameraConnection?
    private var cameraBridge = MacCameraBridge()

    private var folderShareConnection: QUICFolderShareConnection?

    init(profile: ServerProfile, identityStore: ClientIdentityStore) {
        self.id = profile.id
        self.profile = profile
        self.identityStore = identityStore
        refreshPairedState()

        proxyTerminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let pid = app.processIdentifier
            Task { @MainActor [weak self] in
                self?.handleProxyTerminated(pid: pid)
            }
        }
    }

    var isConnected: Bool {
        if case .connected = connectionState { return true }
        return false
    }

    var supportsAudioForwarding: Bool {
        capabilities.contains("audio_pipewire")
    }

    var encoderSummary: String {
        let h264 = capabilities.first { $0.hasPrefix("encoder:") }?.replacingOccurrences(of: "encoder:", with: "")
        let hevc = capabilities.first { $0.hasPrefix("hevc_encoder:") }?.replacingOccurrences(of: "hevc_encoder:", with: "")
        if let h264, let hevc {
            return "\(h264) / \(hevc)"
        }
        return h264 ?? "LZ4"
    }

    func refreshPairedState() {
        isPaired = identityStore.isPaired(hostAddress: profile.host)
    }

    func updateStreamMode(_ mode: String) {
        profile.streamMode = mode
        for sender in inputSenders.values {
            sender.enqueue(.setStreamMode(SetStreamMode(mode: mode)))
        }
        for wm in windowManagers.values {
            wm.sendDataMessage?(.setStreamMode(SetStreamMode(mode: mode)))
        }
        broadcastProxySettings()
    }

    func updateMapCommandToControl(_ enabled: Bool) {
        profile.mapCommandToControl = enabled
        for wm in windowManagers.values {
            wm.setMapCommandToControl(enabled)
        }
        broadcastProxySettings()
    }

    func updateClipboardSyncEnabled(_ enabled: Bool) {
        profile.clipboardSyncEnabled = enabled
        broadcastProxySettings()
    }

    private func broadcastProxySettings() {
        DistributedNotificationCenter.default().postNotificationName(
            MaxgusProxyIPC.settingsChangedNotification,
            object: profile.host,
            userInfo: [
                "streamMode": profile.streamMode,
                "mapCommandToControl": profile.mapCommandToControl,
                "clipboardSyncEnabled": profile.clipboardSyncEnabled,
            ],
            deliverImmediately: true
        )
    }

    private func handleProxyTerminated(pid: pid_t) {
        let terminatedIDs = proxyApps.filter { $0.value.processIdentifier == pid }.map(\.key)
        for sid in terminatedIDs {
            proxyApps.removeValue(forKey: sid)
            Task { @MainActor [weak self] in
                await self?.killSession(sid)
            }
        }
    }

    func sendClipboardUpdate(mimeType: String, data: Data) async {
        guard isConnected, profile.clipboardSyncEnabled else { return }
        do {
            try await client.sendClipboardUpdate(mimeType: mimeType, data: data)
        } catch {
            fputs("[maxgus-clipboard] send to \(profile.host) failed: \(error.localizedDescription)\n", stderr)
            statusDetail = "Clipboard sync error: \(error.localizedDescription)"
        }
    }

    func pairAndConnect(token: String, expectedServerSHA256: String?) async throws {
        connectionState = .pairing
        statusDetail = "Exchanging mTLS certificate…"
        let endpoint = HostEndpointConfig(host: profile.host, port: profile.port)
        do {
            let record = try await QUICControlClient.pair(
                endpoint: endpoint,
                token: token,
                expectedServerSHA256: expectedServerSHA256?.isEmpty == false ? expectedServerSHA256 : nil,
                store: identityStore
            )
            if profile.name.isEmpty || profile.name == profile.host {
                profile.name = record.remoteHostname
            }
            isPaired = true
            statusDetail = "Paired with \(record.remoteHostname)"
            await connect()
        } catch {
            connectionState = .failed(error.localizedDescription)
            statusDetail = error.localizedDescription
            throw error
        }
    }

    func connect() async {
        refreshPairedState()
        guard isPaired else { return }

        connectionState = .connecting
        statusDetail = "Opening QUIC/UDP + mTLS…"

        do {
            let endpoint = HostEndpointConfig(host: profile.host, port: profile.port)
            let ack = try await client.connect(endpoint: endpoint, store: identityStore)
            connectionState = .connected(hostname: ack.hostname)
            capabilities = ack.capabilities
            hasDedicatedInputConnection = client.hasDedicatedInputConnection

            let rtt = try await client.heartbeat()
            rttMs = rtt
            let catalog = try await client.listApps()
            apps = catalog.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            statusDetail = "\(apps.count) apps • \(rtt) ms RTT"

            // Restore audio forwarding automatically if enabled on this server profile
            if profile.audioOutputEnabled || profile.audioInputEnabled {
                await reconfigureAudio()
            }
            // Restore camera forwarding if explicitly enabled on this server profile
            if profile.cameraEnabled {
                await reconfigureCamera()
            }
            // Restore shared folders if explicitly enabled on this server profile
            if profile.sharedFoldersEnabled && !profile.sharedFolders.isEmpty {
                await reconfigureSharedFolders()
            }

            // Lazy-load crisp Retina PNG icons in background
            iconLoaderTask?.cancel()
            let appsToFetch = apps
            iconLoaderTask = Task { @MainActor [weak self] in
                guard let self else { return }
                for app in appsToFetch where app.iconName != nil && self.icons[app.id] == nil {
                    guard !Task.isCancelled, self.isConnected else { break }
                    if let icon = try? await self.client.getAppIcon(appID: app.id, preferredSize: 64),
                       let image = NSImage(data: icon.data) {
                        self.icons[app.id] = image
                    }
                }
            }
        } catch {
            connectionState = .failed(error.localizedDescription)
            statusDetail = error.localizedDescription
        }
    }

    func refreshApps() async {
        guard isConnected else { return }
        do {
            let rtt = try await client.heartbeat()
            rttMs = rtt
            let catalog = try await client.listApps()
            apps = catalog.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            statusDetail = "\(apps.count) apps • \(rtt) ms RTT"
        } catch {
            statusDetail = "Refresh failed: \(error.localizedDescription)"
        }
    }

    func reconfigureAudio() async {
        stopAudio()
        guard isConnected else {
            audioStatusText = "Off"
            return
        }
        let wantOut = profile.audioOutputEnabled
        let wantIn = profile.audioInputEnabled
        guard wantOut || wantIn else {
            audioStatusText = "Off"
            audioError = nil
            return
        }

        isAudioConnecting = true
        audioError = nil
        audioStatusText = "Connecting dedicated Audio QUIC/UDP…"
        defer { isAudioConnecting = false }

        do {
            let audioConn = try await client.openAudioConnection(
                enableOutput: wantOut,
                enableInput: wantIn
            )
            self.audioConnection = audioConn

            if wantOut {
                try audioBridge.startOutput(
                    deviceUID: profile.preferredOutputDeviceUID.isEmpty ? nil : profile.preferredOutputDeviceUID
                )
                let bridge = self.audioBridge
                let onAudioClosed: @MainActor @Sendable () -> Void = { [weak self] in
                    if self?.audioConnection === audioConn {
                        self?.isAudioConnected = false
                        self?.audioStatusText = "Disconnected"
                    }
                }
                audioRecvTask = Task.detached(priority: .high) {
                    while !Task.isCancelled {
                        do {
                            let pcm = try await audioConn.receiveOutputPCM()
                            bridge.enqueueOutputPCM(pcm)
                        } catch {
                            break
                        }
                    }
                    await onAudioClosed()
                }
            }

            if wantIn {
                try audioBridge.startInput(
                    deviceUID: profile.preferredInputDeviceUID.isEmpty ? nil : profile.preferredInputDeviceUID
                ) { pcm in
                    audioConn.sendMicPCM(pcm)
                }
            }

            isAudioConnected = true
            var parts: [String] = []
            if wantOut { parts.append("Speakers") }
            if wantIn { parts.append("Mic") }
            audioStatusText = "\(parts.joined(separator: " + ")) active (Dedicated UDP)"
        } catch {
            stopAudio()
            audioError = error.localizedDescription
            audioStatusText = "Audio error"
        }
    }

    func stopAudio() {
        audioRecvTask?.cancel()
        audioRecvTask = nil
        audioBridge.stopAll()
        audioConnection?.close()
        audioConnection = nil
        isAudioConnected = false
    }

    func reconfigureCamera() async {
        stopCamera()
        guard isConnected else {
            cameraStatusText = "Off"
            return
        }
        guard profile.cameraEnabled else {
            cameraStatusText = "Off"
            cameraError = nil
            return
        }

        isCameraConnecting = true
        cameraError = nil
        cameraStatusText = "Connecting dedicated Camera QUIC/UDP…"
        defer { isCameraConnecting = false }

        let granted = await MacCameraBridge.ensureAuthorization()
        guard granted else {
            profile.cameraEnabled = false
            cameraError = MacCameraError.permissionDenied.localizedDescription
            cameraStatusText = "Permission denied"
            return
        }

        let (width, height, fps): (Int, Int, Int) = switch profile.cameraPreset {
        case "1080p": (1920, 1080, 30)
        case "480p": (640, 480, 30)
        default: (1280, 720, 30)
        }

        do {
            let camConn = try await client.openCameraConnection(
                width: width,
                height: height,
                fps: fps,
                backend: profile.cameraBackend
            )
            self.cameraConnection = camConn

            try cameraBridge.start(
                deviceID: profile.preferredCameraID.isEmpty ? nil : profile.preferredCameraID,
                width: width,
                height: height,
                fps: fps
            ) { jpeg in
                camConn.sendJPEGFrame(jpeg)
            }

            isCameraConnected = true
            cameraStatusText = camConn.status.message
        } catch {
            stopCamera()
            cameraError = error.localizedDescription
            cameraStatusText = "Camera error"
        }
    }

    func stopCamera() {
        cameraBridge.stop()
        cameraConnection?.close()
        cameraConnection = nil
        isCameraConnected = false
    }

    func addSharedFolders(urls: [URL]) async {
        var addedAny = false
        for url in urls {
            let standardized = url.standardizedFileURL
            let path = standardized.path
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            if profile.sharedFolders.contains(where: { $0.localPath == path }) {
                continue
            }
            let baseName = standardized.lastPathComponent
                .replacingOccurrences(of: "/", with: "-")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let safeBase = (baseName.isEmpty || baseName == "." || baseName == "..") ? "Shared" : baseName
            var candidate = safeBase
            var suffix = 2
            while profile.sharedFolders.contains(where: { $0.name.caseInsensitiveCompare(candidate) == .orderedSame }) {
                candidate = "\(safeBase)-\(suffix)"
                suffix += 1
            }
            profile.sharedFolders.append(SharedFolderEntry(
                name: candidate,
                localPath: path,
                readOnly: false,
                enabled: true
            ))
            addedAny = true
        }
        if addedAny {
            if !profile.sharedFoldersEnabled {
                profile.sharedFoldersEnabled = true
            }
            await reconfigureSharedFolders()
        }
    }

    func removeSharedFolder(id: UUID) async {
        profile.sharedFolders.removeAll { $0.id == id }
        if profile.sharedFolders.isEmpty {
            profile.sharedFoldersEnabled = false
        }
        await reconfigureSharedFolders()
    }

    func toggleSharedFolderReadOnly(id: UUID) async {
        guard let idx = profile.sharedFolders.firstIndex(where: { $0.id == id }) else { return }
        profile.sharedFolders[idx].readOnly.toggle()
        await reconfigureSharedFolders()
    }

    func reconfigureSharedFolders() async {
        stopSharedFolders()
        guard isConnected else {
            sharedFoldersStatusText = "Off"
            return
        }
        guard profile.sharedFoldersEnabled else {
            sharedFoldersStatusText = "Off"
            sharedFoldersError = nil
            return
        }

        let activeFolders: [LocalSharedFolder] = profile.sharedFolders.compactMap { entry in
            guard entry.enabled else { return nil }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: entry.localPath, isDirectory: &isDir), isDir.boolValue else {
                return nil
            }
            return LocalSharedFolder(
                name: entry.name,
                rootURL: URL(fileURLWithPath: entry.localPath, isDirectory: true),
                readOnly: entry.readOnly
            )
        }

        guard !activeFolders.isEmpty else {
            sharedFoldersStatusText = "Add a Mac folder to share"
            sharedFoldersError = nil
            return
        }

        isSharedFoldersConnecting = true
        sharedFoldersError = nil
        sharedFoldersStatusText = "Mounting FUSE3 via Dedicated UDP…"
        defer { isSharedFoldersConnecting = false }

        do {
            let fsConn = try await client.openFolderShareConnection(
                folders: activeFolders,
                mountPoint: profile.remoteMountPath
            ) { [weak self] reason in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.folderShareConnection = nil
                    self.isSharedFoldersConnected = false
                    self.sharedFoldersMountPoint = ""
                    if let reason {
                        self.sharedFoldersError = reason
                        self.sharedFoldersStatusText = "Unmounted"
                    } else {
                        self.sharedFoldersStatusText = "Off"
                    }
                }
            }
            self.folderShareConnection = fsConn
            self.isSharedFoldersConnected = true
            self.sharedFoldersMountPoint = fsConn.status.mountPoint
            self.sharedFoldersStatusText = fsConn.status.message
        } catch {
            stopSharedFolders()
            sharedFoldersError = error.localizedDescription
            sharedFoldersStatusText = "Mount error"
        }
    }

    func stopSharedFolders() {
        folderShareConnection?.close()
        folderShareConnection = nil
        isSharedFoldersConnected = false
        sharedFoldersMountPoint = ""
    }

    func launchApp(_ app: AppEntry) async {
        guard isConnected else { return }
        do {
            // Upgrade icon to crisp 128px Retina resolution before building the per-app macOS shim
            var appIcon = icons[app.id]
            if app.iconName != nil && (appIcon?.size.width ?? 0) < 128 {
                if let hiRes = try? await client.getAppIcon(appID: app.id, preferredSize: 128),
                   let img = NSImage(data: hiRes.data) {
                    appIcon = img
                    icons[app.id] = img
                }
            }

            // Launch remote Linux app over our existing authenticated QUIC + Dedicated Input UDP connections
            let backingScale = NSScreen.main?.backingScaleFactor ?? 2.0
            let fixedScale = WaylandScale.toFixed120(backingScale)
            let launched = try await client.launchApp(appID: app.id, scaleFactor: fixedScale)
            let dataStream = try await client.openDataStream(sessionID: launched.sessionID)
            let inputSender = try? await client.openInputStream(sessionID: launched.sessionID)
            if let inputSender {
                inputSenders[launched.sessionID] = inputSender
                inputSender.enqueue(.setStreamMode(SetStreamMode(mode: profile.streamMode)))
            } else {
                try? await dataStream.send(.setStreamMode(SetStreamMode(mode: profile.streamMode)))
            }

            let sid = launched.sessionID
            let session = ActiveAppSession(
                id: sid,
                serverID: profile.id,
                serverName: profile.name,
                appName: app.name,
                appID: app.id,
                waylandDisplay: launched.waylandDisplay
            )
            activeSessions.append(session)

            // Preferred path: host the remote app's windows inside a cached runtime `.app` shim
            // under ~/Library/Application Support/MaxgusMirror/AppShims/ relayed over a local Unix
            // domain socket. Every Linux app gets its own macOS Dock icon, Cmd+Tab identity,
            // Menu Bar name, and window titlebar icon with ZERO extra Local Network prompts.
            if let proxyBinary = AppShimBuilder.locateProxyBinary() {
                let socketServer = try ProxySocketServer()
                do {
                    let shimURL = try AppShimBuilder.prepareRuntimeShim(
                        host: profile.host,
                        appID: app.id,
                        appName: app.name,
                        icon: appIcon,
                        proxyBinaryURL: proxyBinary
                    )
                    let openConfig = NSWorkspace.OpenConfiguration()
                    openConfig.createsNewApplicationInstance = true
                    openConfig.activates = true
                    openConfig.arguments = [
                        "--socket", socketServer.socketPath,
                        "--session-id", sid,
                        "--host", profile.host,
                        "--port", String(profile.port),
                        "--host-name", profile.name,
                        "--app-id", app.id,
                        "--app-name", app.name,
                        "--stream-mode", profile.streamMode,
                        "--clipboard", profile.clipboardSyncEnabled ? "1" : "0",
                        "--cmd-to-ctrl", profile.mapCommandToControl ? "1" : "0",
                    ]
                    let runningApp = try await NSWorkspace.shared.openApplication(
                        at: shimURL,
                        configuration: openConfig
                    )
                    proxyApps[sid] = runningApp

                    let proxyConn = try await socketServer.acceptClient(timeoutSeconds: 10.0)
                    proxySockets[sid] = proxyConn

                    let onProxyEnded: @MainActor @Sendable () -> Void = { [weak self] in
                        Task { @MainActor [weak self] in
                            await self?.killSession(sid)
                        }
                    }
                    let onRemoteClipboardCB: @MainActor @Sendable (String, Data) -> Void = { [weak self] mime, data in
                        guard let self, self.profile.clipboardSyncEnabled else { return }
                        self.onRemoteClipboard?(mime, data)
                    }

                    // Downstream relay: QUIC dataStream raw frames -> local Unix socket -> MaxgusAppProxy.
                    // Intercept `clipboard_update` frames directly here so multi-megabyte file bundles
                    // apply to NSPasteboard immediately without bouncing through the proxy process.
                    let clipboardCBORPrefix = Data([0xA1, 0x70]) + Data("clipboard_update".utf8)
                    sessionTasks[sid] = Task.detached(priority: .userInitiated) {
                        defer {
                            dataStream.close()
                            proxyConn.close()
                        }
                        while !Task.isCancelled {
                            do {
                                let rawFrame = try await dataStream.receiveRawFrame()
                                if rawFrame.count >= 4 + clipboardCBORPrefix.count,
                                   rawFrame[4..<(4 + clipboardCBORPrefix.count)] == clipboardCBORPrefix,
                                   case .clipboardUpdate(let cb) = try? DataPlaneCodec.decodeFrame(rawFrame) {
                                    await onRemoteClipboardCB(cb.mimeType, cb.data)
                                    continue
                                }
                                try proxyConn.sendRawFrame(rawFrame)
                            } catch {
                                break
                            }
                        }
                        await onProxyEnded()
                    }

                    // Upstream relay: MaxgusAppProxy input/resize/close/clipboard -> Dedicated Input QUIC/UDP
                    proxyUpstreamTasks[sid] = Task.detached(priority: .high) {
                        defer {
                            proxyConn.close()
                        }
                        while !Task.isCancelled {
                            do {
                                let msg = try proxyConn.readMessage()
                                if case .clipboardUpdate(let cb) = msg {
                                    await onRemoteClipboardCB(cb.mimeType, cb.data)
                                } else if let inputSender {
                                    inputSender.enqueue(msg)
                                } else {
                                    try await dataStream.send(msg)
                                }
                            } catch {
                                break
                            }
                        }
                        await onProxyEnded()
                    }
                    return
                } catch {
                    socketServer.close()
                    dataStream.close()
                    await killSession(sid)
                    throw error
                }
            }

            // Fallback path (e.g. dev `swift run` without MaxgusAppProxy built alongside)
            let wm = RemoteSessionWindowManager(
                sessionID: sid,
                mapCommandToControl: profile.mapCommandToControl,
                appName: app.name,
                hostLabel: profile.name,
                appIcon: appIcon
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
                guard let self, self.profile.clipboardSyncEnabled else { return }
                self.onRemoteClipboard?(cb.mimeType, cb.data)
            }
            wm.onAllWindowsClosed = { [weak self] in
                Task { @MainActor in
                    await self?.killSession(sid)
                }
            }
            windowManagers[sid] = wm

            let onSessionEnded: @MainActor @Sendable () -> Void = { [weak self] in
                self?.cleanupSessionUI(sid)
            }
            sessionTasks[sid] = Task.detached(priority: .userInitiated) {
                var decoders: [UInt32: H264VideoToolboxDecoder] = [:]
                defer {
                    for dec in decoders.values { dec.invalidate() }
                    dataStream.close()
                }
                while !Task.isCancelled {
                    do {
                        let msg = try await dataStream.receive()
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
            statusDetail = "Launch failed: \(error.localizedDescription)"
        }
    }

    func activateSession(_ sessionID: String) {
        if let proxyApp = proxyApps[sessionID] {
            proxyApp.activate(options: [.activateAllWindows])
            return
        }
        if windowManagers[sessionID] != nil {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func killSession(_ sessionID: String) async {
        let hadSession = activeSessions.contains { $0.id == sessionID }
            || proxyApps[sessionID] != nil
            || proxySockets[sessionID] != nil
            || windowManagers[sessionID] != nil
            || sessionTasks[sessionID] != nil
        guard hadSession else { return }
        cleanupSessionUI(sessionID)
        _ = try? await client.killApp(sessionID: sessionID)
    }

    private func cleanupSessionUI(_ sessionID: String) {
        sessionTasks.removeValue(forKey: sessionID)?.cancel()
        proxyUpstreamTasks.removeValue(forKey: sessionID)?.cancel()
        proxySockets.removeValue(forKey: sessionID)?.close()
        inputSenders.removeValue(forKey: sessionID)?.close()
        if let wm = windowManagers.removeValue(forKey: sessionID) {
            wm.onAllWindowsClosed = nil
            wm.closeAll()
        }
        if let proxyApp = proxyApps.removeValue(forKey: sessionID) {
            proxyApp.terminate()
        }
        activeSessions.removeAll { $0.id == sessionID }
    }

    func disconnect() {
        iconLoaderTask?.cancel()
        iconLoaderTask = nil
        stopAudio()
        stopCamera()
        stopSharedFolders()
        DistributedNotificationCenter.default().postNotificationName(
            MaxgusProxyIPC.disconnectHostNotification,
            object: profile.host,
            userInfo: nil,
            deliverImmediately: true
        )
        for sid in activeSessions.map(\.id) {
            cleanupSessionUI(sid)
        }
        for proxyApp in proxyApps.values {
            proxyApp.terminate()
        }
        proxyApps.removeAll()
        client.disconnect()
        connectionState = .disconnected
        hasDedicatedInputConnection = false
        rttMs = nil
        capabilities = []
        apps = []
        statusDetail = ""
    }
}

/// Top-level workspace state managing multiple Linux application servers, shared macOS clipboard,
/// CoreAudio hardware device enumeration, and modal sheets.
@MainActor
@Observable
final class MultiServerWorkspaceModel {
    var servers: [ServerController] = []
    var selectedServerID: UUID?
    var searchQuery = ""
    var selectedCategory: AppCategoryFilter = .all
    var layoutStyle: AppLayoutStyle = .grid
    var showInspector = true

    var audioDevices: [MacAudioDevice] = []
    var cameraDevices: [MacCameraDevice] = []
    var clipboardTransferStatus: String?

    // Sheets
    var showAddServerSheet = false
    var editingServer: ServerController?
    var pairingServer: ServerController?

    private let profileStore = ServerProfileStore()
    private let identityStore = ClientIdentityStore()
    private let clipboardBridge = ClipboardBridge()

    init() {
        let saved = profileStore.load()
        self.servers = saved.map { makeController(for: $0) }
        self.selectedServerID = servers.first?.id
        refreshAudioDevices()
        refreshCameraDevices()

        clipboardBridge.isEnabled = true
        clipboardBridge.onTransferStatusChanged = { [weak self] status in
            self?.clipboardTransferStatus = status
        }
        clipboardBridge.onLocalClipboardChanged = { [weak self] mimeType, data in
            guard let self else { return }
            let targets = self.servers.filter { $0.isConnected && $0.profile.clipboardSyncEnabled }
            guard !targets.isEmpty else { return }
            if targets.count == 1 {
                await targets[0].sendClipboardUpdate(mimeType: mimeType, data: data)
            } else {
                let tasks = targets.map { server in
                    Task { @MainActor in
                        await server.sendClipboardUpdate(mimeType: mimeType, data: data)
                    }
                }
                for task in tasks {
                    await task.value
                }
            }
        }
        clipboardBridge.start()
    }

    var selectedServer: ServerController? {
        servers.first { $0.id == selectedServerID } ?? servers.first
    }

    var allActiveSessions: [ActiveAppSession] {
        servers.flatMap(\.activeSessions)
    }

    var outputAudioDevices: [MacAudioDevice] {
        audioDevices.filter(\.hasOutput)
    }

    var inputAudioDevices: [MacAudioDevice] {
        audioDevices.filter(\.hasInput)
    }

    func refreshAudioDevices() {
        audioDevices = MacAudioDeviceCatalog.listDevices()
    }

    func refreshCameraDevices() {
        cameraDevices = MacCameraCatalog.listDevices()
    }

    func addServer(name: String, host: String, port: UInt16) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = ServerProfile(
            name: trimmedName.isEmpty ? trimmedHost : trimmedName,
            host: trimmedHost,
            port: port
        )
        let controller = makeController(for: profile)
        servers.append(controller)
        selectedServerID = controller.id
        persistProfiles()
    }

    func updateServer(_ controller: ServerController, name: String, host: String, port: UInt16) {
        let wasConnected = controller.isConnected
        if wasConnected && (controller.profile.host != host || controller.profile.port != port) {
            controller.disconnect()
        }
        controller.profile.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        controller.profile.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        controller.profile.port = port
        controller.refreshPairedState()
        persistProfiles()
    }

    func removeServer(_ controller: ServerController) {
        controller.disconnect()
        servers.removeAll { $0.id == controller.id }
        if selectedServerID == controller.id {
            selectedServerID = servers.first?.id
        }
        persistProfiles()
    }

    func connectOrPair(_ controller: ServerController) async {
        controller.refreshPairedState()
        if !controller.isPaired {
            pairingServer = controller
            return
        }
        await controller.connect()
        if controller.isConnected {
            clipboardBridge.syncCurrentClipboardNow()
        }
    }

    func activateSession(_ session: ActiveAppSession) {
        guard let server = servers.first(where: { $0.id == session.serverID }) else { return }
        server.activateSession(session.id)
    }

    func icon(for session: ActiveAppSession) -> NSImage? {
        servers.first(where: { $0.id == session.serverID })?.icons[session.appID]
    }

    func killSession(_ session: ActiveAppSession) async {
        guard let server = servers.first(where: { $0.id == session.serverID }) else { return }
        await server.killSession(session.id)
    }

    private func makeController(for profile: ServerProfile) -> ServerController {
        let ctrl = ServerController(profile: profile, identityStore: identityStore)
        ctrl.onProfileChanged = { [weak self] in
            self?.persistProfiles()
        }
        ctrl.onRemoteClipboard = { [weak self] mime, data in
            self?.clipboardBridge.applyRemoteClipboard(mimeType: mime, data: data)
        }
        return ctrl
    }

    private func persistProfiles() {
        profileStore.save(servers.map(\.profile))
    }
}

// MARK: - Main Workspace View

struct MainWorkspaceView: View {
    @State private var workspace = MultiServerWorkspaceModel()

    var body: some View {
        NavigationSplitView {
            ServerSidebarView(workspace: workspace)
                .navigationSplitViewColumnWidth(min: 250, ideal: 275, max: 320)
        } detail: {
            if let server = workspace.selectedServer {
                ServerDetailView(workspace: workspace, server: server)
                    .inspector(isPresented: $workspace.showInspector) {
                        ServerInspectorView(workspace: workspace, server: server)
                            .inspectorColumnWidth(min: 270, ideal: 295, max: 340)
                    }
            } else {
                ContentUnavailableView(
                    "No Application Servers",
                    systemImage: "server.rack",
                    description: Text("Add a Linux host running maxgus-mirror-daemon to get started.")
                )
            }
        }
        .sheet(isPresented: $workspace.showAddServerSheet) {
            ServerEditorSheet(title: "Add Linux Server", initialName: "", initialHost: "", initialPort: HostEndpointConfig.defaultPort) { name, host, port in
                workspace.addServer(name: name, host: host, port: port)
            }
        }
        .sheet(item: $workspace.editingServer) { server in
            ServerEditorSheet(
                title: "Edit Server",
                initialName: server.profile.name,
                initialHost: server.profile.host,
                initialPort: server.profile.port
            ) { name, host, port in
                workspace.updateServer(server, name: name, host: host, port: port)
            }
        }
        .sheet(item: $workspace.pairingServer) { server in
            PairingModalSheet(server: server)
        }
    }
}

// MARK: - Sidebar

struct ServerSidebarView: View {
    @Bindable var workspace: MultiServerWorkspaceModel

    var body: some View {
        VStack(spacing: 0) {
            // Branded Header
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.25, green: 0.44, blue: 0.98), Color(red: 0.08, green: 0.72, blue: 0.88)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 32, height: 32)
                        .shadow(color: .blue.opacity(0.35), radius: 5, y: 2)
                    Image(systemName: "macwindow.on.rectangle")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Maxgus-mirror")
                        .font(.headline)
                    Text("Wayland • QUIC UDP")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    workspace.showAddServerSheet = true
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.tint)
                }
                .buttonStyle(.plain)
                .help("Add Linux Application Server")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            List(selection: $workspace.selectedServerID) {
                Section("Application Servers") {
                    ForEach(workspace.servers) { server in
                        ServerRowView(workspace: workspace, server: server)
                            .tag(server.id)
                            .contextMenu {
                                if server.isConnected {
                                    Button("Disconnect") { server.disconnect() }
                                    Button("Refresh Apps") { Task { await server.refreshApps() } }
                                } else {
                                    Button(server.isPaired ? "Connect" : "Pair & Connect…") {
                                        Task { await workspace.connectOrPair(server) }
                                    }
                                }
                                Divider()
                                Button("Pair / Re-pair…") { workspace.pairingServer = server }
                                Button("Edit Server…") { workspace.editingServer = server }
                                if workspace.servers.count > 1 {
                                    Divider()
                                    Button("Remove Server", role: .destructive) {
                                        workspace.removeServer(server)
                                    }
                                }
                            }
                    }
                }

                if !workspace.allActiveSessions.isEmpty {
                    Section("Running Apps (\(workspace.allActiveSessions.count))") {
                        ForEach(workspace.allActiveSessions) { session in
                            HStack(spacing: 8) {
                                ZStack(alignment: .bottomTrailing) {
                                    AppIconView(icon: workspace.icon(for: session), terminal: false, size: 20)
                                    Circle()
                                        .fill(.green)
                                        .frame(width: 7, height: 7)
                                        .offset(x: 2, y: 2)
                                }
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(session.appName)
                                        .font(.callout.weight(.medium))
                                        .lineLimit(1)
                                    Text(session.serverName)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button {
                                    Task { await workspace.killSession(session) }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Terminate \(session.appName)")
                            }
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                workspace.activateSession(session)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
        }
    }
}

struct ServerRowView: View {
    let workspace: MultiServerWorkspaceModel
    let server: ServerController

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(statusColor.opacity(0.18))
                    .frame(width: 24, height: 24)
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(server.profile.name)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    if server.isAudioConnected {
                        Image(systemName: "waveform")
                            .font(.caption2)
                            .foregroundStyle(.cyan)
                    }
                    if server.isCameraConnected {
                        Image(systemName: "video.fill")
                            .font(.caption2)
                            .foregroundStyle(.pink)
                    }
                    if server.isSharedFoldersConnected {
                        Image(systemName: "folder.fill")
                            .font(.caption2)
                            .foregroundStyle(.mint)
                    }
                }
                HStack(spacing: 5) {
                    Text("\(server.profile.host):\(server.profile.port)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let rtt = server.rttMs {
                        Text("• \(rtt)ms")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.green)
                    }
                }
            }
            Spacer()
            if !server.activeSessions.isEmpty {
                Text("\(server.activeSessions.count)")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.tint.opacity(0.18), in: Capsule())
            }
            Button {
                if server.isConnected {
                    server.disconnect()
                } else {
                    Task { await workspace.connectOrPair(server) }
                }
            } label: {
                Image(systemName: server.isConnected ? "bolt.horizontal.circle.fill" : "play.circle")
                    .font(.callout)
                    .foregroundStyle(server.isConnected ? Color.green : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(server.isConnected ? "Disconnect" : "Connect")
        }
        .padding(.vertical, 3)
    }

    private var statusColor: Color {
        switch server.connectionState {
        case .connected: .green
        case .connecting, .pairing: .orange
        case .failed: .red
        case .disconnected: server.isPaired ? .secondary : .yellow
        }
    }
}

// MARK: - Detail Area

struct ServerDetailView: View {
    @Bindable var workspace: MultiServerWorkspaceModel
    let server: ServerController

    private var filteredApps: [AppEntry] {
        server.apps.filter { app in
            let matchesCategory = workspace.selectedCategory.matches(app)
            guard matchesCategory else { return false }
            guard !workspace.searchQuery.isEmpty else { return true }
            return app.name.localizedCaseInsensitiveContains(workspace.searchQuery)
                || app.id.localizedCaseInsensitiveContains(workspace.searchQuery)
                || (app.comment?.localizedCaseInsensitiveContains(workspace.searchQuery) ?? false)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if server.isConnected {
                // Telemetry & Category Bar
                VStack(spacing: 10) {
                    HStack(spacing: 8) {
                        TelemetryBadge(
                            icon: "bolt.fill",
                            text: server.rttMs.map { "QUIC UDP • \($0) ms" } ?? "QUIC UDP",
                            tint: .green
                        )
                        if server.hasDedicatedInputConnection {
                            TelemetryBadge(
                                icon: "keyboard",
                                text: "Dedicated Input UDP",
                                tint: .blue
                            )
                        }
                        TelemetryBadge(
                            icon: "film",
                            text: server.encoderSummary,
                            tint: .purple
                        )
                        if server.isAudioConnected {
                            TelemetryBadge(
                                icon: "speaker.wave.2.fill",
                                text: "Audio UDP Live",
                                tint: .cyan
                            )
                        }
                        if server.isCameraConnected {
                            TelemetryBadge(
                                icon: "video.fill",
                                text: "Camera UDP Live",
                                tint: .pink
                            )
                        }
                        if server.isSharedFoldersConnected {
                            TelemetryBadge(
                                icon: "folder.fill",
                                text: "Shared Folders Live",
                                tint: .mint
                            )
                        }
                        if let cbStatus = workspace.clipboardTransferStatus {
                            TelemetryBadge(
                                icon: "doc.on.clipboard.fill",
                                text: cbStatus,
                                tint: .orange
                            )
                        }
                        Spacer()
                        Text("\(filteredApps.count) apps")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(AppCategoryFilter.allCases) { cat in
                                let active = workspace.selectedCategory == cat
                                Button {
                                    withAnimation(.snappy(duration: 0.18)) {
                                        workspace.selectedCategory = cat
                                    }
                                } label: {
                                    Label(cat.rawValue, systemImage: cat.symbol)
                                        .font(.caption.weight(active ? .semibold : .regular))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(
                                            active ? AnyShapeStyle(.tint.opacity(0.2)) : AnyShapeStyle(.quaternary.opacity(0.45)),
                                            in: Capsule()
                                        )
                                        .overlay(
                                            Capsule()
                                                .strokeBorder(active ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.bar)

                Divider()

                if filteredApps.isEmpty {
                    ContentUnavailableView.search(text: workspace.searchQuery)
                } else if workspace.layoutStyle == .grid {
                    ScrollView {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 185, maximum: 230), spacing: 14)],
                            spacing: 14
                        ) {
                            ForEach(filteredApps) { app in
                                AppGridCard(app: app, icon: server.icons[app.id]) {
                                    Task { await server.launchApp(app) }
                                }
                            }
                        }
                        .padding(16)
                    }
                } else {
                    List(filteredApps) { app in
                        HStack(spacing: 12) {
                            AppIconView(icon: server.icons[app.id], terminal: app.terminal, size: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.name).font(.headline)
                                if let comment = app.comment, !comment.isEmpty {
                                    Text(comment)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            Button("Launch") {
                                Task { await server.launchApp(app) }
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.vertical, 2)
                    }
                }
            } else {
                ServerDisconnectedHero(workspace: workspace, server: server)
            }
        }
        .navigationTitle(server.profile.name)
        .navigationSubtitle("\(server.profile.host):\(server.profile.port)")
        .searchable(text: $workspace.searchQuery, prompt: "Search \(server.profile.name) apps…")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Picker("View", selection: $workspace.layoutStyle) {
                    Image(systemName: "square.grid.2x2").tag(AppLayoutStyle.grid)
                    Image(systemName: "list.bullet").tag(AppLayoutStyle.list)
                }
                .pickerStyle(.segmented)
                .frame(width: 72)

                if server.isConnected {
                    Button {
                        Task { await server.refreshApps() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Refresh Application Catalog")
                }

                Button {
                    workspace.showInspector.toggle()
                } label: {
                    Image(systemName: "sidebar.right")
                }
                .help("Toggle Transport & Audio Inspector")
            }
        }
    }
}

struct TelemetryBadge: View {
    let icon: String
    let text: String
    let tint: Color

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption2.weight(.medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(0.28), lineWidth: 0.75))
    }
}

struct AppIconView: View {
    let icon: NSImage?
    let terminal: Bool
    let size: CGFloat

    var body: some View {
        if let icon {
            Image(nsImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(.quaternary)
                    .frame(width: size, height: size)
                Image(systemName: terminal ? "terminal.fill" : "app.fill")
                    .font(.system(size: size * 0.45))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct AppGridCard: View {
    let app: AppEntry
    let icon: NSImage?
    let onLaunch: () -> Void

    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                AppIconView(icon: icon, terminal: app.terminal, size: 42)
                Spacer()
                Button(action: onLaunch) {
                    Image(systemName: "play.fill")
                        .font(.caption.weight(.bold))
                        .padding(7)
                        .background(isHovering ? Color.accentColor : Color.secondary.opacity(0.16), in: Circle())
                        .foregroundStyle(isHovering ? .white : .primary)
                }
                .buttonStyle(.plain)
                .help("Launch \(app.name)")
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(app.name)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text((app.comment?.isEmpty == false ? app.comment! : app.id))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(minHeight: 26, alignment: .topLeading)
            }
        }
        .padding(13)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isHovering ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08),
                    lineWidth: isHovering ? 1.2 : 0.75
                )
        )
        .shadow(color: .black.opacity(isHovering ? 0.14 : 0.05), radius: isHovering ? 8 : 3, y: isHovering ? 3 : 1)
        .scaleEffect(isHovering ? 1.012 : 1.0)
        .animation(.easeOut(duration: 0.14), value: isHovering)
        .onHover { isHovering = $0 }
        .onTapGesture(count: 2, perform: onLaunch)
    }
}

struct ServerDisconnectedHero: View {
    let workspace: MultiServerWorkspaceModel
    let server: ServerController

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [.blue.opacity(0.22), .cyan.opacity(0.14)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 84, height: 84)
                Image(systemName: server.isPaired ? "desktopcomputer" : "lock.shield")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.tint)
            }

            VStack(spacing: 6) {
                Text(server.profile.name)
                    .font(.title2.bold())
                Text("\(server.profile.host):\(server.profile.port) • QUIC + TLS 1.3 + mTLS")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if case .failed(let msg) = server.connectionState {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 400)
                }
            }

            HStack(spacing: 12) {
                Button {
                    Task { await workspace.connectOrPair(server) }
                } label: {
                    Label(
                        server.isPaired ? "Connect Server" : "Pair & Connect…",
                        systemImage: server.isPaired ? "bolt.fill" : "key.fill"
                    )
                    .padding(.horizontal, 8)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button("Pair / Re-pair…") {
                    workspace.pairingServer = server
                }
                .controlSize(.large)

                Button("Edit…") {
                    workspace.editingServer = server
                }
                .controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }
}

// MARK: - Right Inspector (Transport, Video & MacBook Audio Devices)

struct ServerInspectorView: View {
    let workspace: MultiServerWorkspaceModel
    @Bindable var server: ServerController

    var body: some View {
        Form {
            Section("Video & Transport") {
                Picker("Stream Mode", selection: Binding(
                    get: { server.profile.streamMode },
                    set: { server.updateStreamMode($0) }
                )) {
                    Text("Auto (LZ4 + H.264)").tag("auto")
                    Text("Lossless LZ4").tag("lz4")
                    Text("H.264 High (VideoToolbox)").tag("h264")
                    Text("H.265 / HEVC (VideoToolbox)").tag("hevc")
                }

                LabeledContent("Control & Video") {
                    Text(server.isConnected ? "QUIC UDP (BBR)" : "Disconnected")
                        .font(.caption)
                        .foregroundStyle(server.isConnected ? .green : .secondary)
                }
                LabeledContent("Mouse & Keyboard") {
                    Text(server.hasDedicatedInputConnection ? "Dedicated UDP Conn" : (server.isConnected ? "Dedicated Stream" : "—"))
                        .font(.caption)
                        .foregroundStyle(server.hasDedicatedInputConnection ? .blue : .secondary)
                }

                Toggle("Sync Clipboard (macOS ↔ Linux)", isOn: Binding(
                    get: { server.profile.clipboardSyncEnabled },
                    set: { server.updateClipboardSyncEnabled($0) }
                ))
                Toggle("Map ⌘ to Ctrl for Shortcuts", isOn: Binding(
                    get: { server.profile.mapCommandToControl },
                    set: { server.updateMapCommandToControl($0) }
                ))
            }

            Section {
                Toggle("Speakers (Linux → Mac)", isOn: Binding(
                    get: { server.profile.audioOutputEnabled },
                    set: { newVal in
                        server.profile.audioOutputEnabled = newVal
                        Task { await server.reconfigureAudio() }
                    }
                ))

                if server.profile.audioOutputEnabled {
                    Picker("Output Device", selection: Binding(
                        get: { server.profile.preferredOutputDeviceUID },
                        set: { uid in
                            server.profile.preferredOutputDeviceUID = uid
                            Task { await server.reconfigureAudio() }
                        }
                    )) {
                        Text("System Default").tag("")
                        ForEach(workspace.outputAudioDevices) { dev in
                            Text(dev.name).tag(dev.uid)
                        }
                    }
                }

                Toggle("Microphone (Mac → Linux)", isOn: Binding(
                    get: { server.profile.audioInputEnabled },
                    set: { newVal in
                        server.profile.audioInputEnabled = newVal
                        Task { await server.reconfigureAudio() }
                    }
                ))

                if server.profile.audioInputEnabled {
                    Picker("Input Device", selection: Binding(
                        get: { server.profile.preferredInputDeviceUID },
                        set: { uid in
                            server.profile.preferredInputDeviceUID = uid
                            Task { await server.reconfigureAudio() }
                        }
                    )) {
                        Text("System Default").tag("")
                        ForEach(workspace.inputAudioDevices) { dev in
                            Text(dev.name).tag(dev.uid)
                        }
                    }
                }

                HStack {
                    Circle()
                        .fill(server.isAudioConnected ? .cyan : (server.audioError != nil ? .red : .secondary.opacity(0.4)))
                        .frame(width: 7, height: 7)
                    Text(server.audioStatusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        workspace.refreshAudioDevices()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("Rescan macOS Audio Devices")
                }

                if let err = server.audioError {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            } header: {
                Label("MacBook Audio (Dedicated UDP)", systemImage: "hifispeaker.2")
            } footer: {
                Text("Creates virtual PipeWire devices on Linux and routes newly launched apps directly to your chosen Mac speakers & microphone.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Forward Mac Camera (Mac → Linux)", isOn: Binding(
                    get: { server.profile.cameraEnabled },
                    set: { newVal in
                        server.profile.cameraEnabled = newVal
                        Task { await server.reconfigureCamera() }
                    }
                ))

                if server.profile.cameraEnabled {
                    Picker("Camera", selection: Binding(
                        get: { server.profile.preferredCameraID },
                        set: { uid in
                            server.profile.preferredCameraID = uid
                            Task { await server.reconfigureCamera() }
                        }
                    )) {
                        Text("System Default").tag("")
                        ForEach(workspace.cameraDevices) { dev in
                            Text(dev.name).tag(dev.id)
                        }
                    }

                    Picker("Quality", selection: Binding(
                        get: { server.profile.cameraPreset },
                        set: { preset in
                            server.profile.cameraPreset = preset
                            Task { await server.reconfigureCamera() }
                        }
                    )) {
                        Text("720p • 30 fps").tag("720p")
                        Text("1080p • 30 fps").tag("1080p")
                        Text("480p • 30 fps").tag("480p")
                    }

                    Picker("Linux Backend", selection: Binding(
                        get: { server.profile.cameraBackend },
                        set: { backend in
                            server.profile.cameraBackend = backend
                            Task { await server.reconfigureCamera() }
                        }
                    )) {
                        Text("PipeWire (Default)").tag("pipewire")
                        Text("V4L2 Loopback (/dev/video)").tag("v4l2")
                        Text("Both (PipeWire + V4L2)").tag("both")
                    }
                }

                HStack {
                    Circle()
                        .fill(server.isCameraConnected ? .pink : (server.cameraError != nil ? .red : .secondary.opacity(0.4)))
                        .frame(width: 7, height: 7)
                    Text(server.cameraStatusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button {
                        workspace.refreshCameraDevices()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("Rescan macOS Cameras")
                }

                if let err = server.cameraError {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                    if server.cameraStatusText == "Permission denied" {
                        Button("Open Camera Privacy Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
            } header: {
                Label("MacBook Camera (Dedicated UDP)", systemImage: "video")
            } footer: {
                Text("Publishes a PipeWire virtual camera on Linux by default (zero setup), with optional v4l2loopback (/dev/video*) support for legacy apps.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Share Local Folders (Mac → Linux)", isOn: Binding(
                    get: { server.profile.sharedFoldersEnabled },
                    set: { newVal in
                        server.profile.sharedFoldersEnabled = newVal
                        Task { await server.reconfigureSharedFolders() }
                    }
                ))

                ForEach(server.profile.sharedFolders) { entry in
                    HStack(spacing: 8) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(entry.readOnly ? .orange : .mint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            Text((entry.localPath as NSString).abbreviatingWithTildeInPath)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Button(entry.readOnly ? "R/O" : "R/W") {
                            Task { await server.toggleSharedFolderReadOnly(id: entry.id) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .tint(entry.readOnly ? .orange : .mint)
                        .help(entry.readOnly ? "Read-only — click to allow writes" : "Read & Write — click to switch to Read-only")

                        Button(role: .destructive) {
                            Task { await server.removeSharedFolder(id: entry.id) }
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .help("Stop sharing \(entry.name)")
                    }
                }

                Button {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.allowsMultipleSelection = true
                    panel.canCreateDirectories = true
                    panel.prompt = "Share Folder"
                    panel.message = "Select macOS folders to mount on \(server.profile.name) (~/MacShared)"
                    if panel.runModal() == .OK {
                        let urls = panel.urls
                        Task { await server.addSharedFolders(urls: urls) }
                    }
                } label: {
                    Label("Add Local Folder…", systemImage: "folder.badge.plus")
                }

                HStack {
                    Circle()
                        .fill(server.isSharedFoldersConnected ? .mint : (server.sharedFoldersError != nil ? .red : .secondary.opacity(0.4)))
                        .frame(width: 7, height: 7)
                    Text(server.sharedFoldersStatusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                }

                if server.isSharedFoldersConnected && !server.sharedFoldersMountPoint.isEmpty {
                    HStack(spacing: 6) {
                        Text(server.sharedFoldersMountPoint)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(server.sharedFoldersMountPoint, forType: .string)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .help("Copy Linux mount path")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                }

                if let err = server.sharedFoldersError {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            } header: {
                Label("Shared Folders (Dedicated UDP)", systemImage: "folder.badge.gearshape")
            } footer: {
                Text("Mounts selected Mac folders at ~/MacShared on Linux via unprivileged FUSE3 so apps like LibreOffice Calc can open & save files directly to your Mac.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section("Server Actions") {
                if server.isConnected {
                    Button("Disconnect Server", role: .destructive) {
                        server.disconnect()
                    }
                } else {
                    Button(server.isPaired ? "Connect Server" : "Pair & Connect…") {
                        Task { await workspace.connectOrPair(server) }
                    }
                }
                Button("Pair / Re-pair Host…") {
                    workspace.pairingServer = server
                }
                Button("Edit Server Settings…") {
                    workspace.editingServer = server
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Modal Sheets

struct ServerEditorSheet: View {
    let title: String
    @State var name: String
    @State var host: String
    @State var portText: String
    let onSave: (String, String, UInt16) -> Void

    @Environment(\.dismiss) private var dismiss

    init(title: String, initialName: String, initialHost: String, initialPort: UInt16, onSave: @escaping (String, String, UInt16) -> Void) {
        self.title = title
        self._name = State(initialValue: initialName)
        self._host = State(initialValue: initialHost)
        self._portText = State(initialValue: "\(initialPort)")
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.title2.bold())

            Form {
                TextField("Display Name (e.g. Fedora Workstation)", text: $name)
                TextField("Hostname or IP (e.g. fedoravm)", text: $host)
                TextField("QUIC UDP Port", text: $portText)
            }
            .formStyle(.grouped)
            .frame(height: 145)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    let port = UInt16(portText.trimmingCharacters(in: .whitespaces)) ?? HostEndpointConfig.defaultPort
                    onSave(name, host, port)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

struct PairingModalSheet: View {
    let server: ServerController
    @State private var token = ""
    @State private var expectedSHA256 = ""
    @State private var errorMessage: String?
    @State private var isPairing = false
    @State private var isAwaitingTrayApproval = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Pair with \(server.profile.name)", systemImage: "lock.shield.fill")
                .font(.title2.bold())

            // Option 1: One-click approval from Linux system tray
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Approve on Linux System Tray")
                            .font(.headline)
                        Text("Sends a pairing request to `maxgus-mirror-tray` on `\(server.profile.host)` for one-click Accept.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        Task {
                            isPairing = true
                            isAwaitingTrayApproval = true
                            errorMessage = nil
                            do {
                                try await server.pairAndConnect(
                                    token: "APPROVE",
                                    expectedServerSHA256: expectedSHA256
                                )
                                dismiss()
                            } catch {
                                errorMessage = error.localizedDescription
                            }
                            isAwaitingTrayApproval = false
                            isPairing = false
                        }
                    } label: {
                        Label(
                            isAwaitingTrayApproval ? "Waiting…" : "Request Approval",
                            systemImage: "bell.badge.fill"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isPairing)
                }

                if isAwaitingTrayApproval {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Waiting for you to click Accept on \(server.profile.host)…")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            HStack {
                Rectangle().fill(.separator).frame(height: 1)
                Text("OR ENTER A ONE-TIME TOKEN")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Rectangle().fill(.separator).frame(height: 1)
            }

            Text("Run `~/.local/bin/maxgus-mirror-daemon pair` on `\(server.profile.host)` or click **Generate Pairing Token** in the Linux tray.")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("Pairing Token (XXXX-XXXX-XXXX-XXXX)", text: $token)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .disabled(isPairing)

            TextField("Optional Server SHA-256 Fingerprint", text: $expectedSHA256)
                .textFieldStyle(.roundedBorder)
                .font(.system(.caption, design: .monospaced))
                .disabled(isPairing)

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button(isPairing && !isAwaitingTrayApproval ? "Pairing…" : "Pair with Token") {
                    Task {
                        isPairing = true
                        isAwaitingTrayApproval = false
                        errorMessage = nil
                        do {
                            try await server.pairAndConnect(token: token, expectedServerSHA256: expectedSHA256)
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                        isPairing = false
                    }
                }
                .buttonStyle(.bordered)
                .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isPairing)
            }
        }
        .padding(20)
        .frame(width: 490)
    }
}
