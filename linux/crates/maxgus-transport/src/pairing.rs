//! Single-use, short-lived pairing token management for mTLS bootstrap.

use std::fs;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use rand::Rng;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::TransportError;
use crate::certs::{ensure_private_dir, write_private_file};

const PAIRING_FILE: &str = "pairing.json";
const TOKEN_ALPHABET: &[u8] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789"; // unambiguous Crockford-style

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PendingPairing {
    token_sha256_hex: String,
    expires_at_unix: u64,
}

#[derive(Debug, Clone)]
pub struct GeneratedPairingToken {
    pub token: String,
    pub expires_at_unix: u64,
    pub ttl_seconds: u64,
}

/// Generates a single-use pairing token (`XXXX-XXXX-XXXX-XXXX`), stores its
/// SHA-256 hash in `cert_dir/pairing.json` (`0600`), and returns the plaintext token
/// for display by `maxgus-mirror-daemon pair`.
pub fn create_pairing_token(
    cert_dir: &Path,
    ttl_seconds: u64,
) -> Result<GeneratedPairingToken, TransportError> {
    ensure_private_dir(cert_dir)?;

    let mut rng = rand::rng();
    let mut groups = Vec::with_capacity(4);
    for _ in 0..4 {
        let mut group = String::with_capacity(4);
        for _ in 0..4 {
            let idx = rng.random_range(0..TOKEN_ALPHABET.len());
            group.push(TOKEN_ALPHABET[idx] as char);
        }
        groups.push(group);
    }
    let token = groups.join("-");

    let now = unix_now();
    let expires_at_unix = now.saturating_add(ttl_seconds);
    let record = PendingPairing {
        token_sha256_hex: hash_token(&token),
        expires_at_unix,
    };

    let json = serde_json::to_vec_pretty(&record)
        .map_err(|e| TransportError::Pki(format!("serialize pairing.json: {e}")))?;
    write_private_file(&cert_dir.join(PAIRING_FILE), &json, 0o600)?;

    Ok(GeneratedPairingToken {
        token,
        expires_at_unix,
        ttl_seconds,
    })
}

/// Validates and immediately burns a single-use pairing token.
pub fn consume_pairing_token(cert_dir: &Path, candidate: &str) -> Result<(), TransportError> {
    let path = cert_dir.join(PAIRING_FILE);
    if !path.exists() {
        return Err(TransportError::PairingRejected(
            "no active pairing token on daemon; run `maxgus-mirror-daemon pair`".to_string(),
        ));
    }

    let raw = fs::read_to_string(&path)?;
    let record: PendingPairing = serde_json::from_str(&raw)
        .map_err(|_| TransportError::PairingRejected("corrupted pairing record".to_string()))?;

    let now = unix_now();
    if now > record.expires_at_unix {
        let _ = fs::remove_file(&path);
        return Err(TransportError::PairingRejected(
            "pairing token expired; generate a new one with `maxgus-mirror-daemon pair`"
                .to_string(),
        ));
    }

    let normalized = candidate.trim().to_ascii_uppercase();
    let candidate_hash = hash_token(&normalized);
    if !constant_time_eq(candidate_hash.as_bytes(), record.token_sha256_hex.as_bytes()) {
        return Err(TransportError::PairingRejected(
            "invalid pairing token".to_string(),
        ));
    }

    // Single-use: remove immediately once validated.
    let _ = fs::remove_file(&path);
    Ok(())
}

fn hash_token(token: &str) -> String {
    let digest = Sha256::digest(token.as_bytes());
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn token_is_single_use_and_rejects_wrong_input() {
        let dir = std::env::temp_dir().join(format!(
            "maxgus-pair-test-{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));

        let generated = create_pairing_token(&dir, 300).expect("create token");
        assert_eq!(generated.token.len(), 19);

        assert!(consume_pairing_token(&dir, "WRONG-TOKEN-0000-0000").is_err());
        consume_pairing_token(&dir, &generated.token.to_lowercase()).expect("valid token");
        // Second use must fail
        assert!(consume_pairing_token(&dir, &generated.token).is_err());

        let _ = fs::remove_dir_all(&dir);
    }
}
