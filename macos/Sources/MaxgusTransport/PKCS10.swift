import CryptoKit
import Foundation

public enum PKCS10Error: Error, Sendable, LocalizedError {
    case invalidPublicKeyFormat
    case signingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPublicKeyFormat: "Expected 65-byte uncompressed P-256 public key"
        case .signingFailed(let detail): "Failed to sign PKCS#10 CSR: \(detail)"
        }
    }
}

/// Pure-Swift RFC 2986 PKCS#10 DER Certificate Signing Request generator for
/// ECDSA P-256 (`secp256r1`) keys using `CryptoKit`.
public enum PKCS10Builder {
    /// Generates a DER-encoded PKCS#10 CSR signed with `privateKey` (`ecdsa-with-SHA256`).
    /// The private key stays locally on macOS and never crosses the network.
    public static func createP256CSR(commonName: String, privateKey: P256.Signing.PrivateKey) throws -> Data {
        let pubData = privateKey.publicKey.x963Representation
        guard pubData.count == 65, pubData.first == 0x04 else {
            throw PKCS10Error.invalidPublicKeyFormat
        }

        // version: INTEGER 0
        let version = derTag(0x02, content: Data([0x00]))

        // subject: SEQUENCE { SET { SEQUENCE { OID(CN 2.5.4.3), UTF8String(commonName) } } }
        let oidCN = derTag(0x06, content: Data([0x55, 0x04, 0x03]))
        let cnValue = derTag(0x0C, content: Data(commonName.utf8))
        let atv = derSequence([oidCN, cnValue])
        let rdn = derTag(0x31, content: atv)
        let subject = derSequence([rdn])

        // subjectPublicKeyInfo:
        //   algorithm: SEQUENCE { OID(1.2.840.10045.2.1 ecPublicKey), OID(1.2.840.10045.3.1.7 prime256v1) }
        //   subjectPublicKey: BIT STRING (0x00 || uncompressed point)
        let oidEcPublicKey = derTag(0x06, content: Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]))
        let oidPrime256v1 = derTag(0x06, content: Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]))
        let spkiAlgorithm = derSequence([oidEcPublicKey, oidPrime256v1])
        let spkiKeyBits = derBitString(pubData)
        let spki = derSequence([spkiAlgorithm, spkiKeyBits])

        // attributes: [0] IMPLICIT empty
        let attributes = derTag(0xA0, content: Data())

        let certificationRequestInfo = derSequence([version, subject, spki, attributes])

        let signature: Data
        do {
            signature = try privateKey.signature(for: certificationRequestInfo).derRepresentation
        } catch {
            throw PKCS10Error.signingFailed(error.localizedDescription)
        }

        // signatureAlgorithm: SEQUENCE { OID(1.2.840.10045.4.3.2 ecdsa-with-SHA256) }
        let oidEcdsaWithSHA256 = derTag(0x06, content: Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]))
        let sigAlg = derSequence([oidEcdsaWithSHA256])
        let sigBits = derBitString(signature)

        return derSequence([certificationRequestInfo, sigAlg, sigBits])
    }

    // MARK: - Minimal ASN.1 DER helpers

    private static func derSequence(_ items: [Data]) -> Data {
        var body = Data()
        for item in items { body.append(item) }
        return derTag(0x30, content: body)
    }

    private static func derBitString(_ bytes: Data) -> Data {
        var content = Data(capacity: 1 + bytes.count)
        content.append(0x00) // 0 unused trailing bits
        content.append(bytes)
        return derTag(0x03, content: content)
    }

    private static func derTag(_ tag: UInt8, content: Data) -> Data {
        var out = Data()
        out.append(tag)
        out.append(derLength(content.count))
        out.append(content)
        return out
    }

    private static func derLength(_ length: Int) -> Data {
        if length < 128 {
            return Data([UInt8(length)])
        }
        var lenBytes: [UInt8] = []
        var remaining = length
        while remaining > 0 {
            lenBytes.insert(UInt8(remaining & 0xFF), at: 0)
            remaining >>= 8
        }
        var out = Data(capacity: 1 + lenBytes.count)
        out.append(0x80 | UInt8(lenBytes.count))
        out.append(contentsOf: lenBytes)
        return out
    }
}
