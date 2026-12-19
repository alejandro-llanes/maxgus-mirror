//! Shared Control Plane & Data Plane wire protocols for Maxgus-mirror.
//!
//! Conforms to `protocol/control-plane.cddl` and `protocol/data-plane.cddl`:
//! - Wire frame: `uint32_be(payload_len) || cbor(...)`
//! - Max frame size: 64 MiB

pub mod data_plane;
pub mod fs_plane;

use serde::{Deserialize, Serialize};
use thiserror::Error;

pub const PROTOCOL_VERSION: u32 = 1;
pub const MAX_FRAME_SIZE: usize = 64 * 1024 * 1024;
pub const FRAME_HEADER_LEN: usize = 4;

#[derive(Debug, Error)]
pub enum ProtocolError {
    #[error("frame length {0} exceeds maximum {MAX_FRAME_SIZE} bytes")]
    FrameTooLarge(usize),
    #[error("incomplete frame: expected {expected} bytes, got {actual}")]
    IncompleteFrame { expected: usize, actual: usize },
    #[error("CBOR serialization error: {0}")]
    Encode(String),
    #[error("CBOR deserialization error: {0}")]
    Decode(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ControlEnvelope {
    pub version: u32,
    pub request_id: u64,
    pub message: ControlMessage,
}

impl ControlEnvelope {
    pub fn new(request_id: u64, message: ControlMessage) -> Self {
        Self {
            version: PROTOCOL_VERSION,
            request_id,
            message,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ControlMessage {
    Hello(Hello),
    HelloAck(HelloAck),
    Heartbeat(Heartbeat),
    HeartbeatAck(HeartbeatAck),
    ListApps(ListApps),
    AppCatalog(AppCatalog),
    GetAppIcon(GetAppIcon),
    AppIcon(AppIcon),
    LaunchApp(LaunchApp),
    LaunchAppResponse(LaunchAppResponse),
    KillApp(KillApp),
    KillAppResponse(KillAppResponse),
    ClipboardUpdate(ClipboardUpdate),
    Error(ErrorPayload),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Hello {
    pub client_name: String,
    pub client_version: String,
    pub capabilities: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HelloAck {
    pub daemon_version: String,
    pub hostname: String,
    pub capabilities: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Heartbeat {
    pub timestamp_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HeartbeatAck {
    pub timestamp_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ListApps {
    pub include_hidden: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppEntry {
    pub id: String,
    pub name: String,
    pub comment: Option<String>,
    pub categories: Vec<String>,
    pub icon_name: Option<String>,
    pub terminal: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppCatalog {
    pub apps: Vec<AppEntry>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GetAppIcon {
    pub app_id: String,
    pub preferred_size: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppIcon {
    pub app_id: String,
    pub mime_type: String,
    #[serde(with = "serde_bytes")]
    pub data: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LaunchApp {
    pub app_id: String,
    pub args: Vec<String>,
    /// Fixed-point 1/120 scale (e.g. 240 = 2.0x Retina).
    pub scale_factor: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LaunchAppResponse {
    pub session_id: String,
    pub stream_id: u64,
    pub wayland_display: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KillApp {
    pub session_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KillAppResponse {
    pub session_id: String,
    pub terminated: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClipboardUpdate {
    pub mime_type: String,
    #[serde(with = "serde_bytes")]
    pub data: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ErrorPayload {
    pub code: String,
    pub message: String,
}

/// Pairing bootstrap messages exchanged over ALPN `maxgus-mirror-pair/1`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PairMessage {
    PairRequest(PairRequest),
    PairResponse(PairResponse),
    PairError(ErrorPayload),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PairRequest {
    pub token: String,
    pub client_name: String,
    #[serde(with = "serde_bytes")]
    pub csr_der: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PairResponse {
    #[serde(with = "serde_bytes")]
    pub ca_cert_der: Vec<u8>,
    #[serde(with = "serde_bytes")]
    pub client_cert_der: Vec<u8>,
    pub hostname: String,
    pub daemon_version: String,
}

/// Encode any serializable CBOR payload into a length-prefixed wire frame.
pub fn encode_cbor_frame<T: Serialize>(value: &T) -> Result<Vec<u8>, ProtocolError> {
    let mut payload = Vec::new();
    ciborium::into_writer(value, &mut payload)
        .map_err(|err| ProtocolError::Encode(err.to_string()))?;

    if payload.len() > MAX_FRAME_SIZE {
        return Err(ProtocolError::FrameTooLarge(payload.len()));
    }

    let len = payload.len() as u32;
    let mut frame = Vec::with_capacity(FRAME_HEADER_LEN + payload.len());
    frame.extend_from_slice(&len.to_be_bytes());
    frame.extend_from_slice(&payload);
    Ok(frame)
}

/// Decode a single length-prefixed CBOR wire frame into `T`.
pub fn decode_cbor_frame<T: for<'de> Deserialize<'de>>(bytes: &[u8]) -> Result<T, ProtocolError> {
    if bytes.len() < FRAME_HEADER_LEN {
        return Err(ProtocolError::IncompleteFrame {
            expected: FRAME_HEADER_LEN,
            actual: bytes.len(),
        });
    }

    let payload_len = u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as usize;
    if payload_len > MAX_FRAME_SIZE {
        return Err(ProtocolError::FrameTooLarge(payload_len));
    }

    let total_len = FRAME_HEADER_LEN + payload_len;
    if bytes.len() < total_len {
        return Err(ProtocolError::IncompleteFrame {
            expected: total_len,
            actual: bytes.len(),
        });
    }

    ciborium::from_reader(&bytes[FRAME_HEADER_LEN..total_len])
        .map_err(|err| ProtocolError::Decode(err.to_string()))
}

/// Encode a `ControlEnvelope` into a length-prefixed CBOR wire frame.
pub fn encode_frame(envelope: &ControlEnvelope) -> Result<Vec<u8>, ProtocolError> {
    encode_cbor_frame(envelope)
}

/// Decode a single length-prefixed CBOR wire frame into a `ControlEnvelope`.
pub fn decode_frame(bytes: &[u8]) -> Result<ControlEnvelope, ProtocolError> {
    decode_cbor_frame(bytes)
}

/// Encode a `PairMessage` into a length-prefixed CBOR wire frame.
pub fn encode_pair_frame(message: &PairMessage) -> Result<Vec<u8>, ProtocolError> {
    encode_cbor_frame(message)
}

/// Decode a single length-prefixed CBOR wire frame into a `PairMessage`.
pub fn decode_pair_frame(bytes: &[u8]) -> Result<PairMessage, ProtocolError> {
    decode_cbor_frame(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_hello_frame() {
        let env = ControlEnvelope::new(
            1,
            ControlMessage::Hello(Hello {
                client_name: "maxgus-mirror-macos".to_string(),
                client_version: "0.1.0".to_string(),
                capabilities: vec!["wl_shm_lz4".to_string(), "clipboard".to_string()],
            }),
        );

        let frame = encode_frame(&env).expect("encode hello");
        let decoded = decode_frame(&frame).expect("decode hello");
        assert_eq!(env, decoded);
    }

    #[test]
    fn roundtrip_binary_payload_uses_cbor_bstr() {
        let raw = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
        let env = ControlEnvelope::new(
            42,
            ControlMessage::AppIcon(AppIcon {
                app_id: "org.kde.konsole".to_string(),
                mime_type: "image/png".to_string(),
                data: raw.clone(),
            }),
        );

        let frame = encode_frame(&env).expect("encode icon");
        let decoded = decode_frame(&frame).expect("decode icon");
        assert_eq!(env, decoded);
        // Verify CBOR byte string tag (0x48 = major type 2, length 8) followed by PNG magic
        assert!(frame.windows(9).any(|w| w[0] == 0x48 && &w[1..] == raw.as_slice()));
    }

    #[test]
    fn golden_heartbeat_wire_vector_matches_swift() {
        let env = ControlEnvelope::new(
            7,
            ControlMessage::Heartbeat(Heartbeat {
                timestamp_ms: 1_700_000_000_000,
            }),
        );
        let frame = encode_frame(&env).expect("encode heartbeat");
        // Deterministic CBOR encoding of:
        // { "version": 1, "request_id": 7, "message": { "heartbeat": { "timestamp_ms": 1700000000000 } } }
        let expected_hex = concat!(
            "00000040",                                           // u32 BE length = 64 bytes
            "a3",                                                 // map(3)
            "6776657273696f6e", "01",                             // "version": 1
            "6a726571756573745f6964", "07",                       // "request_id": 7
            "676d657373616765",                                   // "message":
            "a1",                                                 //   map(1)
            "69686561727462656174",                               //   "heartbeat":
            "a1",                                                 //     map(1)
            "6c74696d657374616d705f6d73",                         //     "timestamp_ms":
            "1b0000018bcfe56800"                                  //     1700000000000 (u64)
        );
        let actual_hex: String = frame.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(actual_hex, expected_hex);
    }

    #[test]
    fn rejects_oversized_frame_header() {
        let oversized = ((MAX_FRAME_SIZE + 1) as u32).to_be_bytes();
        let err = decode_frame(&oversized).expect_err("must reject oversized frame");
        assert!(matches!(err, ProtocolError::FrameTooLarge(_)));
    }
}
