import Foundation
import MaxgusTransport

/// A single macOS local folder shared into the remote Linux host (`~/MacShared/<name>`).
struct SharedFolderEntry: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var name: String
    var localPath: String
    var readOnly: Bool
    var enabled: Bool

    init(
        id: UUID = UUID(),
        name: String,
        localPath: String,
        readOnly: Bool = false,
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.localPath = localPath
        self.readOnly = readOnly
        self.enabled = enabled
    }
}

/// Persistent configuration for a single remote Linux application server.
struct ServerProfile: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var name: String
    var host: String
    var port: UInt16
    var streamMode: String
    var clipboardSyncEnabled: Bool
    var mapCommandToControl: Bool
    var audioOutputEnabled: Bool
    var audioInputEnabled: Bool
    var preferredOutputDeviceUID: String
    var preferredInputDeviceUID: String
    var cameraEnabled: Bool
    var preferredCameraID: String
    var cameraPreset: String
    var cameraBackend: String
    var sharedFoldersEnabled: Bool
    var sharedFolders: [SharedFolderEntry]
    var remoteMountPath: String

    init(
        id: UUID = UUID(),
        name: String,
        host: String,
        port: UInt16 = HostEndpointConfig.defaultPort,
        streamMode: String = "auto",
        clipboardSyncEnabled: Bool = true,
        mapCommandToControl: Bool = true,
        audioOutputEnabled: Bool = false,
        audioInputEnabled: Bool = false,
        preferredOutputDeviceUID: String = "",
        preferredInputDeviceUID: String = "",
        cameraEnabled: Bool = false,
        preferredCameraID: String = "",
        cameraPreset: String = "720p",
        cameraBackend: String = "pipewire",
        sharedFoldersEnabled: Bool = false,
        sharedFolders: [SharedFolderEntry] = [],
        remoteMountPath: String = ""
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.streamMode = streamMode
        self.clipboardSyncEnabled = clipboardSyncEnabled
        self.mapCommandToControl = mapCommandToControl
        self.audioOutputEnabled = audioOutputEnabled
        self.audioInputEnabled = audioInputEnabled
        self.preferredOutputDeviceUID = preferredOutputDeviceUID
        self.preferredInputDeviceUID = preferredInputDeviceUID
        self.cameraEnabled = cameraEnabled
        self.preferredCameraID = preferredCameraID
        self.cameraPreset = cameraPreset
        self.cameraBackend = cameraBackend
        self.sharedFoldersEnabled = sharedFoldersEnabled
        self.sharedFolders = sharedFolders
        self.remoteMountPath = remoteMountPath
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? HostEndpointConfig.defaultPort
        streamMode = try c.decodeIfPresent(String.self, forKey: .streamMode) ?? "auto"
        clipboardSyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .clipboardSyncEnabled) ?? true
        mapCommandToControl = try c.decodeIfPresent(Bool.self, forKey: .mapCommandToControl) ?? true
        audioOutputEnabled = try c.decodeIfPresent(Bool.self, forKey: .audioOutputEnabled) ?? false
        audioInputEnabled = try c.decodeIfPresent(Bool.self, forKey: .audioInputEnabled) ?? false
        preferredOutputDeviceUID = try c.decodeIfPresent(String.self, forKey: .preferredOutputDeviceUID) ?? ""
        preferredInputDeviceUID = try c.decodeIfPresent(String.self, forKey: .preferredInputDeviceUID) ?? ""
        cameraEnabled = try c.decodeIfPresent(Bool.self, forKey: .cameraEnabled) ?? false
        preferredCameraID = try c.decodeIfPresent(String.self, forKey: .preferredCameraID) ?? ""
        cameraPreset = try c.decodeIfPresent(String.self, forKey: .cameraPreset) ?? "720p"
        cameraBackend = try c.decodeIfPresent(String.self, forKey: .cameraBackend) ?? "pipewire"
        sharedFoldersEnabled = try c.decodeIfPresent(Bool.self, forKey: .sharedFoldersEnabled) ?? false
        sharedFolders = try c.decodeIfPresent([SharedFolderEntry].self, forKey: .sharedFolders) ?? []
        remoteMountPath = try c.decodeIfPresent(String.self, forKey: .remoteMountPath) ?? ""
    }
}

/// Persists configured Linux application servers to
/// `~/Library/Application Support/MaxgusMirror/servers.json` and auto-imports any
/// previously paired host directories so existing setups migrate seamlessly.
struct ServerProfileStore {
    private let fileURL: URL
    private let hostsDirURL: URL

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let baseDir = appSupport.appendingPathComponent("MaxgusMirror", isDirectory: true)
        self.fileURL = baseDir.appendingPathComponent("servers.json")
        self.hostsDirURL = baseDir.appendingPathComponent("hosts", isDirectory: true)
    }

    func load() -> [ServerProfile] {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([ServerProfile].self, from: data),
           !decoded.isEmpty {
            return decoded
        }

        // Auto-discover any previously paired host folders
        var discovered: [ServerProfile] = []
        if let entries = try? FileManager.default.contentsOfDirectory(
            at: hostsDirURL,
            includingPropertiesForKeys: nil
        ) {
            for dir in entries {
                let pairedURL = dir.appendingPathComponent("paired.json")
                if let data = try? Data(contentsOf: pairedURL),
                   let record = try? JSONDecoder().decode(PairedHostRecord.self, from: data) {
                    discovered.append(ServerProfile(
                        name: record.remoteHostname.isEmpty ? record.hostAddress : record.remoteHostname,
                        host: record.hostAddress,
                        port: record.port
                    ))
                }
            }
        }

        if discovered.isEmpty {
            discovered.append(ServerProfile(name: "Fedora VM", host: "fedoravm", port: HostEndpointConfig.defaultPort))
        }
        save(discovered)
        return discovered
    }

    func save(_ profiles: [ServerProfile]) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(profiles) {
            try? data.write(to: fileURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }
}
