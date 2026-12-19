//! Host CA, server certificate, and PKCS#10 CSR signing for Maxgus-mirror mTLS.

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::net::{IpAddr, UdpSocket};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

use rcgen::{
    BasicConstraints, Certificate, CertificateParams, CertificateSigningRequestParams, DnType,
    ExtendedKeyUsagePurpose, IsCa, KeyPair, KeyUsagePurpose,
};
use rustls_pki_types::pem::PemObject;
use rustls_pki_types::{CertificateDer, CertificateSigningRequestDer, PrivateKeyDer};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use time::{Duration, OffsetDateTime};

use crate::TransportError;

const CA_CERT_FILE: &str = "ca.crt.pem";
const CA_KEY_FILE: &str = "ca.key.pem";
const SERVER_CERT_FILE: &str = "server.crt.pem";
const SERVER_KEY_FILE: &str = "server.key.pem";
const SERVER_SANS_FILE: &str = "server_sans.json";
const CLIENTS_FILE: &str = "clients.json";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PairedClientRecord {
    pub client_name: String,
    pub cert_fingerprint_sha256: String,
    pub issued_at_unix: i64,
}

/// Loaded or newly initialized PKI material stored in `~/.config/maxgus-mirror/`.
pub struct HostPki {
    pub cert_dir: PathBuf,
    pub hostname: String,
    pub ca_cert_der: CertificateDer<'static>,
    pub ca_cert_pem: String,
    ca_key_pem: String,
    pub server_cert_der: CertificateDer<'static>,
    pub server_key_der: PrivateKeyDer<'static>,
}

impl HostPki {
    /// Loads existing Host CA and server certificate from `cert_dir`, or
    /// generates them on first run with strict `0700`/`0600` permissions.
    pub fn load_or_init(cert_dir: &Path, extra_sans: &[String]) -> Result<Self, TransportError> {
        ensure_private_dir(cert_dir)?;
        let hostname = detect_hostname();

        let ca_cert_path = cert_dir.join(CA_CERT_FILE);
        let ca_key_path = cert_dir.join(CA_KEY_FILE);

        let (ca_cert_pem, ca_key_pem, ca_cert_der) =
            if ca_cert_path.exists() && ca_key_path.exists() {
                let cert_pem = fs::read_to_string(&ca_cert_path)?;
                let key_pem = fs::read_to_string(&ca_key_path)?;
                let der = CertificateDer::from_pem_slice(cert_pem.as_bytes())
                    .map_err(|e| TransportError::Pki(format!("invalid CA PEM: {e}")))?;
                (cert_pem, key_pem, der)
            } else {
                let ca_key = KeyPair::generate()
                    .map_err(|e| TransportError::Pki(format!("generate CA key: {e}")))?;
                let mut ca_params = CertificateParams::new(Vec::<String>::new())
                    .map_err(|e| TransportError::Pki(format!("CA params: {e}")))?;
                ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
                ca_params.key_usages = vec![
                    KeyUsagePurpose::KeyCertSign,
                    KeyUsagePurpose::CrlSign,
                    KeyUsagePurpose::DigitalSignature,
                ];
                ca_params
                    .distinguished_name
                    .push(DnType::CommonName, format!("Maxgus-mirror CA ({hostname})"));
                let now = OffsetDateTime::now_utc();
                ca_params.not_before = now - Duration::hours(1);
                ca_params.not_after = now + Duration::days(3650);

                let ca_cert = ca_params
                    .self_signed(&ca_key)
                    .map_err(|e| TransportError::Pki(format!("self-sign CA: {e}")))?;

                let cert_pem = ca_cert.pem();
                let key_pem = ca_key.serialize_pem();
                let der = ca_cert.der().clone();

                write_private_file(&ca_cert_path, cert_pem.as_bytes(), 0o644)?;
                write_private_file(&ca_key_path, key_pem.as_bytes(), 0o600)?;
                (cert_pem, key_pem, der)
            };

        let server_cert_path = cert_dir.join(SERVER_CERT_FILE);
        let server_key_path = cert_dir.join(SERVER_KEY_FILE);
        let server_sans_path = cert_dir.join(SERVER_SANS_FILE);

        let mut desired_sans = collect_default_sans(&hostname);
        for san in extra_sans {
            if !desired_sans.contains(san) {
                desired_sans.push(san.clone());
            }
        }

        let existing_sans: Vec<String> = fs::read_to_string(&server_sans_path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();
        let sans_satisfied = desired_sans.iter().all(|s| existing_sans.contains(s));

        let (server_cert_der, server_key_der) = if server_cert_path.exists()
            && server_key_path.exists()
            && (extra_sans.is_empty() || sans_satisfied)
        {
            let cert_pem = fs::read(&server_cert_path)?;
            let key_pem = fs::read(&server_key_path)?;
            let cert_der = CertificateDer::from_pem_slice(&cert_pem)
                .map_err(|e| TransportError::Pki(format!("invalid server cert PEM: {e}")))?;
            let key_der = PrivateKeyDer::from_pem_slice(&key_pem)
                .map_err(|e| TransportError::Pki(format!("invalid server key PEM: {e}")))?;
            (cert_der, key_der)
        } else {
            let (ca_cert, ca_key) = load_ca_signer(&ca_cert_pem, &ca_key_pem)?;
            let mut merged_sans = existing_sans;
            for san in desired_sans {
                if !merged_sans.contains(&san) {
                    merged_sans.push(san);
                }
            }

            let server_key = KeyPair::generate()
                .map_err(|e| TransportError::Pki(format!("generate server key: {e}")))?;
            let mut server_params = CertificateParams::new(merged_sans.clone())
                .map_err(|e| TransportError::Pki(format!("server cert params: {e}")))?;
            server_params.is_ca = IsCa::NoCa;
            server_params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
            server_params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
            server_params
                .distinguished_name
                .push(DnType::CommonName, hostname.clone());
            // Keep server certificate validity <= 365 days for Apple SecTrust compliance.
            let now = OffsetDateTime::now_utc();
            server_params.not_before = now - Duration::hours(1);
            server_params.not_after = now + Duration::days(365);

            let server_cert = server_params
                .signed_by(&server_key, &ca_cert, &ca_key)
                .map_err(|e| TransportError::Pki(format!("sign server cert: {e}")))?;

            let cert_pem = server_cert.pem();
            let key_pem = server_key.serialize_pem();
            write_private_file(&server_cert_path, cert_pem.as_bytes(), 0o644)?;
            write_private_file(&server_key_path, key_pem.as_bytes(), 0o600)?;
            if let Ok(sans_json) = serde_json::to_vec_pretty(&merged_sans) {
                let _ = write_private_file(&server_sans_path, &sans_json, 0o644);
            }

            let key_der = PrivateKeyDer::from_pem_slice(key_pem.as_bytes())
                .map_err(|e| TransportError::Pki(format!("parse generated server key: {e}")))?;
            (server_cert.der().clone(), key_der)
        };

        Ok(Self {
            cert_dir: cert_dir.to_path_buf(),
            hostname,
            ca_cert_der,
            ca_cert_pem,
            ca_key_pem,
            server_cert_der,
            server_key_der,
        })
    }

    /// SHA-256 fingerprint of the Host CA certificate formatted as colon-separated uppercase hex.
    pub fn ca_fingerprint_sha256(&self) -> String {
        sha256_colon_hex(self.ca_cert_der.as_ref())
    }

    /// SHA-256 fingerprint of the daemon's TLS server certificate.
    pub fn server_fingerprint_sha256(&self) -> String {
        sha256_colon_hex(self.server_cert_der.as_ref())
    }

    /// Validates a client's PKCS#10 DER CSR and signs a 365-day `ClientAuth` certificate
    /// using the Host CA. The client's private key never leaves macOS.
    pub fn sign_client_csr(
        &self,
        csr_der: &[u8],
        client_name: &str,
    ) -> Result<Vec<u8>, TransportError> {
        let (ca_cert, ca_key) = load_ca_signer(&self.ca_cert_pem, &self.ca_key_pem)?;
        let csr_der_wrapped = CertificateSigningRequestDer::from(csr_der);
        let mut csr = CertificateSigningRequestParams::from_der(&csr_der_wrapped)
            .map_err(|e| TransportError::Pki(format!("invalid client CSR: {e}")))?;

        csr.params.is_ca = IsCa::NoCa;
        csr.params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
        csr.params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ClientAuth];
        let now = OffsetDateTime::now_utc();
        csr.params.not_before = now - Duration::hours(1);
        csr.params.not_after = now + Duration::days(365);

        let signed = csr
            .signed_by(&ca_cert, &ca_key)
            .map_err(|e| TransportError::Pki(format!("sign client CSR: {e}")))?;

        let cert_der = signed.der().to_vec();
        let record = PairedClientRecord {
            client_name: client_name.to_string(),
            cert_fingerprint_sha256: sha256_colon_hex(&cert_der),
            issued_at_unix: now.unix_timestamp(),
        };
        append_client_record(&self.cert_dir, record)?;

        Ok(cert_der)
    }

    pub fn clone_server_key(&self) -> PrivateKeyDer<'static> {
        self.server_key_der.clone_key()
    }
}

fn load_ca_signer(
    ca_cert_pem: &str,
    ca_key_pem: &str,
) -> Result<(Certificate, KeyPair), TransportError> {
    let ca_key = KeyPair::from_pem(ca_key_pem)
        .map_err(|e| TransportError::Pki(format!("load CA key: {e}")))?;
    let ca_params = CertificateParams::from_ca_cert_pem(ca_cert_pem)
        .map_err(|e| TransportError::Pki(format!("parse CA cert params: {e}")))?;
    let ca_cert = ca_params
        .self_signed(&ca_key)
        .map_err(|e| TransportError::Pki(format!("reconstruct CA signer: {e}")))?;
    Ok((ca_cert, ca_key))
}

fn append_client_record(
    cert_dir: &Path,
    record: PairedClientRecord,
) -> Result<(), TransportError> {
    let path = cert_dir.join(CLIENTS_FILE);
    let mut records: Vec<PairedClientRecord> = if path.exists() {
        let raw = fs::read_to_string(&path)?;
        serde_json::from_str(&raw).unwrap_or_default()
    } else {
        Vec::new()
    };
    records.push(record);
    let json = serde_json::to_vec_pretty(&records)
        .map_err(|e| TransportError::Pki(format!("serialize clients.json: {e}")))?;
    write_private_file(&path, &json, 0o600)?;
    Ok(())
}

pub fn sha256_colon_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    digest
        .iter()
        .map(|b| format!("{b:02X}"))
        .collect::<Vec<_>>()
        .join(":")
}

pub fn ensure_private_dir(dir: &Path) -> Result<(), TransportError> {
    if !dir.exists() {
        fs::create_dir_all(dir)?;
    }
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
    Ok(())
}

pub fn write_private_file(path: &Path, data: &[u8], mode: u32) -> Result<(), TransportError> {
    let mut file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(mode)
        .open(path)?;
    file.write_all(data)?;
    file.flush()?;
    fs::set_permissions(path, fs::Permissions::from_mode(mode))?;
    Ok(())
}

pub fn detect_hostname() -> String {
    fs::read_to_string("/proc/sys/kernel/hostname")
        .or_else(|_| fs::read_to_string("/etc/hostname"))
        .map(|s| s.trim().to_string())
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "maxgus-linux".to_string())
}

pub fn detect_primary_ipv4() -> Option<IpAddr> {
    let sock = UdpSocket::bind("0.0.0.0:0").ok()?;
    sock.connect("1.1.1.1:80").ok()?;
    Some(sock.local_addr().ok()?.ip())
}

fn collect_default_sans(hostname: &str) -> Vec<String> {
    let mut sans = vec![
        hostname.to_string(),
        "localhost".to_string(),
        "127.0.0.1".to_string(),
    ];
    if let Some(ip) = detect_primary_ipv4() {
        let ip_str = ip.to_string();
        if !sans.contains(&ip_str) {
            sans.push(ip_str);
        }
    }
    sans
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn initializes_host_pki_and_signs_client_csr() {
        let dir = std::env::temp_dir().join(format!(
            "maxgus-pki-test-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));

        let pki = HostPki::load_or_init(&dir, &["fedoravm".to_string()]).expect("init pki");
        assert!(!pki.ca_fingerprint_sha256().is_empty());
        assert!(!pki.server_fingerprint_sha256().is_empty());

        // Generate a simulated macOS client key + PKCS#10 CSR
        let client_key = KeyPair::generate().expect("client key");
        let mut client_params = CertificateParams::new(Vec::<String>::new()).expect("params");
        client_params
            .distinguished_name
            .push(DnType::CommonName, "macbook-test");
        let csr = client_params
            .serialize_request(&client_key)
            .expect("serialize csr");

        let signed_der = pki
            .sign_client_csr(csr.der(), "macbook-test")
            .expect("sign csr");
        assert!(!signed_der.is_empty());

        // Reloading from disk preserves exact same CA cert
        let reloaded = HostPki::load_or_init(&dir, &[]).expect("reload pki");
        assert_eq!(pki.ca_cert_der.as_ref(), reloaded.ca_cert_der.as_ref());

        let _ = fs::remove_dir_all(&dir);
    }
}
