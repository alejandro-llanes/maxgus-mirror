//! App session manager: binds isolated Wayland sockets and spawns apps inside
//! transient `systemd --user` scopes for clean process-tree teardown.

use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use maxgus_protocol::data_plane::{DataClipboardUpdate, DataMessage, SessionExited};
use tokio::process::Command;
use tokio::sync::{Mutex, mpsc};
use tracing::{info, warn};
use uuid::Uuid;

use crate::allocate_display_name;
use crate::audio::{AudioRoutingState, SharedAudioRouting, new_shared_audio_routing};
use crate::clipboard::{
    ClipboardChunkAssembler, MIME_MAXGUS_FILES, MIME_MAXGUS_FILES_CHUNK, MIME_MAXGUS_STAGED_URIS,
    unpack_and_stage,
};
use crate::compositor::spawn_wayland_compositor;

/// Cross-connection registry of active sessions so a dedicated separate QUIC/UDP
/// Input connection (`maxgus-mirror-input/1`) can attach directly to any live session.
#[derive(Default)]
pub struct GlobalSessionRegistry {
    sessions: Mutex<HashMap<String, Arc<LaunchedSession>>>,
}

impl GlobalSessionRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    pub async fn register(&self, session: Arc<LaunchedSession>) {
        self.sessions
            .lock()
            .await
            .insert(session.session_id.clone(), session);
    }

    pub async fn unregister(&self, session_id: &str) {
        self.sessions.lock().await.remove(session_id);
    }

    pub async fn get(&self, session_id: &str) -> Option<Arc<LaunchedSession>> {
        self.sessions.lock().await.get(session_id).cloned()
    }
}

pub struct LaunchedSession {
    pub session_id: String,
    pub stream_id: u64,
    pub wayland_display: String,
    pub scope_unit: String,
    pub socket_path: PathBuf,
    /// Receives reliable window/cursor/clipboard/exit events from the Wayland compositor.
    pub outgoing_ctrl_rx: Mutex<Option<mpsc::Receiver<DataMessage>>>,
    /// Receives bounded low-latency video & LZ4 frame updates (small cap avoids bufferbloat).
    pub outgoing_frames_rx: Mutex<Option<mpsc::Receiver<DataMessage>>>,
    /// Sends input/window/clipboard events from QUIC streams into the Wayland compositor.
    pub incoming_tx: mpsc::Sender<DataMessage>,
}

/// Manages active remote Wayland app sessions and shared clipboard state for a connected macOS client.
pub struct SessionManager {
    sessions: Mutex<HashMap<String, Arc<LaunchedSession>>>,
    global_registry: Option<Arc<GlobalSessionRegistry>>,
    audio_routing: SharedAudioRouting,
    shared_clipboard: Mutex<Option<DataClipboardUpdate>>,
    clipboard_assembler: Mutex<ClipboardChunkAssembler>,
    next_stream_id: Mutex<u64>,
}

impl Default for SessionManager {
    fn default() -> Self {
        Self::new()
    }
}

impl SessionManager {
    pub fn new() -> Self {
        Self {
            sessions: Mutex::new(HashMap::new()),
            global_registry: None,
            audio_routing: new_shared_audio_routing(),
            shared_clipboard: Mutex::new(None),
            clipboard_assembler: Mutex::new(ClipboardChunkAssembler::new()),
            next_stream_id: Mutex::new(1),
        }
    }

    pub fn with_shared_state(
        global_registry: Arc<GlobalSessionRegistry>,
        audio_routing: SharedAudioRouting,
    ) -> Self {
        Self {
            sessions: Mutex::new(HashMap::new()),
            global_registry: Some(global_registry),
            audio_routing,
            shared_clipboard: Mutex::new(None),
            clipboard_assembler: Mutex::new(ClipboardChunkAssembler::new()),
            next_stream_id: Mutex::new(1),
        }
    }

    /// Updates the shared host clipboard and broadcasts it to all active Wayland sessions
    /// (optionally skipping `exclude_session_id` to avoid echoing back to the source app).
    ///
    /// Handles streaming chunked file transfers (`application/x-maxgus-files-chunk`) by
    /// assembling them once into `/tmp/maxgus-clipboard-<user>/` and broadcasting only the
    /// lightweight staged `file://` URIs to all Wayland sessions once complete.
    pub async fn update_clipboard(
        &self,
        clipboard: DataClipboardUpdate,
        exclude_session_id: Option<&str>,
    ) {
        let effective = if clipboard.mime_type == MIME_MAXGUS_FILES_CHUNK {
            let mut assembler = self.clipboard_assembler.lock().await;
            match assembler.ingest_chunk(&clipboard.data) {
                Ok(Some(staged)) => {
                    info!(
                        count = staged.top_level_paths.len(),
                        "completed chunked macOS clipboard file transfer on Linux"
                    );
                    DataClipboardUpdate {
                        mime_type: MIME_MAXGUS_STAGED_URIS.to_string(),
                        data: staged.uri_list,
                    }
                }
                Ok(None) => return,
                Err(err) => {
                    warn!(%err, "failed to ingest macOS clipboard file chunk");
                    return;
                }
            }
        } else if clipboard.mime_type == MIME_MAXGUS_FILES {
            self.clipboard_assembler.lock().await.reset();
            match unpack_and_stage(&clipboard.data) {
                Ok(staged) => {
                    info!(
                        count = staged.top_level_paths.len(),
                        bytes = clipboard.data.len(),
                        "staged macOS clipboard files on Linux"
                    );
                    DataClipboardUpdate {
                        mime_type: MIME_MAXGUS_STAGED_URIS.to_string(),
                        data: staged.uri_list,
                    }
                }
                Err(err) => {
                    warn!(%err, "failed to stage macOS clipboard file bundle");
                    return;
                }
            }
        } else {
            self.clipboard_assembler.lock().await.reset();
            clipboard
        };

        *self.shared_clipboard.lock().await = Some(effective.clone());
        let targets: Vec<Arc<LaunchedSession>> = self
            .sessions
            .lock()
            .await
            .values()
            .filter(|s| exclude_session_id != Some(s.session_id.as_str()))
            .cloned()
            .collect();
        for session in targets {
            let _ = session
                .incoming_tx
                .try_send(DataMessage::ClipboardUpdate(effective.clone()));
        }
    }

    pub async fn launch_app(
        &self,
        app_id: &str,
        exec_argv: &[String],
        extra_args: &[String],
        scale_factor: u32,
    ) -> std::io::Result<Arc<LaunchedSession>> {
        let Some((program, base_args)) = exec_argv.split_first() else {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "empty Exec argv",
            ));
        };

        let runtime_dir = resolve_xdg_runtime_dir()?;
        let short_id = Uuid::new_v4().simple().to_string();
        let session_id = format!("sess-{}", &short_id[..12]);
        let wayland_display = allocate_display_name();
        let scope_unit = format!("maxgus-app-{}.scope", &short_id[..12]);

        let stream_id = {
            let mut next = self.next_stream_id.lock().await;
            let current = *next;
            *next += 1;
            current
        };

        // Reliable control events (window open/close, cursor, clipboard, exit) get a dedicated
        // channel so they never wait behind or drop for frames; video/LZ4 frames use a small
        // bounded queue (6 frames) to completely eliminate multi-second FIFO bufferbloat.
        let (outgoing_ctrl_tx, outgoing_ctrl_rx) = mpsc::channel::<DataMessage>(64);
        let (outgoing_frames_tx, outgoing_frames_rx) = mpsc::channel::<DataMessage>(6);
        let (incoming_tx, incoming_rx) = mpsc::channel::<DataMessage>(256);
        let initial_clipboard = self.shared_clipboard.lock().await.clone();
        let mapped_toplevels = Arc::new(AtomicUsize::new(0));

        let socket_path = spawn_wayland_compositor(
            runtime_dir.clone(),
            wayland_display.clone(),
            scale_factor,
            initial_clipboard,
            Arc::clone(&mapped_toplevels),
            outgoing_ctrl_tx.clone(),
            outgoing_frames_tx,
            incoming_rx,
        )?;

        let (program, full_args) =
            build_isolated_launch_argv(app_id, program, base_args, extra_args, &runtime_dir);

        let audio_state = self
            .audio_routing
            .read()
            .map(|g| g.clone())
            .unwrap_or_default();

        // Spawn inside a transient `systemd --user` scope so the entire process tree
        // (including subprocesses) can be cleanly stopped on KillApp or disconnect.
        let mut cmd = Command::new("systemd-run");
        cmd.arg("--user")
            .arg("--scope")
            .arg(format!("--unit={scope_unit}"))
            .arg(format!("--description=Maxgus-mirror: {app_id}"))
            .arg("--")
            .arg(&program)
            .args(&full_args)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped());
        apply_wayland_env(&mut cmd, &runtime_dir, &wayland_display, &audio_state);

        let child = match cmd.spawn() {
            Ok(child) => child,
            Err(err) => {
                warn!(%err, "systemd-run failed, falling back to direct spawn");
                let mut fallback = Command::new(&program);
                fallback
                    .args(&full_args)
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::piped());
                apply_wayland_env(&mut fallback, &runtime_dir, &wayland_display, &audio_state);
                fallback.spawn()?
            }
        };

        info!(
            %session_id,
            %app_id,
            %wayland_display,
            %scope_unit,
            "launched Wayland app session"
        );

        let session_id_for_wait = session_id.clone();
        let socket_for_wait = socket_path.clone();
        let mapped_for_wait = Arc::clone(&mapped_toplevels);
        tokio::spawn(async move {
            let output = child.wait_with_output().await;
            let exit_code = output.as_ref().ok().and_then(|o| o.status.code());
            if let Ok(ref out) = output
                && !out.status.success()
                && !out.stderr.is_empty()
            {
                let snippet = String::from_utf8_lossy(&out.stderr);
                let trimmed: String = snippet.chars().take(512).collect();
                warn!(session_id = %session_id_for_wait, ?exit_code, stderr = %trimmed, "app exited with stderr");
            } else {
                info!(session_id = %session_id_for_wait, ?exit_code, "app process exited");
            }

            // Keep the Wayland session alive if a child app opened from this app (e.g.,
            // Gwenview, Okular, LibreOffice, Firefox opened via Dolphin/xdg-open) still
            // has mapped windows displayed on macOS.
            if mapped_for_wait.load(Ordering::Relaxed) > 0 {
                info!(
                    session_id = %session_id_for_wait,
                    open_windows = mapped_for_wait.load(Ordering::Relaxed),
                    "root process exited while child windows remain open; keeping Wayland session alive"
                );
                while mapped_for_wait.load(Ordering::Relaxed) > 0 && !outgoing_ctrl_tx.is_closed() {
                    tokio::time::sleep(Duration::from_millis(150)).await;
                }
            }

            let _ = outgoing_ctrl_tx
                .send(DataMessage::SessionExited(SessionExited {
                    session_id: session_id_for_wait,
                    exit_code,
                }))
                .await;
            let _ = std::fs::remove_file(&socket_for_wait);
        });

        let session = Arc::new(LaunchedSession {
            session_id: session_id.clone(),
            stream_id,
            wayland_display,
            scope_unit,
            socket_path,
            outgoing_ctrl_rx: Mutex::new(Some(outgoing_ctrl_rx)),
            outgoing_frames_rx: Mutex::new(Some(outgoing_frames_rx)),
            incoming_tx,
        });

        self.sessions
            .lock()
            .await
            .insert(session_id, Arc::clone(&session));
        if let Some(reg) = &self.global_registry {
            reg.register(Arc::clone(&session)).await;
        }
        Ok(session)
    }

    pub async fn get(&self, session_id: &str) -> Option<Arc<LaunchedSession>> {
        self.sessions.lock().await.get(session_id).cloned()
    }

    pub async fn kill_session(&self, session_id: &str) -> bool {
        let Some(session) = self.sessions.lock().await.remove(session_id) else {
            return false;
        };
        if let Some(reg) = &self.global_registry {
            reg.unregister(session_id).await;
        }
        stop_scope_and_cleanup(&session).await;
        true
    }

    pub async fn kill_all(&self) {
        let all: Vec<Arc<LaunchedSession>> = {
            let mut map = self.sessions.lock().await;
            map.drain().map(|(_, v)| v).collect()
        };
        for session in all {
            if let Some(reg) = &self.global_registry {
                reg.unregister(&session.session_id).await;
            }
            stop_scope_and_cleanup(&session).await;
        }
    }
}

async fn stop_scope_and_cleanup(session: &LaunchedSession) {
    info!(session_id = %session.session_id, scope = %session.scope_unit, "stopping transient systemd scope");
    let _ = Command::new("systemctl")
        .args(["--user", "stop", &session.scope_unit])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .await;
    let _ = std::fs::remove_file(&session.socket_path);
}

fn apply_wayland_env(
    cmd: &mut Command,
    runtime_dir: &PathBuf,
    wayland_display: &str,
    audio: &AudioRoutingState,
) {
    cmd.env("XDG_RUNTIME_DIR", runtime_dir)
        .env("XDG_SESSION_TYPE", "wayland")
        .env("WAYLAND_DISPLAY", wayland_display)
        .env("QT_QPA_PLATFORM", "wayland")
        .env("GDK_BACKEND", "wayland")
        .env("SAL_USE_VCLPLUGIN", "qt6")
        .env("SDL_VIDEODRIVER", "wayland")
        .env("MOZ_ENABLE_WAYLAND", "1")
        .env("MOZ_DBUS_REMOTE", "0")
        .env("WINIT_UNIX_BACKEND", "wayland")
        .env("ELECTRON_OZONE_PLATFORM_HINT", "wayland")
        .env("NIXOS_OZONE_WL", "1")
        // Force KDE KIO (`KProcessRunner`), Qt, and GTK to fork default file/URI handlers
        // directly into this Wayland session instead of delegating to host systemd --user
        // or xdg-desktop-portal (which would open windows on the Linux host's physical display).
        .env_remove("KDE_APPLICATIONS_AS_SCOPE")
        .env_remove("KDE_APPLICATIONS_AS_SERVICE")
        .env("KDE_APPLICATIONS_AS_FORKING", "1")
        .env("_KDE_APPLICATIONS_AS_FORKING", "1")
        .env("GTK_USE_PORTAL", "0")
        .env("QT_NO_XDG_DESKTOP_PORTAL", "1")
        // Software-GL / Cairo fallback so OpenGL/GTK4/Electron apps render cleanly
        // to wl_shm when no host dmabuf render node is exposed.
        .env("LIBGL_ALWAYS_SOFTWARE", "1")
        .env("GALLIUM_DRIVER", "llvmpipe")
        .env("GSK_RENDERER", "cairo")
        .env("WEBKIT_DISABLE_DMABUF_RENDERER", "1")
        .env_remove("DISPLAY");
    if let Some(sink) = &audio.sink_name {
        cmd.env("PULSE_SINK", sink);
    }
    if let Some(source) = &audio.source_name {
        cmd.env("PULSE_SOURCE", source);
    }
}

/// Adds single-instance isolation and Wayland flags for common apps that would
/// otherwise attach to a local Linux desktop instance instead of our Wayland socket.
fn build_isolated_launch_argv(
    app_id: &str,
    program: &str,
    base_args: &[String],
    extra_args: &[String],
    runtime_dir: &std::path::Path,
) -> (String, Vec<String>) {
    let mut args: Vec<String> = base_args.to_vec();
    args.extend(extra_args.iter().cloned());

    let lower_prog = std::path::Path::new(program)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(program)
        .to_ascii_lowercase();
    let lower_id = app_id.to_ascii_lowercase();

    if lower_prog == "konsole" || lower_id.contains("konsole") {
        if !args.iter().any(|a| a == "--separate") {
            args.push("--separate".to_string());
        }
    } else if lower_prog.contains("firefox") || lower_id.contains("firefox") {
        if !args.iter().any(|a| a == "--new-instance" || a == "-no-remote") {
            args.push("--new-instance".to_string());
        }
    } else if lower_prog.contains("libreoffice")
        || lower_prog == "soffice"
        || lower_id.starts_with("libreoffice")
    {
        if !args.iter().any(|a| a == "--nologo") {
            args.push("--nologo".to_string());
        }
    } else if lower_prog.contains("microsoft-edge")
        || lower_prog.contains("chromium")
        || lower_prog.contains("chrome")
        || lower_prog.contains("brave")
        || lower_prog == "code"
    {
        if !args.iter().any(|a| a.starts_with("--ozone-platform")) {
            args.push("--ozone-platform=wayland".to_string());
        }
        if !args.iter().any(|a| a == "--disable-gpu") {
            args.push("--disable-gpu".to_string());
        }
        if !args.iter().any(|a| a.contains("PipeWireCamera")) {
            args.push("--enable-features=PipeWireCamera".to_string());
        }
        if !args.iter().any(|a| a.starts_with("--user-data-dir")) {
            let safe: String = lower_id
                .chars()
                .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
                .collect();
            let profile_dir = runtime_dir.join(format!("maxgus-profile-{safe}"));
            args.push(format!("--user-data-dir={}", profile_dir.display()));
        }
    }

    (program.to_string(), args)
}

fn resolve_xdg_runtime_dir() -> std::io::Result<PathBuf> {
    if let Ok(dir) = std::env::var("XDG_RUNTIME_DIR")
        && !dir.is_empty()
    {
        return Ok(PathBuf::from(dir));
    }
    let fallback = std::env::temp_dir().join("maxgus-wayland-runtime");
    std::fs::create_dir_all(&fallback)?;
    Ok(fallback)
}
