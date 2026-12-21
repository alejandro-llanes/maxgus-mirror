//! Live QUIC + TLS 1.3 + mTLS server for `maxgus-mirror-daemon`.
//!
//! Serves two ALPN protocols on the same UDP endpoint:
//! - `maxgus-mirror-pair/1`: one-time pairing bootstrap (token + CSR -> CA + client cert)
//! - `maxgus-mirror/1`: strictly mTLS-authenticated multiplexed connection:
//!   - Stream 0 (first bi stream): Control Plane (`Hello`, `ListApps`, `GetAppIcon`, `LaunchApp`, `KillApp`)
//!   - Streams 1..N (subsequent bi streams): Data Plane per launched Wayland app session

use std::sync::Arc;

use maxgus_discovery::policy::ExportPolicy;
use maxgus_discovery::{default_application_dirs, discover_apps_in, resolve_icon};
use maxgus_protocol::data_plane::{DataClipboardUpdate, DataError, DataMessage, SessionReady};
use maxgus_protocol::{
    AppCatalog, AppIcon, ControlEnvelope, ControlMessage, ErrorPayload, FRAME_HEADER_LEN,
    HeartbeatAck, HelloAck, KillAppResponse, LaunchAppResponse, MAX_FRAME_SIZE, PROTOCOL_VERSION,
    PairMessage, PairResponse, decode_cbor_frame, encode_cbor_frame,
};
use maxgus_wayland::audio::{
    PipeWireAudioBridge, SharedAudioRouting, is_pipewire_audio_available, new_shared_audio_routing,
};
use maxgus_wayland::camera::{
    CameraBridge, CameraBridgeConfig, CameraBridgeStatus, is_pipewire_camera_available,
    is_v4l2_camera_available,
};
use maxgus_wayland::session::{GlobalSessionRegistry, SessionManager};
use maxgus_wayland::video::{
    H264EncoderKind, HevcEncoderKind, detect_best_h264_encoder, detect_best_hevc_encoder,
};
use quinn::crypto::rustls::QuicServerConfig;
use rustls::RootCertStore;
use rustls::server::WebPkiClientVerifier;
use rustls_pki_types::CertificateDer;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::sync::{mpsc, watch};
use tracing::{info, warn};

use crate::admin::{AdminHub, spawn_admin_server};
use crate::certs::HostPki;
use crate::fs_share::{ActiveFsMounts, is_fuse_available, run_dedicated_fs_connection};
use crate::pairing::consume_pairing_token;
use crate::{
    ALPN_AUDIO_PROTOCOL, ALPN_CAMERA_PROTOCOL, ALPN_FS_PROTOCOL, ALPN_INPUT_PROTOCOL,
    ALPN_PAIR_PROTOCOL, ALPN_PROTOCOL, ServerTransportConfig, TransportError,
};

const AUDIO_MSG_CONFIG: u8 = 0x01;
const AUDIO_MSG_OUTPUT_PCM: u8 = 0x02;
const AUDIO_MSG_INPUT_PCM: u8 = 0x03;
const AUDIO_MSG_STATUS: u8 = 0x04;

const CAMERA_MSG_CONFIG: u8 = 0x01;
const CAMERA_MSG_JPEG_FRAME: u8 = 0x02;
const CAMERA_MSG_STATUS: u8 = 0x03;

const DAEMON_VERSION: &str = env!("CARGO_PKG_VERSION");

/// Running QUIC server handle.
pub struct RunningServer {
    pub endpoint: quinn::Endpoint,
    pub pki: Arc<HostPki>,
}

impl RunningServer {
    /// Binds a QUIC + TLS 1.3 server with optional-for-pairing / required-for-control mTLS.
    pub fn bind(config: &ServerTransportConfig) -> Result<Self, TransportError> {
        let pki = Arc::new(HostPki::load_or_init(&config.cert_dir, &config.extra_sans)?);

        let mut root_store = RootCertStore::empty();
        root_store
            .add(pki.ca_cert_der.clone())
            .map_err(|e| TransportError::Pki(format!("add CA to root store: {e}")))?;

        #[allow(deprecated)]
        let crypto_provider = Arc::new(rustls::crypto::ring::default_provider());

        let client_verifier = WebPkiClientVerifier::builder_with_provider(
            Arc::new(root_store),
            Arc::clone(&crypto_provider),
        )
        .allow_unauthenticated()
        .build()
        .map_err(|e| TransportError::Config(format!("client verifier: {e}")))?;

        let mut tls_config = rustls::ServerConfig::builder_with_provider(crypto_provider)
            .with_protocol_versions(&[&rustls::version::TLS13])
            .map_err(|e| TransportError::Config(format!("TLS 1.3 version config: {e}")))?
            .with_client_cert_verifier(client_verifier)
            .with_single_cert(
                vec![pki.server_cert_der.clone(), pki.ca_cert_der.clone()],
                pki.clone_server_key(),
            )
            .map_err(|e| TransportError::Config(format!("server cert config: {e}")))?;

        tls_config.alpn_protocols = vec![
            ALPN_PROTOCOL.to_vec(),
            ALPN_INPUT_PROTOCOL.to_vec(),
            ALPN_AUDIO_PROTOCOL.to_vec(),
            ALPN_CAMERA_PROTOCOL.to_vec(),
            ALPN_FS_PROTOCOL.to_vec(),
            ALPN_PAIR_PROTOCOL.to_vec(),
        ];

        let quic_crypto = QuicServerConfig::try_from(tls_config)
            .map_err(|e| TransportError::Config(format!("QUIC TLS config: {e}")))?;

        let mut server_config = quinn::ServerConfig::with_crypto(Arc::new(quic_crypto));
        server_config.transport_config(Arc::new(config.quic_transport_config()));

        let endpoint = quinn::Endpoint::server(server_config, config.listen_addr)
            .map_err(|e| TransportError::Config(format!("bind {}: {e}", config.listen_addr)))?;

        Ok(Self { endpoint, pki })
    }

    /// Runs the accept loop until `shutdown` receives `true`.
    pub async fn run(self, mut shutdown: watch::Receiver<bool>) -> Result<(), TransportError> {
        let local_addr = self
            .endpoint
            .local_addr()
            .map_err(|e| TransportError::Config(e.to_string()))?;
        info!(
            %local_addr,
            hostname = %self.pki.hostname,
            ca_sha256 = %self.pki.ca_fingerprint_sha256(),
            server_sha256 = %self.pki.server_fingerprint_sha256(),
            "QUIC + TLS 1.3 + mTLS daemon listening"
        );

        let global_sessions = Arc::new(GlobalSessionRegistry::new());
        let audio_routing = new_shared_audio_routing();
        let active_fs_mounts = Arc::new(ActiveFsMounts::new());
        let admin = AdminHub::new(&self.pki);
        spawn_admin_server(Arc::clone(&admin));

        loop {
            tokio::select! {
                _ = shutdown.changed() => {
                    if *shutdown.borrow() {
                        info!("shutting down QUIC listener");
                        self.endpoint.close(0u32.into(), b"shutdown");
                        break;
                    }
                }
                incoming = self.endpoint.accept() => {
                    let Some(incoming) = incoming else {
                        break;
                    };
                    let pki = Arc::clone(&self.pki);
                    let reg = Arc::clone(&global_sessions);
                    let audio = Arc::clone(&audio_routing);
                    let fs_mounts = Arc::clone(&active_fs_mounts);
                    let hub = Arc::clone(&admin);
                    tokio::spawn(async move {
                        if let Err(err) = handle_incoming(incoming, pki, reg, audio, fs_mounts, hub).await {
                            warn!(%err, "connection ended with error");
                        }
                    });
                }
            }
        }

        self.endpoint.wait_idle().await;
        Ok(())
    }
}

async fn handle_incoming(
    incoming: quinn::Incoming,
    pki: Arc<HostPki>,
    global_sessions: Arc<GlobalSessionRegistry>,
    audio_routing: SharedAudioRouting,
    active_fs_mounts: Arc<ActiveFsMounts>,
    admin: Arc<AdminHub>,
) -> Result<(), TransportError> {
    let remote = incoming.remote_address();
    let conn = incoming
        .await
        .map_err(|e| TransportError::Connection(format!("handshake failed from {remote}: {e}")))?;

    let alpn = conn
        .handshake_data()
        .and_then(|data| data.downcast::<quinn::crypto::rustls::HandshakeData>().ok())
        .and_then(|hs| hs.protocol);

    let require_mtls = |c: &quinn::Connection| -> bool {
        let verified = c
            .peer_identity()
            .and_then(|id| id.downcast::<Vec<CertificateDer<'static>>>().ok())
            .is_some_and(|chain| !chain.is_empty());
        if !verified {
            warn!(%remote, "rejecting unauthenticated mTLS connection");
            c.close(401u32.into(), b"mTLS client certificate required");
        }
        verified
    };

    match alpn.as_deref() {
        Some(ALPN_PAIR_PROTOCOL) => {
            info!(%remote, "accepted pairing connection");
            handle_pairing_connection(conn, remote.to_string(), pki, admin).await
        }
        Some(ALPN_PROTOCOL) => {
            if !require_mtls(&conn) {
                return Ok(());
            }
            info!(%remote, "accepted mTLS-authenticated control/video connection");
            handle_authenticated_connection(conn, pki, global_sessions, audio_routing, admin).await
        }
        Some(ALPN_INPUT_PROTOCOL) => {
            if !require_mtls(&conn) {
                return Ok(());
            }
            info!(%remote, "accepted dedicated mTLS input QUIC/UDP connection");
            handle_dedicated_input_connection(conn, global_sessions).await
        }
        Some(ALPN_AUDIO_PROTOCOL) => {
            if !require_mtls(&conn) {
                return Ok(());
            }
            info!(%remote, "accepted dedicated mTLS audio QUIC/UDP connection");
            handle_dedicated_audio_connection(conn, audio_routing).await
        }
        Some(ALPN_CAMERA_PROTOCOL) => {
            if !require_mtls(&conn) {
                return Ok(());
            }
            info!(%remote, "accepted dedicated mTLS camera QUIC/UDP connection");
            handle_dedicated_camera_connection(conn).await
        }
        Some(ALPN_FS_PROTOCOL) => {
            if !require_mtls(&conn) {
                return Ok(());
            }
            info!(%remote, "accepted dedicated mTLS shared-folder QUIC/UDP connection");
            handle_dedicated_fs_connection(conn, active_fs_mounts).await
        }
        other => {
            warn!(%remote, ?other, "rejecting connection with unsupported ALPN");
            conn.close(400u32.into(), b"unsupported ALPN");
            Ok(())
        }
    }
}

async fn handle_pairing_connection(
    conn: quinn::Connection,
    remote_addr: String,
    pki: Arc<HostPki>,
    admin: Arc<AdminHub>,
) -> Result<(), TransportError> {
    let (mut send, mut recv) = conn
        .accept_bi()
        .await
        .map_err(|e| TransportError::Connection(format!("accept pairing stream: {e}")))?;

    let request: PairMessage = read_framed(&mut recv).await?;
    let response = match request {
        PairMessage::PairRequest(req) => {
            let trimmed_token = req.token.trim();
            let auth_result = if trimmed_token.is_empty()
                || trimmed_token.eq_ignore_ascii_case("APPROVE")
                || trimmed_token.eq_ignore_ascii_case("TRAY")
            {
                let csr_fp = format_sha256_colon(&req.csr_der);
                info!(client = %req.client_name, %remote_addr, "requesting interactive tray pairing approval");
                match admin
                    .request_interactive_pairing(
                        req.client_name.clone(),
                        remote_addr,
                        csr_fp,
                        std::time::Duration::from_secs(60),
                    )
                    .await
                {
                    Ok(true) => Ok(()),
                    Ok(false) => Err("Pairing request denied by user on Linux host".to_string()),
                    Err(msg) => Err(msg),
                }
            } else {
                consume_pairing_token(&pki.cert_dir, trimmed_token).map_err(|e| e.to_string())
            };

            match auth_result {
                Ok(()) => match pki.sign_client_csr(&req.csr_der, &req.client_name) {
                    Ok(client_cert_der) => {
                        info!(client = %req.client_name, "paired new macOS client via CSR");
                        PairMessage::PairResponse(PairResponse {
                            ca_cert_der: pki.ca_cert_der.as_ref().to_vec(),
                            client_cert_der,
                            hostname: pki.hostname.clone(),
                            daemon_version: DAEMON_VERSION.to_string(),
                        })
                    }
                    Err(err) => PairMessage::PairError(ErrorPayload {
                        code: "invalid_csr".to_string(),
                        message: err.to_string(),
                    }),
                },
                Err(msg) => PairMessage::PairError(ErrorPayload {
                    code: "pairing_rejected".to_string(),
                    message: msg,
                }),
            }
        }
        _ => PairMessage::PairError(ErrorPayload {
            code: "invalid_request".to_string(),
            message: "expected pair_request".to_string(),
        }),
    };

    write_framed(&mut send, &response).await?;
    let _ = send.finish();
    let _ = tokio::time::timeout(std::time::Duration::from_secs(2), conn.closed()).await;
    Ok(())
}

fn format_sha256_colon(data: &[u8]) -> String {
    let digest = Sha256::digest(data);
    digest
        .iter()
        .map(|b| format!("{b:02X}"))
        .collect::<Vec<_>>()
        .join(":")
}

async fn handle_authenticated_connection(
    conn: quinn::Connection,
    pki: Arc<HostPki>,
    global_sessions: Arc<GlobalSessionRegistry>,
    audio_routing: SharedAudioRouting,
    admin: Arc<AdminHub>,
) -> Result<(), TransportError> {
    admin.inc_clients();
    let sessions = Arc::new(SessionManager::with_shared_state(
        global_sessions,
        audio_routing,
    ));

    // Accept bidirectional QUIC streams concurrently and dispatch each by its
    // first CBOR frame (ControlEnvelope vs DataMessage), eliminating any stream
    // ordering assumption between Network.framework and quinn.
    while let Ok((send, recv)) = conn.accept_bi().await {
        let stream_pki = Arc::clone(&pki);
        let stream_sessions = Arc::clone(&sessions);
        let stream_admin = Arc::clone(&admin);
        tokio::spawn(async move {
            if let Err(err) = dispatch_authenticated_stream(
                send,
                recv,
                stream_pki,
                stream_sessions,
                stream_admin,
            )
            .await
            {
                warn!(%err, "authenticated QUIC stream ended with error");
            }
        });
    }

    info!("QUIC connection closed");
    admin.dec_clients();
    // Ensure every transient systemd --user app scope is cleaned up on disconnect.
    sessions.kill_all().await;
    Ok(())
}

/// Handles a dedicated separate QUIC/UDP connection (`maxgus-mirror-input/1`) solely for
/// mouse/keyboard/focus events so input has its own UDP socket and congestion window.
async fn handle_dedicated_input_connection(
    conn: quinn::Connection,
    global_sessions: Arc<GlobalSessionRegistry>,
) -> Result<(), TransportError> {
    while let Ok((mut send, mut recv)) = conn.accept_bi().await {
        let reg = Arc::clone(&global_sessions);
        tokio::spawn(async move {
            let _ = send.set_priority(10);
            let first: DataMessage = match read_framed(&mut recv).await {
                Ok(msg) => msg,
                Err(_) => return,
            };
            let session_id = match first {
                DataMessage::AttachInput(attach) | DataMessage::AttachSession(attach) => {
                    attach.session_id
                }
                _ => return,
            };
            let Some(session) = reg.get(&session_id).await else {
                let _ = write_framed(
                    &mut send,
                    &DataMessage::DataError(DataError {
                        code: "unknown_session".to_string(),
                        message: format!("no active session '{session_id}'"),
                    }),
                )
                .await;
                return;
            };
            if write_framed(
                &mut send,
                &DataMessage::SessionReady(SessionReady {
                    session_id: session_id.clone(),
                }),
            )
            .await
            .is_err()
            {
                return;
            }
            info!(%session_id, "attached dedicated QUIC/UDP input connection stream");
            let incoming_tx = session.incoming_tx.clone();
            loop {
                match read_framed::<DataMessage>(&mut recv).await {
                    Ok(msg) => {
                        if incoming_tx.send(msg).await.is_err() {
                            break;
                        }
                    }
                    Err(TransportError::StreamClosed) => break,
                    Err(err) => {
                        warn!(%err, %session_id, "dedicated input connection recv ended");
                        break;
                    }
                }
            }
            info!(%session_id, "dedicated QUIC/UDP input connection stream detached");
        });
    }
    info!("dedicated input QUIC/UDP connection closed");
    Ok(())
}

/// Handles a dedicated separate QUIC/UDP connection (`maxgus-mirror-audio/1`) bridging
/// PipeWire virtual speakers & microphone with macOS CoreAudio devices.
async fn handle_dedicated_audio_connection(
    conn: quinn::Connection,
    audio_routing: SharedAudioRouting,
) -> Result<(), TransportError> {
    let (mut send, mut recv) = conn
        .accept_bi()
        .await
        .map_err(|e| TransportError::Connection(format!("accept audio stream: {e}")))?;
    let _ = send.set_priority(10);

    let (kind, payload) = read_audio_packet(&mut recv).await?;
    if kind != AUDIO_MSG_CONFIG || payload.is_empty() {
        return Err(TransportError::Protocol(
            "expected audio config packet (0x01) as first audio frame".to_string(),
        ));
    }
    let enable_output = (payload[0] & 0x01) != 0;
    let enable_input = (payload[0] & 0x02) != 0;

    let (out_pcm_tx, mut out_pcm_rx) = mpsc::channel::<Vec<u8>>(8);
    let bridge = Arc::new(
        PipeWireAudioBridge::start(enable_output, enable_input, out_pcm_tx, audio_routing)
            .map_err(|e| TransportError::Connection(format!("start PipeWire audio bridge: {e}")))?,
    );

    let status_json = format!(
        "{{\"output_sink\":{},\"input_source\":{}}}",
        bridge
            .output_sink
            .as_deref()
            .map(|s| format!("\"{s}\""))
            .unwrap_or_else(|| "null".to_string()),
        bridge
            .input_source
            .as_deref()
            .map(|s| format!("\"{s}\""))
            .unwrap_or_else(|| "null".to_string()),
    );
    write_audio_packet(&mut send, AUDIO_MSG_STATUS, status_json.as_bytes()).await?;

    let send_task = tokio::spawn(async move {
        while let Some(pcm) = out_pcm_rx.recv().await {
            if write_audio_packet(&mut send, AUDIO_MSG_OUTPUT_PCM, &pcm)
                .await
                .is_err()
            {
                break;
            }
        }
        let _ = send.finish();
    });

    let bridge_in = Arc::clone(&bridge);
    let recv_task = tokio::spawn(async move {
        loop {
            match read_audio_packet(&mut recv).await {
                Ok((AUDIO_MSG_INPUT_PCM, pcm)) => {
                    bridge_in.push_mic_pcm(pcm);
                }
                Ok(_) => {}
                Err(TransportError::StreamClosed) => break,
                Err(_) => break,
            }
        }
    });

    tokio::select! {
        _ = send_task => {},
        _ = recv_task => {},
    }

    drop(bridge);
    info!("dedicated audio QUIC/UDP connection closed");
    Ok(())
}

/// Handles a dedicated mTLS QUIC/UDP connection (`maxgus-mirror-camera/1`) streaming MJPEG frames
/// from macOS `AVFoundation` into a Linux PipeWire virtual camera (`Video/Source`, default)
/// and/or `v4l2loopback` (`/dev/video*`) device.
async fn handle_dedicated_camera_connection(conn: quinn::Connection) -> Result<(), TransportError> {
    let (mut send, mut recv) = match conn.accept_bi().await {
        Ok(streams) => streams,
        Err(quinn::ConnectionError::ApplicationClosed(_)) => return Ok(()),
        Err(err) => {
            return Err(TransportError::Connection(format!(
                "camera stream accept: {err}"
            )));
        }
    };
    let _ = send.set_priority(4);

    let (kind, payload) = read_camera_packet(&mut recv).await?;
    let cfg: CameraBridgeConfig = if kind == CAMERA_MSG_CONFIG && !payload.is_empty() {
        serde_json::from_slice(&payload).unwrap_or_default()
    } else {
        CameraBridgeConfig::default()
    };

    let bridge = match CameraBridge::start(&cfg) {
        Ok(b) => b,
        Err(msg) => {
            let err_status = CameraBridgeStatus {
                active: false,
                backend: cfg.backend.as_str().to_string(),
                device: String::new(),
                message: msg,
            };
            if let Ok(json) = serde_json::to_vec(&err_status) {
                let _ = write_audio_packet(&mut send, CAMERA_MSG_STATUS, &json).await;
            }
            let _ = send.finish();
            return Ok(());
        }
    };

    if let Ok(json) = serde_json::to_vec(bridge.status()) {
        let _ = write_audio_packet(&mut send, CAMERA_MSG_STATUS, &json).await;
    }

    loop {
        match read_camera_packet(&mut recv).await {
            Ok((CAMERA_MSG_JPEG_FRAME, jpeg)) => {
                bridge.push_jpeg_frame(jpeg);
            }
            Ok(_) => {}
            Err(TransportError::StreamClosed) => break,
            Err(_) => break,
        }
    }

    drop(bridge);
    let _ = send.finish();
    info!("dedicated camera QUIC/UDP connection closed");
    Ok(())
}

/// Handles a dedicated mTLS QUIC/UDP connection (`maxgus-mirror-fs/1`) mounting
/// selected macOS local folders on Linux via unprivileged FUSE3 (`~/MacShared`).
async fn handle_dedicated_fs_connection(
    conn: quinn::Connection,
    active_fs_mounts: Arc<ActiveFsMounts>,
) -> Result<(), TransportError> {
    let (send, mut recv) = match conn.accept_bi().await {
        Ok(streams) => streams,
        Err(quinn::ConnectionError::ApplicationClosed(_)) => return Ok(()),
        Err(err) => {
            return Err(TransportError::Connection(format!("fs stream accept: {err}")));
        }
    };

    let config: maxgus_protocol::fs_plane::FsMountConfig = read_framed(&mut recv).await?;
    run_dedicated_fs_connection(conn, send, recv, config, active_fs_mounts).await
}

async fn read_camera_packet(recv: &mut quinn::RecvStream) -> Result<(u8, Vec<u8>), TransportError> {
    let mut hdr = [0u8; 5];
    match recv.read_exact(&mut hdr).await {
        Ok(()) => {}
        Err(quinn::ReadExactError::FinishedEarly(0)) => return Err(TransportError::StreamClosed),
        Err(err) => return Err(TransportError::Connection(format!("camera header: {err}"))),
    }
    let kind = hdr[0];
    let len = u32::from_be_bytes([hdr[1], hdr[2], hdr[3], hdr[4]]) as usize;
    if len > 4 * 1024 * 1024 {
        return Err(TransportError::Protocol(format!(
            "camera frame too large: {len}"
        )));
    }
    let mut payload = vec![0u8; len];
    if len > 0 {
        recv.read_exact(&mut payload)
            .await
            .map_err(|e| TransportError::Connection(format!("camera body: {e}")))?;
    }
    Ok((kind, payload))
}

async fn read_audio_packet(recv: &mut quinn::RecvStream) -> Result<(u8, Vec<u8>), TransportError> {
    let mut hdr = [0u8; 5];
    match recv.read_exact(&mut hdr).await {
        Ok(()) => {}
        Err(quinn::ReadExactError::FinishedEarly(0)) => return Err(TransportError::StreamClosed),
        Err(err) => return Err(TransportError::Connection(format!("audio header: {err}"))),
    }
    let kind = hdr[0];
    let len = u32::from_be_bytes([hdr[1], hdr[2], hdr[3], hdr[4]]) as usize;
    if len > 256 * 1024 {
        return Err(TransportError::Protocol(format!(
            "audio packet too large: {len}"
        )));
    }
    let mut payload = vec![0u8; len];
    if len > 0 {
        recv.read_exact(&mut payload)
            .await
            .map_err(|e| TransportError::Connection(format!("audio body: {e}")))?;
    }
    Ok((kind, payload))
}

async fn write_audio_packet(
    send: &mut quinn::SendStream,
    kind: u8,
    payload: &[u8],
) -> Result<(), TransportError> {
    let mut hdr = [0u8; 5];
    hdr[0] = kind;
    hdr[1..5].copy_from_slice(&(payload.len() as u32).to_be_bytes());
    send.write_all(&hdr)
        .await
        .map_err(|e| TransportError::Connection(format!("write audio header: {e}")))?;
    if !payload.is_empty() {
        send.write_all(payload)
            .await
            .map_err(|e| TransportError::Connection(format!("write audio body: {e}")))?;
    }
    Ok(())
}

async fn dispatch_authenticated_stream(
    mut send: quinn::SendStream,
    mut recv: quinn::RecvStream,
    pki: Arc<HostPki>,
    sessions: Arc<SessionManager>,
    admin: Arc<AdminHub>,
) -> Result<(), TransportError> {
    let first_frame = match read_raw_frame(&mut recv).await {
        Ok(frame) => frame,
        Err(TransportError::StreamClosed) => return Ok(()),
        Err(err) => return Err(err),
    };

    if let Ok(envelope) = decode_cbor_frame::<ControlEnvelope>(&first_frame) {
        let _ = send.set_priority(10);
        let reply_msg = dispatch_control_message(&pki, &sessions, &admin, envelope.message).await;
        let reply = ControlEnvelope::new(envelope.request_id, reply_msg);
        write_framed(&mut send, &reply).await?;
        return run_control_plane_stream(send, recv, pki, sessions, admin).await;
    }

    let first_data: DataMessage =
        decode_cbor_frame(&first_frame).map_err(|e| TransportError::Protocol(e.to_string()))?;
    run_data_plane_stream(send, recv, first_data, sessions).await
}

async fn run_control_plane_stream(
    mut send: quinn::SendStream,
    mut recv: quinn::RecvStream,
    pki: Arc<HostPki>,
    sessions: Arc<SessionManager>,
    admin: Arc<AdminHub>,
) -> Result<(), TransportError> {
    loop {
        let envelope: ControlEnvelope = match read_framed(&mut recv).await {
            Ok(env) => env,
            Err(TransportError::StreamClosed) => {
                info!("control stream closed by client");
                break;
            }
            Err(err) => return Err(err),
        };

        let reply_msg = dispatch_control_message(&pki, &sessions, &admin, envelope.message).await;
        let reply = ControlEnvelope::new(envelope.request_id, reply_msg);
        write_framed(&mut send, &reply).await?;
    }

    Ok(())
}

async fn run_data_plane_stream(
    mut send: quinn::SendStream,
    mut recv: quinn::RecvStream,
    first: DataMessage,
    sessions: Arc<SessionManager>,
) -> Result<(), TransportError> {
    let (session_id, is_input_only) = match first {
        DataMessage::AttachSession(attach) => (attach.session_id, false),
        DataMessage::AttachInput(attach) => (attach.session_id, true),
        other => {
            let _ = write_framed(
                &mut send,
                &DataMessage::DataError(DataError {
                    code: "expected_attach".to_string(),
                    message: format!(
                        "expected attach_session or attach_input as first frame, got {other:?}"
                    ),
                }),
            )
            .await;
            return Ok(());
        }
    };

    let Some(session) = sessions.get(&session_id).await else {
        let _ = write_framed(
            &mut send,
            &DataMessage::DataError(DataError {
                code: "unknown_session".to_string(),
                message: format!("no active session '{session_id}'"),
            }),
        )
        .await;
        return Ok(());
    };

    if is_input_only {
        let _ = send.set_priority(10);
        info!(%session_id, "attached dedicated high-priority QUIC input stream");
        write_framed(
            &mut send,
            &DataMessage::SessionReady(SessionReady {
                session_id: session_id.clone(),
            }),
        )
        .await?;

        let incoming_tx = session.incoming_tx.clone();
        loop {
            match read_framed::<DataMessage>(&mut recv).await {
                Ok(msg) => {
                    if incoming_tx.send(msg).await.is_err() {
                        break;
                    }
                }
                Err(TransportError::StreamClosed) => break,
                Err(err) => {
                    warn!(%err, %session_id, "dedicated input stream recv ended");
                    break;
                }
            }
        }
        info!(%session_id, "dedicated QUIC input stream detached");
        return Ok(());
    }

    let _ = send.set_priority(0);
    let Some(mut outgoing_ctrl_rx) = session.outgoing_ctrl_rx.lock().await.take() else {
        let _ = write_framed(
            &mut send,
            &DataMessage::DataError(DataError {
                code: "already_attached".to_string(),
                message: format!("session '{session_id}' is already attached to a data stream"),
            }),
        )
        .await;
        return Ok(());
    };
    let Some(mut outgoing_frames_rx) = session.outgoing_frames_rx.lock().await.take() else {
        return Ok(());
    };

    info!(%session_id, "attached multiplexed QUIC Data Plane stream");
    write_framed(
        &mut send,
        &DataMessage::SessionReady(SessionReady {
            session_id: session_id.clone(),
        }),
    )
    .await?;

    let incoming_tx = session.incoming_tx.clone();
    let sessions_for_out = Arc::clone(&sessions);
    let sid_for_out = session_id.clone();

    let send_task = tokio::spawn(async move {
        let mut closed_surfaces = std::collections::HashSet::<u32>::new();
        loop {
            let next_msg = tokio::select! {
                biased;
                ctrl = outgoing_ctrl_rx.recv() => ctrl,
                frame = outgoing_frames_rx.recv() => frame,
            };
            let Some(msg) = next_msg else {
                break;
            };
            match &msg {
                DataMessage::WindowOpened(w) => {
                    closed_surfaces.remove(&w.surface_id);
                }
                DataMessage::PopupOpened(p) => {
                    closed_surfaces.remove(&p.surface_id);
                }
                DataMessage::WindowClosed(c) => {
                    closed_surfaces.insert(c.surface_id);
                }
                DataMessage::FrameUpdate(f) if closed_surfaces.contains(&f.surface_id) => {
                    // Drop stale queued frames overtaken by `WindowClosed` so macOS never
                    // resurrects a closed dialog as a black phantom window.
                    continue;
                }
                DataMessage::VideoFrame(v) if closed_surfaces.contains(&v.surface_id) => {
                    continue;
                }
                DataMessage::ClipboardUpdate(cb) => {
                    if cb.mime_type == maxgus_wayland::clipboard::MIME_MAXGUS_STAGED_URIS {
                        // Internal Linux-to-Linux file URIs: share with other Linux sessions only.
                        sessions_for_out
                            .update_clipboard(cb.clone(), Some(&sid_for_out))
                            .await;
                        continue;
                    }
                    if cb.mime_type != maxgus_wayland::clipboard::MIME_MAXGUS_FILES_CHUNK
                        && cb.mime_type != maxgus_wayland::clipboard::MIME_MAXGUS_FILES
                    {
                        // Propagate Linux app copy to all other active Linux sessions too.
                        sessions_for_out
                            .update_clipboard(cb.clone(), Some(&sid_for_out))
                            .await;
                    }
                }
                _ => {}
            }
            let is_exit = matches!(msg, DataMessage::SessionExited(_));
            match write_framed(&mut send, &msg).await {
                Ok(()) => {}
                Err(TransportError::Protocol(err)) => {
                    warn!(%err, session_id = %sid_for_out, "skipping oversized outgoing data plane frame");
                    continue;
                }
                Err(_) => break,
            }
            if is_exit {
                break;
            }
        }
        let _ = send.finish();
    });

    let recv_task = tokio::spawn(async move {
        loop {
            match read_framed::<DataMessage>(&mut recv).await {
                Ok(msg) => {
                    if incoming_tx.send(msg).await.is_err() {
                        break;
                    }
                }
                Err(TransportError::StreamClosed) => break,
                Err(err) => {
                    warn!(%err, "data plane recv ended");
                    break;
                }
            }
        }
    });

    tokio::select! {
        _ = send_task => {},
        _ = recv_task => {},
    }

    info!(%session_id, "data plane stream detached");
    Ok(())
}

async fn dispatch_control_message(
    pki: &HostPki,
    sessions: &SessionManager,
    admin: &AdminHub,
    message: ControlMessage,
) -> ControlMessage {
    match message {
        ControlMessage::Hello(hello) => {
            info!(
                client = %hello.client_name,
                version = %hello.client_version,
                "control plane hello"
            );
            let h264_encoder = detect_best_h264_encoder();
            let hevc_encoder = detect_best_hevc_encoder();
            let mut caps = vec![
                format!("protocol-v{PROTOCOL_VERSION}"),
                "discovery".to_string(),
                "icons".to_string(),
                "heartbeat".to_string(),
                "wl_shm_lz4".to_string(),
                "systemd_scopes".to_string(),
                "clipboard".to_string(),
                "dedicated_input_stream".to_string(),
                "dedicated_input_connection".to_string(),
                "interactive_pairing".to_string(),
            ];
            if is_pipewire_audio_available() {
                caps.push("audio_pipewire".to_string());
            }
            if is_pipewire_camera_available() {
                caps.push("camera_pipewire".to_string());
            }
            if is_v4l2_camera_available() {
                caps.push("camera_v4l2".to_string());
            }
            if is_fuse_available() {
                caps.push("fs_fuse".to_string());
            }
            if h264_encoder != H264EncoderKind::Unavailable {
                caps.push("video_h264".to_string());
                caps.push(format!("encoder:{}", h264_encoder.as_str()));
            }
            if hevc_encoder != HevcEncoderKind::Unavailable {
                caps.push("video_hevc".to_string());
                caps.push(format!("hevc_encoder:{}", hevc_encoder.as_str()));
            }
            ControlMessage::HelloAck(HelloAck {
                daemon_version: DAEMON_VERSION.to_string(),
                hostname: pki.hostname.clone(),
                capabilities: caps,
            })
        }
        ControlMessage::Heartbeat(hb) => ControlMessage::HeartbeatAck(HeartbeatAck {
            timestamp_ms: hb.timestamp_ms,
        }),
        ControlMessage::ListApps(req) => {
            let dirs = default_application_dirs();
            let discovered = discover_apps_in(&dirs, req.include_hidden);
            let policy = ExportPolicy::load(&pki.cert_dir);
            let apps = discovered
                .into_iter()
                .filter(|d| policy.allows_app(&d.entry))
                .map(|d| d.entry)
                .collect();
            ControlMessage::AppCatalog(AppCatalog { apps })
        }
        ControlMessage::GetAppIcon(req) => {
            let dirs = default_application_dirs();
            let discovered = discover_apps_in(&dirs, true);
            let found = discovered.into_iter().find(|d| d.entry.id == req.app_id);
            match found.and_then(|app| {
                app.entry
                    .icon_name
                    .as_deref()
                    .and_then(|name| resolve_icon(name, req.preferred_size))
            }) {
                Some(icon) => ControlMessage::AppIcon(AppIcon {
                    app_id: req.app_id,
                    mime_type: icon.mime_type,
                    data: icon.data,
                }),
                None => ControlMessage::Error(ErrorPayload {
                    code: "not_found".to_string(),
                    message: format!("no icon found for app '{}'", req.app_id),
                }),
            }
        }
        ControlMessage::LaunchApp(req) => {
            if admin.is_paused() {
                return ControlMessage::Error(ErrorPayload {
                    code: "service_paused".to_string(),
                    message: "Maxgus-mirror is currently paused on the Linux host.".to_string(),
                });
            }
            let dirs = default_application_dirs();
            let discovered = discover_apps_in(&dirs, true);
            let Some(app) = discovered.into_iter().find(|d| d.entry.id == req.app_id) else {
                return ControlMessage::Error(ErrorPayload {
                    code: "not_found".to_string(),
                    message: format!("application '{}' not found in XDG catalog", req.app_id),
                });
            };
            let policy = ExportPolicy::load(&pki.cert_dir);
            if !policy.allows_app(&app.entry) {
                return ControlMessage::Error(ErrorPayload {
                    code: "app_not_exported".to_string(),
                    message: format!("application '{}' is disabled in Linux export policy", req.app_id),
                });
            }

            match sessions
                .launch_app(&req.app_id, &app.exec_argv, &req.args, req.scale_factor)
                .await
            {
                Ok(session) => {
                    admin.inc_sessions();
                    ControlMessage::LaunchAppResponse(LaunchAppResponse {
                        session_id: session.session_id.clone(),
                        stream_id: session.stream_id,
                        wayland_display: session.wayland_display.clone(),
                    })
                }
                Err(err) => ControlMessage::Error(ErrorPayload {
                    code: "launch_failed".to_string(),
                    message: format!("failed to launch '{}': {err}", req.app_id),
                }),
            }
        }
        ControlMessage::KillApp(req) => {
            let terminated = sessions.kill_session(&req.session_id).await;
            if terminated {
                admin.dec_sessions();
            }
            ControlMessage::KillAppResponse(KillAppResponse {
                session_id: req.session_id,
                terminated,
            })
        }
        ControlMessage::ClipboardUpdate(cb) => {
            if cb.mime_type == maxgus_wayland::clipboard::MIME_MAXGUS_FILES_CHUNK {
                tracing::debug!(bytes = cb.data.len(), "receiving macOS clipboard file chunk");
            } else {
                info!(mime = %cb.mime_type, bytes = cb.data.len(), "syncing macOS clipboard to Linux sessions");
            }
            sessions
                .update_clipboard(
                    DataClipboardUpdate {
                        mime_type: cb.mime_type,
                        data: cb.data,
                    },
                    None,
                )
                .await;
            ControlMessage::HeartbeatAck(HeartbeatAck { timestamp_ms: 0 })
        }
        other => ControlMessage::Error(ErrorPayload {
            code: "unexpected_message".to_string(),
            message: format!("daemon does not accept request variant: {other:?}"),
        }),
    }
}

async fn read_raw_frame(recv: &mut quinn::RecvStream) -> Result<Vec<u8>, TransportError> {
    let mut header = [0u8; FRAME_HEADER_LEN];
    match recv.read_exact(&mut header).await {
        Ok(()) => {}
        Err(quinn::ReadExactError::FinishedEarly(0)) => return Err(TransportError::StreamClosed),
        Err(err) => return Err(TransportError::Connection(format!("read frame header: {err}"))),
    }

    let payload_len = u32::from_be_bytes(header) as usize;
    if payload_len > MAX_FRAME_SIZE {
        return Err(TransportError::Protocol(format!(
            "frame size {payload_len} exceeds max {MAX_FRAME_SIZE}"
        )));
    }

    let mut frame = vec![0u8; FRAME_HEADER_LEN + payload_len];
    frame[..FRAME_HEADER_LEN].copy_from_slice(&header);
    recv.read_exact(&mut frame[FRAME_HEADER_LEN..])
        .await
        .map_err(|e| TransportError::Connection(format!("read frame body: {e}")))?;

    Ok(frame)
}

async fn read_framed<T: for<'de> Deserialize<'de>>(
    recv: &mut quinn::RecvStream,
) -> Result<T, TransportError> {
    let frame = read_raw_frame(recv).await?;
    decode_cbor_frame(&frame).map_err(|e| TransportError::Protocol(e.to_string()))
}

async fn write_framed<T: Serialize>(
    send: &mut quinn::SendStream,
    value: &T,
) -> Result<(), TransportError> {
    let frame = encode_cbor_frame(value).map_err(|e| TransportError::Protocol(e.to_string()))?;
    send.write_all(&frame)
        .await
        .map_err(|e| TransportError::Connection(format!("write frame: {e}")))?;
    Ok(())
}
