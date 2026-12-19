//! Local Unix-socket Admin IPC (`$XDG_RUNTIME_DIR/maxgus-mirror-admin.sock`) connecting
//! `maxgus-mirror-daemon` to the Linux desktop system tray (`maxgus-mirror-tray`).
//!
//! Enables live Pause/Resume, service telemetry, pairing token generation, and
//! interactive Accept/Deny approval of incoming macOS pairing requests.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use maxgus_discovery::policy::ExportPolicy;
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::{Mutex, broadcast, oneshot};
use tracing::{info, warn};
use uuid::Uuid;

use crate::certs::HostPki;
use crate::pairing::create_pairing_token;

pub const ADMIN_SOCKET_NAME: &str = "maxgus-mirror-admin.sock";

pub fn admin_socket_path() -> PathBuf {
    if let Ok(dir) = std::env::var("XDG_RUNTIME_DIR")
        && !dir.is_empty()
    {
        return PathBuf::from(dir).join(ADMIN_SOCKET_NAME);
    }
    std::env::temp_dir().join(ADMIN_SOCKET_NAME)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingPairingInfo {
    pub request_id: String,
    pub client_name: String,
    pub remote_addr: String,
    pub csr_sha256: String,
    pub created_unix_s: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum AdminCommand {
    GetStatus,
    SetPaused { paused: bool },
    ApprovePairing { request_id: String },
    RejectPairing { request_id: String },
    MintToken,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum AdminEvent {
    Status {
        hostname: String,
        paused: bool,
        connected_clients: usize,
        active_sessions: usize,
        pending_pairings: Vec<PendingPairingInfo>,
        server_sha256: String,
    },
    PairingRequested {
        request: PendingPairingInfo,
    },
    PairingResolved {
        request_id: String,
        approved: bool,
    },
    TokenMinted {
        token: String,
        server_sha256: String,
    },
    Error {
        message: String,
    },
}

struct PendingEntry {
    info: PendingPairingInfo,
    responder: oneshot::Sender<bool>,
}

/// Shared runtime admin hub inside `maxgus-mirror-daemon`.
pub struct AdminHub {
    cert_dir: PathBuf,
    hostname: String,
    server_sha256: String,
    paused: AtomicBool,
    connected_clients: AtomicUsize,
    active_sessions: AtomicUsize,
    pending_pairings: Mutex<HashMap<String, PendingEntry>>,
    events_tx: broadcast::Sender<AdminEvent>,
}

impl AdminHub {
    pub fn new(pki: &HostPki) -> Arc<Self> {
        let initial_policy = ExportPolicy::load(&pki.cert_dir);
        let (events_tx, _) = broadcast::channel(64);
        Arc::new(Self {
            cert_dir: pki.cert_dir.clone(),
            hostname: pki.hostname.clone(),
            server_sha256: pki.server_fingerprint_sha256(),
            paused: AtomicBool::new(initial_policy.paused),
            connected_clients: AtomicUsize::new(0),
            active_sessions: AtomicUsize::new(0),
            pending_pairings: Mutex::new(HashMap::new()),
            events_tx,
        })
    }

    pub fn is_paused(&self) -> bool {
        self.paused.load(Ordering::Relaxed)
    }

    pub async fn set_paused(&self, paused: bool) {
        self.paused.store(paused, Ordering::Relaxed);
        let mut policy = ExportPolicy::load(&self.cert_dir);
        policy.paused = paused;
        let _ = policy.save(&self.cert_dir);
        info!(paused, "updated daemon pause state");
        let status = self.snapshot_status().await;
        let _ = self.events_tx.send(status);
    }

    pub fn inc_clients(&self) {
        self.connected_clients.fetch_add(1, Ordering::Relaxed);
    }

    pub fn dec_clients(&self) {
        dec_saturating(&self.connected_clients);
    }

    pub fn inc_sessions(&self) {
        self.active_sessions.fetch_add(1, Ordering::Relaxed);
    }

    pub fn dec_sessions(&self) {
        dec_saturating(&self.active_sessions);
    }

    pub async fn snapshot_status(&self) -> AdminEvent {
        let pending = self
            .pending_pairings
            .lock()
            .await
            .values()
            .map(|e| e.info.clone())
            .collect();
        AdminEvent::Status {
            hostname: self.hostname.clone(),
            paused: self.is_paused(),
            connected_clients: self.connected_clients.load(Ordering::Relaxed),
            active_sessions: self.active_sessions.load(Ordering::Relaxed),
            pending_pairings: pending,
            server_sha256: self.server_sha256.clone(),
        }
    }

    /// Submits an interactive pairing approval request to any connected Linux tray client
    /// and waits up to `timeout` for the user to click Accept or Deny.
    pub async fn request_interactive_pairing(
        &self,
        client_name: String,
        remote_addr: String,
        csr_sha256: String,
        timeout: Duration,
    ) -> Result<bool, String> {
        if self.events_tx.receiver_count() == 0 {
            return Err(
                "No Linux tray app is running to approve pairing; start maxgus-mirror-tray or use a pairing token."
                    .to_string(),
            );
        }

        let request_id = format!("pair-{}", &Uuid::new_v4().simple().to_string()[..10]);
        let now_s = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let info = PendingPairingInfo {
            request_id: request_id.clone(),
            client_name,
            remote_addr,
            csr_sha256,
            created_unix_s: now_s,
        };

        let (tx, rx) = oneshot::channel();
        self.pending_pairings.lock().await.insert(
            request_id.clone(),
            PendingEntry {
                info: info.clone(),
                responder: tx,
            },
        );
        let _ = self.events_tx.send(AdminEvent::PairingRequested { request: info });

        let decision = match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(approved)) => approved,
            Ok(Err(_)) | Err(_) => {
                self.pending_pairings.lock().await.remove(&request_id);
                let _ = self.events_tx.send(AdminEvent::PairingResolved {
                    request_id,
                    approved: false,
                });
                return Err("Pairing request timed out waiting for approval on Linux host".to_string());
            }
        };

        Ok(decision)
    }

    pub async fn resolve_pairing(&self, request_id: &str, approved: bool) -> bool {
        let entry = self.pending_pairings.lock().await.remove(request_id);
        let Some(entry) = entry else {
            return false;
        };
        let _ = entry.responder.send(approved);
        let _ = self.events_tx.send(AdminEvent::PairingResolved {
            request_id: request_id.to_string(),
            approved,
        });
        info!(%request_id, approved, "resolved interactive pairing request");
        true
    }

    pub fn cert_dir(&self) -> &Path {
        &self.cert_dir
    }
}

/// Spawns the local Unix-domain Admin IPC server on `$XDG_RUNTIME_DIR/maxgus-mirror-admin.sock`.
pub fn spawn_admin_server(hub: Arc<AdminHub>) {
    let sock_path = admin_socket_path();
    if sock_path.exists() {
        let _ = std::fs::remove_file(&sock_path);
    }

    let listener = match UnixListener::bind(&sock_path) {
        Ok(l) => l,
        Err(err) => {
            warn!(%err, path = %sock_path.display(), "failed to bind admin IPC socket");
            return;
        }
    };

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&sock_path, std::fs::Permissions::from_mode(0o600));
    }

    info!(socket = %sock_path.display(), "admin IPC socket listening for tray app");

    tokio::spawn(async move {
        loop {
            match listener.accept().await {
                Ok((stream, _)) => {
                    let client_hub = Arc::clone(&hub);
                    tokio::spawn(async move {
                        handle_admin_client(stream, client_hub).await;
                    });
                }
                Err(err) => {
                    warn!(%err, "admin IPC accept error");
                    tokio::time::sleep(Duration::from_millis(200)).await;
                }
            }
        }
    });
}

async fn handle_admin_client(stream: UnixStream, hub: Arc<AdminHub>) {
    let (read_half, mut write_half) = stream.into_split();
    let mut lines = BufReader::new(read_half).lines();
    let mut events_rx = hub.events_tx.subscribe();

    // Immediately push current status snapshot upon tray connection
    let initial = hub.snapshot_status().await;
    if write_json_line(&mut write_half, &initial).await.is_err() {
        return;
    }

    loop {
        tokio::select! {
            ev = events_rx.recv() => {
                match ev {
                    Ok(event) => {
                        if write_json_line(&mut write_half, &event).await.is_err() {
                            break;
                        }
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => {
                        let snap = hub.snapshot_status().await;
                        if write_json_line(&mut write_half, &snap).await.is_err() {
                            break;
                        }
                    }
                    Err(broadcast::error::RecvError::Closed) => break,
                }
            }
            line = lines.next_line() => {
                match line {
                    Ok(Some(raw)) if !raw.trim().is_empty() => {
                        let reply = match serde_json::from_str::<AdminCommand>(&raw) {
                            Ok(AdminCommand::GetStatus) => hub.snapshot_status().await,
                            Ok(AdminCommand::SetPaused { paused }) => {
                                hub.set_paused(paused).await;
                                hub.snapshot_status().await
                            }
                            Ok(AdminCommand::ApprovePairing { request_id }) => {
                                if hub.resolve_pairing(&request_id, true).await {
                                    hub.snapshot_status().await
                                } else {
                                    AdminEvent::Error {
                                        message: format!("No pending pairing request '{request_id}'"),
                                    }
                                }
                            }
                            Ok(AdminCommand::RejectPairing { request_id }) => {
                                if hub.resolve_pairing(&request_id, false).await {
                                    hub.snapshot_status().await
                                } else {
                                    AdminEvent::Error {
                                        message: format!("No pending pairing request '{request_id}'"),
                                    }
                                }
                            }
                            Ok(AdminCommand::MintToken) => {
                                match create_pairing_token(hub.cert_dir(), 300) {
                                    Ok(rec) => AdminEvent::TokenMinted {
                                        token: rec.token,
                                        server_sha256: hub.server_sha256.clone(),
                                    },
                                    Err(err) => AdminEvent::Error {
                                        message: format!("Failed to mint token: {err}"),
                                    },
                                }
                            }
                            Err(err) => AdminEvent::Error {
                                message: format!("Invalid admin command: {err}"),
                            },
                        };
                        if write_json_line(&mut write_half, &reply).await.is_err() {
                            break;
                        }
                    }
                    Ok(Some(_)) => {}
                    Ok(None) | Err(_) => break,
                }
            }
        }
    }
}

async fn write_json_line(
    write_half: &mut tokio::net::unix::OwnedWriteHalf,
    event: &AdminEvent,
) -> std::io::Result<()> {
    let mut line = serde_json::to_string(event)
        .map_err(|e| std::io::Error::other(e.to_string()))?;
    line.push('\n');
    write_half.write_all(line.as_bytes()).await?;
    write_half.flush().await
}

fn dec_saturating(counter: &AtomicUsize) {
    let mut cur = counter.load(Ordering::Relaxed);
    while cur > 0 {
        match counter.compare_exchange_weak(
            cur,
            cur - 1,
            Ordering::Relaxed,
            Ordering::Relaxed,
        ) {
            Ok(_) => break,
            Err(actual) => cur = actual,
        }
    }
}
