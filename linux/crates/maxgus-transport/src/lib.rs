//! QUIC + TLS 1.3 + mTLS transport for `maxgus-mirror-daemon`.

pub mod admin;
pub mod certs;
pub mod fs_share;
pub mod pairing;
pub mod server;

use std::net::SocketAddr;
use std::path::PathBuf;
use std::time::Duration;

use thiserror::Error;

/// ALPN identifier negotiated over QUIC / TLS 1.3 for mTLS Control & Video/Data Plane.
pub const ALPN_PROTOCOL: &[u8] = b"maxgus-mirror/1";

/// ALPN identifier for dedicated low-latency mTLS Input QUIC/UDP connection
/// (independent UDP socket & congestion window from bulk video/LZ4 frames).
pub const ALPN_INPUT_PROTOCOL: &[u8] = b"maxgus-mirror-input/1";

/// ALPN identifier for dedicated mTLS Bidirectional Audio QUIC/UDP connection
/// (PipeWire virtual speakers & microphone <-> macOS CoreAudio devices).
pub const ALPN_AUDIO_PROTOCOL: &[u8] = b"maxgus-mirror-audio/1";

/// ALPN identifier for dedicated mTLS Camera QUIC/UDP connection
/// (macOS AVFoundation camera -> Linux PipeWire Video/Source & optional v4l2loopback).
pub const ALPN_CAMERA_PROTOCOL: &[u8] = b"maxgus-mirror-camera/1";

/// ALPN identifier for dedicated mTLS Shared Folder (FUSE3) QUIC/UDP connection
/// (mounts selected macOS local folders at `~/MacShared` on Linux).
pub const ALPN_FS_PROTOCOL: &[u8] = b"maxgus-mirror-fs/1";

/// ALPN identifier negotiated over QUIC / TLS 1.3 for one-time certificate pairing.
pub const ALPN_PAIR_PROTOCOL: &[u8] = b"maxgus-mirror-pair/1";

/// Default UDP port for the QUIC listener.
pub const DEFAULT_LISTEN_PORT: u16 = 9443;

#[derive(Debug, Error)]
pub enum TransportError {
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("PKI error: {0}")]
    Pki(String),
    #[error("pairing rejected: {0}")]
    PairingRejected(String),
    #[error("QUIC configuration error: {0}")]
    Config(String),
    #[error("connection error: {0}")]
    Connection(String),
    #[error("protocol error: {0}")]
    Protocol(String),
    #[error("stream closed cleanly")]
    StreamClosed,
}

/// Configuration for the daemon's mTLS QUIC endpoint.
#[derive(Debug, Clone)]
pub struct ServerTransportConfig {
    pub listen_addr: SocketAddr,
    pub cert_dir: PathBuf,
    pub extra_sans: Vec<String>,
}

impl ServerTransportConfig {
    pub fn default_config() -> Self {
        let cert_dir = std::env::var("HOME")
            .map(|h| PathBuf::from(h).join(".config/maxgus-mirror"))
            .unwrap_or_else(|_| PathBuf::from(".config/maxgus-mirror"));

        Self {
            listen_addr: SocketAddr::from(([0, 0, 0, 0], DEFAULT_LISTEN_PORT)),
            cert_dir,
            extra_sans: Vec::new(),
        }
    }

    /// Builds a `quinn::TransportConfig` tuned for low-latency UDP multiplexed
    /// Control Plane + dedicated Input + Video/Wayland Data Plane streams.
    pub fn quic_transport_config(&self) -> quinn::TransportConfig {
        let mut transport = quinn::TransportConfig::default();
        // Generous 5-minute idle timeout + 10s keep-alive prevents spurious timeouts during
        // multi-hundred-megabyte Wi-Fi file clipboard transfers.
        if let Ok(timeout) = Duration::from_secs(300).try_into() {
            transport.max_idle_timeout(Some(timeout));
        }
        transport.keep_alive_interval(Some(Duration::from_secs(10)));
        // Generous flow-control windows so 60fps H.264/HEVC, LZ4, and chunked file transfers never stall on Wi-Fi/LAN.
        transport.receive_window((64u32 * 1024 * 1024).into());
        transport.stream_receive_window((16u32 * 1024 * 1024).into());
        transport.send_window(32 * 1024 * 1024);
        // BBR congestion control prevents Cubic-style throughput collapse on Wi-Fi/LAN jitter
        // while keeping queuing latency near minimum RTT.
        transport.congestion_controller_factory(std::sync::Arc::new(
            quinn::congestion::BbrConfig::default(),
        ));
        // Strict priority scheduling so Control Plane & Input streams preempt bulk video.
        transport.send_fairness(false);
        transport.initial_mtu(1400);
        transport
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_config_uses_expected_port_and_alpn() {
        let cfg = ServerTransportConfig::default_config();
        assert_eq!(cfg.listen_addr.port(), DEFAULT_LISTEN_PORT);
        assert_eq!(ALPN_PROTOCOL, b"maxgus-mirror/1");
        assert_eq!(ALPN_PAIR_PROTOCOL, b"maxgus-mirror-pair/1");
        let _ = cfg.quic_transport_config();
    }
}
