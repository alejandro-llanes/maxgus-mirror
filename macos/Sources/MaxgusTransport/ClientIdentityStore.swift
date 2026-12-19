import CryptoKit
import Foundation
import Security

public enum IdentityStoreError: Error, Sendable, LocalizedError {
    case pkcs12ExportFailed(String)
    case pkcs12ImportFailed(OSStatus)
    case invalidCertificateDER
    case hostNotPaired(String)
    case legacyKeychainNeedsRepair(String)

    public var errorDescription: String? {
        switch self {
        case .pkcs12ExportFailed(let detail): "Failed to package client mTLS identity: \(detail)"
        case .pkcs12ImportFailed(let status): "Failed to load in-memory mTLS identity (OSStatus \(status))"
        case .invalidCertificateDER: "Invalid X.509 DER certificate data"
        case .hostNotPaired(let host): "Host '\(host)' is not paired yet"
        case .legacyKeychainNeedsRepair(let host):
            "Host '\(host)' was paired with an older login-keychain format. Please click 'Pair / Re-pair Host…' once to migrate to prompt-free mTLS."
        }
    }
}

/// Persisted metadata for a paired Linux host (`0600` in Application Support).
public struct PairedHostRecord: Sendable, Codable, Equatable {
    public var hostAddress: String
    public var port: UInt16
    public var remoteHostname: String
    public var caCertDER: Data
    public var clientCertDER: Data
    public var caFingerprintSHA256: String
    public var pairedAtISO8601: String
    public var p12Passphrase: String?

    public init(
        hostAddress: String,
        port: UInt16,
        remoteHostname: String,
        caCertDER: Data,
        clientCertDER: Data,
        p12Passphrase: String? = nil,
        pairedAt: Date = Date()
    ) {
        self.hostAddress = hostAddress
        self.port = port
        self.remoteHostname = remoteHostname
        self.caCertDER = caCertDER
        self.clientCertDER = clientCertDER
        self.caFingerprintSHA256 = Self.sha256ColonHex(caCertDER)
        self.pairedAtISO8601 = ISO8601DateFormatter().string(from: pairedAt)
        self.p12Passphrase = p12Passphrase
    }

    public static func sha256ColonHex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}

/// Manages per-host client mTLS identities using `CryptoKit` + `0600` PKCS#12 storage
/// loaded strictly into process memory via `SecPKCS12Import` (`kSecImportToMemoryOnly`).
///
/// This avoids macOS Login Keychain ACL password dialogs across `MaxgusMirrorApp`,
/// `mxmcli`, and unsigned development rebuilds while keeping the private key local to macOS.
public struct ClientIdentityStore: Sendable {
    public let baseDirectory: URL

    public init(baseDirectory: URL? = nil) {
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.baseDirectory = appSupport.appendingPathComponent("MaxgusMirror/hosts", isDirectory: true)
        }
    }

    /// Generates a fresh local ECDSA P-256 signing key.
    public func generateClientKey() -> P256.Signing.PrivateKey {
        P256.Signing.PrivateKey()
    }

    /// Saves the Host CA + CA-signed client certificate and packages `(privateKey, clientCertDER)`
    /// into a `0600` PKCS#12 file (`identity.p12`) for prompt-free in-memory `SecIdentity` loading.
    public func savePairedHost(_ record: PairedHostRecord, privateKey: P256.Signing.PrivateKey) throws {
        guard SecCertificateCreateWithData(nil, record.clientCertDER as CFData) != nil,
              SecCertificateCreateWithData(nil, record.caCertDER as CFData) != nil else {
            throw IdentityStoreError.invalidCertificateDER
        }

        let hostDir = hostDirectory(for: record.hostAddress)
        try FileManager.default.createDirectory(at: hostDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hostDir.path)

        let passphrase = randomHexPassphrase()
        let p12URL = hostDir.appendingPathComponent("identity.p12")
        try exportPKCS12(
            privateKeyPEM: privateKey.pemRepresentation,
            clientCertDER: record.clientCertDER,
            caCertDER: record.caCertDER,
            passphrase: passphrase,
            outputURL: p12URL
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p12URL.path)

        var storedRecord = record
        storedRecord.p12Passphrase = passphrase

        let recordURL = hostDir.appendingPathComponent("paired.json")
        let data = try JSONEncoder().encode(storedRecord)
        try data.write(to: recordURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: recordURL.path)
    }

    public func loadPairedHost(for hostAddress: String) throws -> PairedHostRecord {
        let recordURL = hostDirectory(for: hostAddress).appendingPathComponent("paired.json")
        guard FileManager.default.fileExists(atPath: recordURL.path) else {
            throw IdentityStoreError.hostNotPaired(hostAddress)
        }
        let data = try Data(contentsOf: recordURL)
        return try JSONDecoder().decode(PairedHostRecord.self, from: data)
    }

    public func isPaired(hostAddress: String) -> Bool {
        let hostDir = hostDirectory(for: hostAddress)
        let recordURL = hostDir.appendingPathComponent("paired.json")
        let p12URL = hostDir.appendingPathComponent("identity.p12")
        return FileManager.default.fileExists(atPath: recordURL.path)
            && FileManager.default.fileExists(atPath: p12URL.path)
    }

    /// Loads an in-memory `SecIdentity` via `SecPKCS12Import` (`kSecImportToMemoryOnly`)
    /// without touching the macOS Login Keychain (zero password prompts).
    public func loadCredentials(for hostAddress: String) throws -> (record: PairedHostRecord, identity: SecIdentity, caCertificate: SecCertificate) {
        let record = try loadPairedHost(for: hostAddress)
        let p12URL = hostDirectory(for: hostAddress).appendingPathComponent("identity.p12")

        guard let passphrase = record.p12Passphrase,
              FileManager.default.fileExists(atPath: p12URL.path) else {
            throw IdentityStoreError.legacyKeychainNeedsRepair(hostAddress)
        }

        guard let caCert = SecCertificateCreateWithData(nil, record.caCertDER as CFData) else {
            throw IdentityStoreError.invalidCertificateDER
        }

        let p12Data = try Data(contentsOf: p12URL)
        let options: [String: Any] = [
            kSecImportExportPassphrase as String: passphrase,
            kSecImportToMemoryOnly as String: kCFBooleanTrue as Any,
        ]
        var items: CFArray?
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let array = items as? [[String: Any]],
              let first = array.first,
              let identityObj = first[kSecImportItemIdentity as String] else {
            throw IdentityStoreError.pkcs12ImportFailed(status)
        }
        let identity = identityObj as! SecIdentity
        return (record, identity, caCert)
    }

    // MARK: - Helpers

    private func exportPKCS12(
        privateKeyPEM: String,
        clientCertDER: Data,
        caCertDER: Data,
        passphrase: String,
        outputURL: URL
    ) throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maxgus-p12-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tempDir.path)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyURL = tempDir.appendingPathComponent("client.key.pem")
        let certURL = tempDir.appendingPathComponent("client.crt.pem")
        let caURL = tempDir.appendingPathComponent("ca.crt.pem")

        try Data(privateKeyPEM.utf8).write(to: keyURL, options: .atomic)
        try Data(pemEncode(label: "CERTIFICATE", der: clientCertDER).utf8).write(to: certURL, options: .atomic)
        try Data(pemEncode(label: "CERTIFICATE", der: caCertDER).utf8).write(to: caURL, options: .atomic)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = [
            "pkcs12", "-export",
            "-inkey", keyURL.path,
            "-in", certURL.path,
            "-certfile", caURL.path,
            "-out", outputURL.path,
            "-passout", "env:MAXGUS_P12_PASS",
        ]
        var env = ProcessInfo.processInfo.environment
        env["MAXGUS_P12_PASS"] = passphrase
        process.environment = env

        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = Pipe()

        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let errStr = String(data: errData, encoding: .utf8) ?? "exit status \(process.terminationStatus)"
            throw IdentityStoreError.pkcs12ExportFailed(errStr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func pemEncode(label: String, der: Data) -> String {
        let base64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n\(base64)\n-----END \(label)-----\n"
    }

    private func randomHexPassphrase() -> String {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { bytes in
            bytes.map { String(format: "%02x", $0) }.joined()
        }
    }

    private func hostDirectory(for hostAddress: String) -> URL {
        baseDirectory.appendingPathComponent(sanitizedHost(hostAddress), isDirectory: true)
    }

    private func sanitizedHost(_ hostAddress: String) -> String {
        hostAddress.lowercased().map { ch in
            ch.isLetter || ch.isNumber || ch == "." || ch == "-" ? ch : "_"
        }.reduce(into: "") { $0.append($1) }
    }
}
