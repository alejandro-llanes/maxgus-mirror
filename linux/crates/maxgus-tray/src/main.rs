//! Native Linux System Tray companion for `maxgus-mirror-daemon`.
//!
//! Uses pure-Rust StatusNotifierItem (`ksni` over `zbus` D-Bus) — works natively on
//! KDE Plasma, GNOME (AppIndicator), Waybar/Hyprland, XFCE, and other Linux desktops
//! with zero C GTK/Qt build dependencies.
//!
//! Capabilities:
//! - Live service status badge (Active / Paused / Stopped / Pending Pairing)
//! - Pause / Resume, Restart, and Quit (with optional stop-service) controls
//! - Quick category toggles directly in the tray menu + rich native GUI dialog
//!   to filter exported applications & categories (`~/.config/maxgus-mirror/export-policy.json`)
//! - Interactive Accept / Deny approval of incoming macOS pairing requests + token generator

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use ksni::blocking::TrayMethods;
use ksni::menu::{CheckmarkItem, StandardItem, SubMenu};
use ksni::{Icon, MenuItem, ToolTip, Tray};
use maxgus_discovery::policy::{ALL_CANONICAL_CATEGORIES, ExportPolicy, canonical_category};
use maxgus_discovery::{default_application_dirs, discover_apps_in};
use maxgus_transport::admin::{AdminCommand, AdminEvent, PendingPairingInfo, admin_socket_path};
use tracing::{info, warn};

const SERVICE_UNIT: &str = "maxgus-mirror.service";

#[derive(Debug, Clone, Default)]
struct TraySharedState {
    daemon_connected: bool,
    hostname: String,
    paused: bool,
    connected_clients: usize,
    active_sessions: usize,
    pending_pairings: Vec<PendingPairingInfo>,
    server_sha256: String,
    policy: ExportPolicy,
    config_dir: PathBuf,
}

struct MaxgusTray {
    state: Arc<Mutex<TraySharedState>>,
    cmd_tx: std::sync::mpsc::Sender<AdminCommand>,
}

impl MaxgusTray {
    fn send_admin(&self, cmd: AdminCommand) {
        let _ = self.cmd_tx.send(cmd);
    }

    fn reload_policy(&self) {
        if let Ok(mut guard) = self.state.lock() {
            guard.policy = ExportPolicy::load(&guard.config_dir);
        }
    }
}

impl Tray for MaxgusTray {
    fn id(&self) -> String {
        "maxgus-mirror-tray".to_string()
    }

    fn title(&self) -> String {
        "Maxgus-mirror".to_string()
    }

    fn icon_pixmap(&self) -> Vec<Icon> {
        let (connected, paused, has_pending) = self
            .state
            .lock()
            .map(|s| (s.daemon_connected, s.paused, !s.pending_pairings.is_empty()))
            .unwrap_or((false, false, false));

        let badge = if has_pending {
            (255, 196, 0) // bright amber/gold for incoming pairing request
        } else if !connected {
            (220, 72, 72) // red when daemon stopped/unreachable
        } else if paused {
            (245, 158, 11) // orange when paused
        } else {
            (46, 204, 113) // green when active
        };

        vec![render_tray_icon(32, badge)]
    }

    fn tool_tip(&self) -> ToolTip {
        let desc = self
            .state
            .lock()
            .map(|s| {
                if !s.pending_pairings.is_empty() {
                    format!(
                        "Pending pairing request from {}",
                        s.pending_pairings[0].client_name
                    )
                } else if !s.daemon_connected {
                    "Service stopped or unreachable".to_string()
                } else if s.paused {
                    format!("{} — Paused", s.hostname)
                } else {
                    format!(
                        "{} — Running ({} client{}, {} app{})",
                        s.hostname,
                        s.connected_clients,
                        if s.connected_clients == 1 { "" } else { "s" },
                        s.active_sessions,
                        if s.active_sessions == 1 { "" } else { "s" }
                    )
                }
            })
            .unwrap_or_else(|_| "Maxgus-mirror".to_string());

        ToolTip {
            icon_name: String::new(),
            icon_pixmap: Vec::new(),
            title: "Maxgus-mirror".to_string(),
            description: desc,
        }
    }

    fn menu(&self) -> Vec<MenuItem<Self>> {
        self.reload_policy();
        let snapshot = self
            .state
            .lock()
            .map(|s| s.clone())
            .unwrap_or_default();

        let status_label = if !snapshot.daemon_connected {
            "Status: Service Stopped".to_string()
        } else if snapshot.paused {
            format!("Status: Paused ({})", snapshot.hostname)
        } else {
            format!(
                "Status: Running • {} client{} • {} app{}",
                snapshot.connected_clients,
                if snapshot.connected_clients == 1 { "" } else { "s" },
                snapshot.active_sessions,
                if snapshot.active_sessions == 1 { "" } else { "s" }
            )
        };

        let mut items: Vec<MenuItem<Self>> = vec![
            StandardItem {
                label: status_label,
                enabled: false,
                ..Default::default()
            }
            .into(),
        ];

        // Pending pairing requests section at top for immediate one-click approval
        if !snapshot.pending_pairings.is_empty() {
            items.push(MenuItem::Separator);
            for req in &snapshot.pending_pairings {
                let accept_id = req.request_id.clone();
                let reject_id = req.request_id.clone();
                items.push(
                    StandardItem {
                        label: format!("✓ Accept Pairing: {} ({})", req.client_name, req.remote_addr),
                        activate: Box::new(move |this: &mut Self| {
                            this.send_admin(AdminCommand::ApprovePairing {
                                request_id: accept_id.clone(),
                            });
                        }),
                        ..Default::default()
                    }
                    .into(),
                );
                items.push(
                    StandardItem {
                        label: format!("✕ Deny Pairing: {}", req.client_name),
                        activate: Box::new(move |this: &mut Self| {
                            this.send_admin(AdminCommand::RejectPairing {
                                request_id: reject_id.clone(),
                            });
                        }),
                        ..Default::default()
                    }
                    .into(),
                );
            }
        }

        items.push(MenuItem::Separator);

        // Service lifecycle controls
        if snapshot.daemon_connected {
            let next_paused = !snapshot.paused;
            items.push(
                StandardItem {
                    label: if snapshot.paused {
                        "Resume Service".to_string()
                    } else {
                        "Pause Service".to_string()
                    },
                    activate: Box::new(move |this: &mut Self| {
                        this.send_admin(AdminCommand::SetPaused {
                            paused: next_paused,
                        });
                    }),
                    ..Default::default()
                }
                .into(),
            );
            items.push(
                StandardItem {
                    label: "Restart Service".to_string(),
                    activate: Box::new(|_this: &mut Self| {
                        run_systemctl_bg(&["--user", "restart", SERVICE_UNIT]);
                    }),
                    ..Default::default()
                }
                .into(),
            );
        } else {
            items.push(
                StandardItem {
                    label: "Start Service".to_string(),
                    activate: Box::new(|_this: &mut Self| {
                        run_systemctl_bg(&["--user", "start", SERVICE_UNIT]);
                    }),
                    ..Default::default()
                }
                .into(),
            );
        }

        items.push(MenuItem::Separator);

        // Pairing token helper
        items.push(
            StandardItem {
                label: "Generate Pairing Token…".to_string(),
                enabled: snapshot.daemon_connected,
                activate: Box::new(|this: &mut Self| {
                    this.send_admin(AdminCommand::MintToken);
                }),
                ..Default::default()
            }
            .into(),
        );

        // Quick Category export submenu directly inside the tray
        let cat_items: Vec<MenuItem<Self>> = ALL_CANONICAL_CATEGORIES
            .iter()
            .map(|&cat| {
                let checked = snapshot.policy.is_category_enabled(cat);
                let cat_name = cat.to_string();
                CheckmarkItem {
                    label: cat_name.clone(),
                    checked,
                    activate: Box::new(move |this: &mut Self| {
                        if let Ok(mut guard) = this.state.lock() {
                            let new_enabled = !guard.policy.is_category_enabled(&cat_name);
                            guard.policy.set_category_enabled(&cat_name, new_enabled);
                            let _ = guard.policy.save(&guard.config_dir);
                        }
                    }),
                    ..Default::default()
                }
                .into()
            })
            .collect();

        items.push(
            SubMenu {
                label: "Exported Categories".to_string(),
                submenu: cat_items,
                ..Default::default()
            }
            .into(),
        );

        // Full graphical App & Category selector dialog
        let config_dir_for_dialog = snapshot.config_dir.clone();
        let state_for_dialog = Arc::clone(&self.state);
        let cmd_tx_for_dialog = self.cmd_tx.clone();
        items.push(
            StandardItem {
                label: "Select Exported Applications…".to_string(),
                activate: Box::new(move |_this: &mut Self| {
                    let dir = config_dir_for_dialog.clone();
                    let st = Arc::clone(&state_for_dialog);
                    let tx = cmd_tx_for_dialog.clone();
                    std::thread::spawn(move || {
                        open_app_selector_dialog(&dir);
                        if let Ok(mut guard) = st.lock() {
                            guard.policy = ExportPolicy::load(&dir);
                        }
                        let _ = tx.send(AdminCommand::GetStatus);
                    });
                }),
                ..Default::default()
            }
            .into(),
        );

        items.push(MenuItem::Separator);

        items.push(
            StandardItem {
                label: "Quit (Stop Service & Exit)".to_string(),
                activate: Box::new(|_this: &mut Self| {
                    let _ = Command::new("systemctl")
                        .args(["--user", "stop", SERVICE_UNIT])
                        .stdin(Stdio::null())
                        .stdout(Stdio::null())
                        .stderr(Stdio::null())
                        .status();
                    std::process::exit(0);
                }),
                ..Default::default()
            }
            .into(),
        );

        items.push(
            StandardItem {
                label: "Close Tray Only".to_string(),
                activate: Box::new(|_this: &mut Self| {
                    std::process::exit(0);
                }),
                ..Default::default()
            }
            .into(),
        );

        items
    }
}

fn default_config_dir() -> PathBuf {
    std::env::var("HOME")
        .map(|h| PathBuf::from(h).join(".config/maxgus-mirror"))
        .unwrap_or_else(|_| PathBuf::from(".config/maxgus-mirror"))
}

fn run_systemctl_bg(args: &[&str]) {
    let owned: Vec<String> = args.iter().map(|s| s.to_string()).collect();
    std::thread::spawn(move || {
        let _ = Command::new("systemctl")
            .args(&owned)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    });
}

/// Renders a crisp 32x32 ARGB32 (big-endian per SNI spec) rounded indigo-cyan emblem
/// with a status indicator dot in the bottom-right corner.
fn render_tray_icon(size: i32, badge_rgb: (u8, u8, u8)) -> Icon {
    let s = size as usize;
    let mut data = vec![0u8; s * s * 4];
    let sf = size as f32;

    for y in 0..s {
        for x in 0..s {
            let fx = x as f32 + 0.5;
            let fy = y as f32 + 0.5;

            // Status badge circle in bottom-right corner
            let bdx = fx - (sf - 6.5);
            let bdy = fy - (sf - 6.5);
            let bdist = (bdx * bdx + bdy * bdy).sqrt();
            let idx = (y * s + x) * 4;
            if bdist <= 5.2 {
                let (a, r, g, b) = if bdist <= 3.8 {
                    (255, badge_rgb.0, badge_rgb.1, badge_rgb.2)
                } else {
                    (255, 22, 24, 30) // crisp dark ring around badge
                };
                data[idx] = a;
                data[idx + 1] = r;
                data[idx + 2] = g;
                data[idx + 3] = b;
                continue;
            }

            // Rounded square background (margin 2px, corner radius 7px)
            let pad = 2.0f32;
            let rad = 7.0f32;
            let cx = (fx - sf * 0.5).abs() - (sf * 0.5 - pad - rad);
            let cy = (fy - sf * 0.5).abs() - (sf * 0.5 - pad - rad);
            let d = (cx.max(0.0).powi(2) + cy.max(0.0).powi(2)).sqrt() + cx.max(cy).min(0.0) - rad;
            if d > 0.5 {
                continue;
            }
            let alpha = ((0.5 - d).clamp(0.0, 1.0) * 255.0) as u8;

            // Indigo-to-cyan diagonal gradient
            let t = ((fx + fy) / (2.0 * sf)).clamp(0.0, 1.0);
            let mut r = (56.0 * (1.0 - t) + 18.0 * t) as u8;
            let mut g = (102.0 * (1.0 - t) + 190.0 * t) as u8;
            let mut b = (245.0 * (1.0 - t) + 225.0 * t) as u8;

            // Crisp stylized mirrored window icon inside
            let in_outer_win = (7.0..=22.0).contains(&fx) && (8.0..=21.0).contains(&fy);
            let in_inner_win = (9.0..=20.0).contains(&fx) && (12.0..=19.0).contains(&fy);
            if in_outer_win && !in_inner_win {
                r = 255;
                g = 255;
                b = 255;
            }

            data[idx] = alpha;
            data[idx + 1] = r;
            data[idx + 2] = g;
            data[idx + 3] = b;
        }
    }

    Icon {
        width: size,
        height: size,
        data,
    }
}

/// Builds a `Command` that always has the active graphical desktop environment
/// (`WAYLAND_DISPLAY`, `DISPLAY`, `XDG_SESSION_TYPE`, `XDG_CURRENT_DESKTOP`, `XAUTHORITY`),
/// even when `maxgus-mirror-tray` was started from a headless shell or SSH session.
fn graphical_command(program: &str) -> Command {
    let mut cmd = Command::new(program);
    let has_wayland = std::env::var_os("WAYLAND_DISPLAY")
        .map(|v| !v.is_empty())
        .unwrap_or(false);
    let has_x11 = std::env::var_os("DISPLAY")
        .map(|v| !v.is_empty())
        .unwrap_or(false);

    if !has_wayland || !has_x11 {
        let mut found_wayland = has_wayland;
        if let Ok(out) = Command::new("systemctl")
            .args(["--user", "show-environment"])
            .output()
            && out.status.success()
        {
            const GUI_KEYS: &[&str] = &[
                "WAYLAND_DISPLAY",
                "DISPLAY",
                "XDG_SESSION_TYPE",
                "XDG_CURRENT_DESKTOP",
                "XAUTHORITY",
                "DBUS_SESSION_BUS_ADDRESS",
                "QT_QPA_PLATFORM",
                "QT_WAYLAND_RECONNECT",
            ];
            for line in String::from_utf8_lossy(&out.stdout).lines() {
                if let Some((k, v)) = line.split_once('=')
                    && GUI_KEYS.contains(&k)
                    && !v.is_empty()
                {
                    if k == "WAYLAND_DISPLAY" {
                        found_wayland = true;
                    }
                    cmd.env(k, v);
                }
            }
        }

        // Last-resort fallback: locate the desktop compositor's wayland-0/wayland-1 socket
        if !found_wayland
            && let Ok(rt) = std::env::var("XDG_RUNTIME_DIR")
            && let Ok(entries) = std::fs::read_dir(&rt)
        {
            for entry in entries.flatten() {
                let name = entry.file_name().to_string_lossy().to_string();
                if name.starts_with("wayland-") && !name.ends_with(".lock") {
                    cmd.env("WAYLAND_DISPLAY", &name);
                    cmd.env("XDG_SESSION_TYPE", "wayland");
                    break;
                }
            }
        }
    }

    cmd
}

fn send_desktop_notification(summary: &str, body: &str) {
    let _ = graphical_command("notify-send")
        .args(["-a", "Maxgus-mirror", "-u", "normal", summary, body])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();
}

/// Shows a native Accept / Deny dialog on Linux when a macOS client requests pairing.
fn prompt_pairing_approval(
    req: PendingPairingInfo,
    cmd_tx: std::sync::mpsc::Sender<AdminCommand>,
) {
    send_desktop_notification(
        "Maxgus-mirror Pairing Request",
        &format!("{} ({}) wants to pair.", req.client_name, req.remote_addr),
    );

    let short_fp: String = req.csr_sha256.chars().take(23).collect();
    let prompt_text = format!(
        "Allow '{}' ({}) to pair with this Linux computer?\n\nClient CSR SHA-256: {}…",
        req.client_name, req.remote_addr, short_fp
    );

    // Try KDE kdialog first, then GTK zenity
    let decision = if let Ok(st) = graphical_command("kdialog")
        .args([
            "--title",
            "Maxgus-mirror — Pairing Request",
            "--yes-label",
            "Accept Pairing",
            "--no-label",
            "Deny",
            "--yesno",
            &prompt_text,
        ])
        .status()
    {
        Some(st.success())
    } else if let Ok(st) = graphical_command("zenity")
        .args([
            "--question",
            "--title=Maxgus-mirror — Pairing Request",
            "--ok-label=Accept Pairing",
            "--cancel-label=Deny",
            &format!("--text={prompt_text}"),
        ])
        .status()
    {
        Some(st.success())
    } else {
        None
    };

    if let Some(approved) = decision {
        let cmd = if approved {
            AdminCommand::ApprovePairing {
                request_id: req.request_id,
            }
        } else {
            AdminCommand::RejectPairing {
                request_id: req.request_id,
            }
        };
        let _ = cmd_tx.send(cmd);
    }
}

fn show_minted_token_dialog(token: &str, server_sha256: &str) {
    // Copy token to Wayland clipboard if wl-copy is available
    if let Ok(mut child) = graphical_command("wl-copy")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    {
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(token.as_bytes());
        }
        let _ = child.wait();
    }

    let msg = format!(
        "One-Time Pairing Token (valid 5 minutes):\n\n{}\n\nServer SHA-256:\n{}",
        token, server_sha256
    );
    if graphical_command("kdialog")
        .args(["--title", "Maxgus-mirror Pairing Token", "--msgbox", &msg])
        .status()
        .is_ok()
    {
        return;
    }
    if graphical_command("zenity")
        .args([
            "--info",
            "--title=Maxgus-mirror Pairing Token",
            &format!("--text={msg}"),
        ])
        .status()
        .is_ok()
    {
        return;
    }
    send_desktop_notification("Maxgus-mirror Pairing Token", token);
}

#[derive(serde::Serialize)]
struct SelectorAppItem {
    id: String,
    name: String,
    category: String,
    enabled: bool,
}

#[derive(serde::Serialize)]
struct SelectorPayload {
    policy_path: String,
    categories: Vec<String>,
    disabled_categories: Vec<String>,
    apps: Vec<SelectorAppItem>,
}

const PYSIDE6_SELECTOR_SCRIPT: &str = r#"
import json, sys, os
from PySide6.QtWidgets import (
    QApplication, QDialog, QVBoxLayout, QHBoxLayout, QLabel, QLineEdit,
    QCheckBox, QListWidget, QListWidgetItem, QPushButton, QGroupBox, QGridLayout
)
from PySide6.QtCore import Qt

data = json.load(sys.stdin)
app = QApplication(sys.argv)
app.setApplicationName("Maxgus-mirror")

dlg = QDialog()
dlg.setWindowTitle("Maxgus-mirror — Exported Applications & Categories")
dlg.resize(620, 680)
layout = QVBoxLayout(dlg)

header = QLabel("Select which categories and individual applications are visible to paired macOS clients:")
header.setWordWrap(True)
layout.addWidget(header)

# Categories box
cat_box = QGroupBox("Exported Categories")
cat_grid = QGridLayout(cat_box)
cat_checks = {}
disabled_cats = set(data["disabled_categories"])
for idx, cat in enumerate(data["categories"]):
    cb = QCheckBox(cat)
    cb.setChecked(cat not in disabled_cats)
    cat_checks[cat] = cb
    cat_grid.addWidget(cb, idx // 4, idx % 4)
layout.addWidget(cat_box)

# Search + bulk controls
search_row = QHBoxLayout()
search = QLineEdit()
search.setPlaceholderText("Filter applications by name, ID, or category…")
btn_all = QPushButton("Select All")
btn_none = QPushButton("Deselect All")
search_row.addWidget(search, 1)
search_row.addWidget(btn_all)
search_row.addWidget(btn_none)
layout.addLayout(search_row)

list_widget = QListWidget()
items = []
for a in data["apps"]:
    it = QListWidgetItem(f"{a['name']}   [{a['category']}]  ({a['id']})")
    it.setFlags(it.flags() | Qt.ItemIsUserCheckable)
    it.setCheckState(Qt.Checked if a["enabled"] else Qt.Unchecked)
    it.setData(Qt.UserRole, a)
    list_widget.addItem(it)
    items.append(it)
layout.addWidget(list_widget, 1)

status_lbl = QLabel()
layout.addWidget(status_lbl)

def update_count():
    checked = sum(1 for it in items if it.checkState() == Qt.Checked)
    status_lbl.setText(f"{checked} of {len(items)} applications will be exported.")

def apply_filter():
    q = search.text().strip().lower()
    for it in items:
        a = it.data(Qt.UserRole)
        visible = (not q) or (q in a["name"].lower()) or (q in a["id"].lower()) or (q in a["category"].lower())
        it.setHidden(not visible)

def on_cat_toggled(cat, checked):
    for it in items:
        a = it.data(Qt.UserRole)
        if a["category"] == cat:
            it.setCheckState(Qt.Checked if checked else Qt.Unchecked)
    update_count()

for cat, cb in cat_checks.items():
    cb.toggled.connect(lambda ch, c=cat: on_cat_toggled(c, ch))

btn_all.clicked.connect(lambda: ([it.setCheckState(Qt.Checked) for it in items if not it.isHidden()], update_count()))
btn_none.clicked.connect(lambda: ([it.setCheckState(Qt.Unchecked) for it in items if not it.isHidden()], update_count()))
search.textChanged.connect(apply_filter)
list_widget.itemChanged.connect(lambda _: update_count())
update_count()

btn_row = QHBoxLayout()
btn_row.addStretch(1)
cancel_btn = QPushButton("Cancel")
save_btn = QPushButton("Save & Apply")
save_btn.setDefault(True)
btn_row.addWidget(cancel_btn)
btn_row.addWidget(save_btn)
layout.addLayout(btn_row)

cancel_btn.clicked.connect(dlg.reject)
save_btn.clicked.connect(dlg.accept)

if dlg.exec() == QDialog.Accepted:
    new_disabled_cats = [c for c, cb in cat_checks.items() if not cb.isChecked()]
    new_disabled_cats_set = set(new_disabled_cats)
    disabled_apps = []
    allowed_apps = []
    for it in items:
        a = it.data(Qt.UserRole)
        is_checked = it.checkState() == Qt.Checked
        cat_enabled = a["category"] not in new_disabled_cats_set
        if is_checked and not cat_enabled:
            allowed_apps.append(a["id"])
        elif (not is_checked) and cat_enabled:
            disabled_apps.append(a["id"])

    existing_paused = False
    try:
        with open(data["policy_path"], "r") as f:
            existing_paused = bool(json.load(f).get("paused", False))
    except Exception:
        pass

    out = {
        "paused": existing_paused,
        "disabled_categories": new_disabled_cats,
        "disabled_apps": disabled_apps,
        "allowed_apps": allowed_apps,
    }
    os.makedirs(os.path.dirname(data["policy_path"]), exist_ok=True)
    with open(data["policy_path"], "w") as f:
        json.dump(out, f, indent=2)
    os.chmod(data["policy_path"], 0o600)
"#;

/// Opens a native graphical selector allowing the user to pick exported categories & apps.
/// Prefers Qt6 (`PySide6`) when installed, falling back to `zenity --list --checklist`.
fn open_app_selector_dialog(config_dir: &std::path::Path) {
    let policy = ExportPolicy::load(config_dir);
    let dirs = default_application_dirs();
    let mut apps = discover_apps_in(&dirs, false);
    apps.sort_by(|a, b| {
        a.entry
            .name
            .to_lowercase()
            .cmp(&b.entry.name.to_lowercase())
    });

    let payload = SelectorPayload {
        policy_path: ExportPolicy::policy_path(config_dir)
            .to_string_lossy()
            .to_string(),
        categories: ALL_CANONICAL_CATEGORIES
            .iter()
            .map(|s| s.to_string())
            .collect(),
        disabled_categories: policy.disabled_categories.clone(),
        apps: apps
            .iter()
            .map(|d| SelectorAppItem {
                id: d.entry.id.clone(),
                name: d.entry.name.clone(),
                category: canonical_category(&d.entry.categories).to_string(),
                enabled: policy.allows_app(&d.entry),
            })
            .collect(),
    };

    if let Ok(json) = serde_json::to_string(&payload)
        && let Ok(mut child) = graphical_command("python3")
            .args(["-c", PYSIDE6_SELECTOR_SCRIPT])
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
    {
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(json.as_bytes());
        }
        match child.wait_with_output() {
            Ok(out) if out.status.success() => return,
            Ok(out) => {
                let err_txt = String::from_utf8_lossy(&out.stderr);
                warn!(
                    status = %out.status,
                    stderr = %err_txt.trim(),
                    "PySide6 app selector failed; falling back to zenity"
                );
            }
            Err(err) => {
                warn!(%err, "failed waiting on PySide6 app selector");
            }
        }
    }

    // Fallback: zenity checklist
    let mut zargs = vec![
        "--list".to_string(),
        "--checklist".to_string(),
        "--title=Maxgus-mirror — Exported Applications".to_string(),
        "--width=620".to_string(),
        "--height=580".to_string(),
        "--separator=|".to_string(),
        "--print-column=2".to_string(),
        "--column=Export".to_string(),
        "--column=Desktop ID".to_string(),
        "--column=Application".to_string(),
        "--column=Category".to_string(),
    ];
    for d in &apps {
        zargs.push(if policy.allows_app(&d.entry) {
            "TRUE".to_string()
        } else {
            "FALSE".to_string()
        });
        zargs.push(d.entry.id.clone());
        zargs.push(d.entry.name.clone());
        zargs.push(canonical_category(&d.entry.categories).to_string());
    }
    match graphical_command("zenity").args(&zargs).output() {
        Ok(out) if out.status.success() => {
            let selected: std::collections::HashSet<String> =
                String::from_utf8_lossy(&out.stdout)
                    .trim()
                    .split('|')
                    .filter(|s| !s.is_empty())
                    .map(|s| s.to_string())
                    .collect();
            let mut updated = ExportPolicy::load(config_dir);
            updated.disabled_categories.clear();
            updated.allowed_apps.clear();
            updated.disabled_apps = apps
                .iter()
                .filter(|d| !selected.contains(&d.entry.id))
                .map(|d| d.entry.id.clone())
                .collect();
            let _ = updated.save(config_dir);
        }
        Ok(out) => {
            let err_txt = String::from_utf8_lossy(&out.stderr);
            if !err_txt.trim().is_empty() {
                warn!(status = %out.status, stderr = %err_txt.trim(), "zenity app selector exited");
            }
        }
        Err(err) => {
            warn!(%err, "failed to launch zenity fallback app selector");
            send_desktop_notification(
                "Maxgus-mirror",
                "Could not open application selector (install python3-pyside6 or zenity).",
            );
        }
    }
}

fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "maxgus_tray=info".into()),
        )
        .init();

    let config_dir = default_config_dir();
    let initial_policy = ExportPolicy::load(&config_dir);
    let state = Arc::new(Mutex::new(TraySharedState {
        daemon_connected: false,
        hostname: "Linux".to_string(),
        paused: initial_policy.paused,
        connected_clients: 0,
        active_sessions: 0,
        pending_pairings: Vec::new(),
        server_sha256: String::new(),
        policy: initial_policy,
        config_dir,
    }));

    let (cmd_tx, cmd_rx) = std::sync::mpsc::channel::<AdminCommand>();
    let tray = MaxgusTray {
        state: Arc::clone(&state),
        cmd_tx: cmd_tx.clone(),
    };

    let handle = match tray.spawn() {
        Ok(h) => h,
        Err(err) => {
            warn!(%err, "failed to register StatusNotifierItem tray icon");
            std::process::exit(1);
        }
    };
    info!("maxgus-mirror-tray running in Linux system tray");

    // Background thread maintaining the Admin IPC connection to maxgus-mirror-daemon
    let ipc_state = Arc::clone(&state);
    let ipc_handle = handle.clone();
    let ipc_cmd_tx = cmd_tx.clone();
    std::thread::Builder::new()
        .name("tray-admin-ipc".to_string())
        .spawn(move || {
            let sock_path = admin_socket_path();
            loop {
                match UnixStream::connect(&sock_path) {
                    Ok(stream) => {
                        info!(socket = %sock_path.display(), "connected to maxgus-mirror-daemon admin IPC");
                        let _ = stream.set_read_timeout(Some(Duration::from_millis(200)));
                        let Ok(mut write_stream) = stream.try_clone() else {
                            std::thread::sleep(Duration::from_secs(1));
                            continue;
                        };
                        let mut reader = BufReader::new(stream);
                        if let Ok(mut s) = ipc_state.lock() {
                            s.daemon_connected = true;
                        }
                        ipc_handle.update(|_| {});

                        let mut last_poll = std::time::Instant::now();
                        let mut line = String::new();
                        loop {
                            // Forward any pending tray menu commands to daemon
                            while let Ok(cmd) = cmd_rx.try_recv() {
                                if let Ok(mut json) = serde_json::to_string(&cmd) {
                                    json.push('\n');
                                    if write_stream.write_all(json.as_bytes()).is_err()
                                        || write_stream.flush().is_err()
                                    {
                                        break;
                                    }
                                }
                            }

                            if last_poll.elapsed() >= Duration::from_secs(5) {
                                last_poll = std::time::Instant::now();
                                if let Ok(mut json) = serde_json::to_string(&AdminCommand::GetStatus) {
                                    json.push('\n');
                                    if write_stream.write_all(json.as_bytes()).is_err() {
                                        break;
                                    }
                                }
                            }

                            line.clear();
                            match reader.read_line(&mut line) {
                                Ok(0) => break, // EOF -> daemon stopped/restarted
                                Ok(_) => {
                                    let trimmed = line.trim();
                                    if trimmed.is_empty() {
                                        continue;
                                    }
                                    if let Ok(event) = serde_json::from_str::<AdminEvent>(trimmed) {
                                        handle_admin_event(
                                            event,
                                            &ipc_state,
                                            &ipc_handle,
                                            &ipc_cmd_tx,
                                        );
                                    }
                                }
                                Err(err)
                                    if err.kind() == std::io::ErrorKind::WouldBlock
                                        || err.kind() == std::io::ErrorKind::TimedOut => {}
                                Err(_) => break,
                            }
                        }

                        if let Ok(mut s) = ipc_state.lock() {
                            s.daemon_connected = false;
                            s.pending_pairings.clear();
                        }
                        ipc_handle.update(|_| {});
                    }
                    Err(_) => {
                        // Drain commands while disconnected so they don't pile up
                        while cmd_rx.try_recv().is_ok() {}
                        if let Ok(mut s) = ipc_state.lock()
                            && s.daemon_connected
                        {
                            s.daemon_connected = false;
                            s.pending_pairings.clear();
                            drop(s);
                            ipc_handle.update(|_| {});
                        }
                        std::thread::sleep(Duration::from_secs(2));
                    }
                }
            }
        })
        .expect("spawn tray ipc thread");

    // Keep main thread alive until user chooses Quit
    loop {
        std::thread::sleep(Duration::from_secs(60));
    }
}

fn handle_admin_event(
    event: AdminEvent,
    state: &Arc<Mutex<TraySharedState>>,
    handle: &ksni::blocking::Handle<MaxgusTray>,
    cmd_tx: &std::sync::mpsc::Sender<AdminCommand>,
) {
    match event {
        AdminEvent::Status {
            hostname,
            paused,
            connected_clients,
            active_sessions,
            pending_pairings,
            server_sha256,
        } => {
            if let Ok(mut s) = state.lock() {
                s.daemon_connected = true;
                s.hostname = hostname;
                s.paused = paused;
                s.connected_clients = connected_clients;
                s.active_sessions = active_sessions;
                s.pending_pairings = pending_pairings;
                s.server_sha256 = server_sha256;
            }
            handle.update(|_| {});
        }
        AdminEvent::PairingRequested { request } => {
            if let Ok(mut s) = state.lock() {
                s.pending_pairings.push(request.clone());
            }
            handle.update(|_| {});
            let tx = cmd_tx.clone();
            std::thread::spawn(move || {
                prompt_pairing_approval(request, tx);
            });
        }
        AdminEvent::PairingResolved { request_id, .. } => {
            if let Ok(mut s) = state.lock() {
                s.pending_pairings.retain(|p| p.request_id != request_id);
            }
            handle.update(|_| {});
        }
        AdminEvent::TokenMinted {
            token,
            server_sha256,
        } => {
            std::thread::spawn(move || {
                show_minted_token_dialog(&token, &server_sha256);
            });
        }
        AdminEvent::Error { message } => {
            warn!(%message, "admin IPC error from daemon");
        }
    }
}
