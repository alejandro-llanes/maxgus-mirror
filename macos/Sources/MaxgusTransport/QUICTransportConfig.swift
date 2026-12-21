import Foundation
import Network
import Security

/// Connection lifecycle for a paired Linux `maxgus-mirror-daemon` host.
public enum HostConnectionState: Sendable, Equatable {
    case disconnected
    case pairing
    case connecting
    case connected(hostname: String)
    case failed(String)
}

/// Endpoint configuration for connecting to a Linux host over QUIC + TLS 1.3 + mTLS.
public struct HostEndpointConfig: Sendable, Equatable {
    public static let alpnProtocol = "maxgus-mirror/1"
    public static let inputALPNProtocol = "maxgus-mirror-input/1"
    public static let audioALPNProtocol = "maxgus-mirror-audio/1"
    public static let cameraALPNProtocol = "maxgus-mirror-camera/1"
    public static let fsALPNProtocol = "maxgus-mirror-fs/1"
    public static let defaultPort: UInt16 = 9443

    public var host: String
    public var port: UInt16

    public init(host: String, port: UInt16 = Self.defaultPort) {
        self.host = host
        self.port = port
    }

    /// Builds `NWParameters` configured for QUIC + TLS 1.3 with the specified ALPN,
    /// attaching the client mTLS identity and strict Host-CA server pinning.
    public func makeQUICParameters(
        clientIdentity: SecIdentity? = nil,
        pinnedCA: SecCertificate? = nil,
        expectedServerHostname: String? = nil,
        isMultiplexGroup: Bool = true,
        alpn: String = Self.alpnProtocol,
        serviceClass: NWParameters.ServiceClass = .interactiveVideo
    ) -> NWParameters {
        let quicOptions = NWProtocolQUIC.Options(alpn: [alpn])
        if !isMultiplexGroup {
            quicOptions.direction = .bidirectional
        }
        quicOptions.idleTimeout = 300_000
        quicOptions.initialMaxData = 64 * 1024 * 1024
        quicOptions.initialMaxStreamDataBidirectionalLocal = 16 * 1024 * 1024
        quicOptions.initialMaxStreamDataBidirectionalRemote = 16 * 1024 * 1024
        quicOptions.initialMaxStreamsBidirectional = 32

        let securityOptions = quicOptions.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(securityOptions, .TLSv13)

        if let clientIdentity, let secIdentity = sec_identity_create(clientIdentity) {
            sec_protocol_options_set_local_identity(securityOptions, secIdentity)
        }

        if let pinnedCA {
            let caDER = SecCertificateCopyData(pinnedCA) as Data
            let expectedName = expectedServerHostname
            let verifyQueue = DispatchQueue(label: "com.maxgus.mirror.mtls-verify")
            sec_protocol_options_set_verify_block(securityOptions, { _, secTrust, completion in
                guard let anchor = SecCertificateCreateWithData(nil, caDER as CFData) else {
                    completion(false)
                    return
                }
                let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
                let policy = SecPolicyCreateSSL(true, expectedName as CFString?)
                SecTrustSetPolicies(trust, policy)
                SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
                SecTrustSetAnchorCertificatesOnly(trust, true)
                var evalError: CFError?
                let valid = SecTrustEvaluateWithError(trust, &evalError)
                completion(valid)
            }, verifyQueue)
        }

        let parameters = NWParameters(quic: quicOptions)
        parameters.allowLocalEndpointReuse = true
        parameters.serviceClass = serviceClass
        return parameters
    }
}
