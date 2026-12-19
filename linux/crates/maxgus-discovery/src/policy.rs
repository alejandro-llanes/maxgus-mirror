//! Application & category export policy for Maxgus-mirror.
//!
//! Persisted to `~/.config/maxgus-mirror/export-policy.json` so the Linux tray app
//! can dynamically toggle pause state, categories, and individual applications without
//! restarting `maxgus-mirror-daemon`.

use std::fs;
use std::path::{Path, PathBuf};

use maxgus_protocol::AppEntry;
use serde::{Deserialize, Serialize};

pub const ALL_CANONICAL_CATEGORIES: &[&str] = &[
    "Internet",
    "Development",
    "Office",
    "Media",
    "System",
    "Utilities",
    "Other",
];

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExportPolicy {
    #[serde(default)]
    pub paused: bool,
    /// Canonical category names excluded from export (empty = all categories enabled).
    #[serde(default)]
    pub disabled_categories: Vec<String>,
    /// Specific application desktop IDs explicitly excluded from export.
    #[serde(default)]
    pub disabled_apps: Vec<String>,
    /// Specific application desktop IDs explicitly exported even if their category is disabled.
    #[serde(default)]
    pub allowed_apps: Vec<String>,
}

impl ExportPolicy {
    pub fn policy_path(config_dir: &Path) -> PathBuf {
        config_dir.join("export-policy.json")
    }

    pub fn load(config_dir: &Path) -> Self {
        let path = Self::policy_path(config_dir);
        let Ok(raw) = fs::read_to_string(&path) else {
            return Self::default();
        };
        serde_json::from_str(&raw).unwrap_or_default()
    }

    pub fn save(&self, config_dir: &Path) -> std::io::Result<()> {
        fs::create_dir_all(config_dir)?;
        let path = Self::policy_path(config_dir);
        let json = serde_json::to_string_pretty(self)
            .map_err(|e| std::io::Error::other(e.to_string()))?;
        fs::write(&path, json)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
        }
        Ok(())
    }

    pub fn is_category_enabled(&self, category: &str) -> bool {
        !self
            .disabled_categories
            .iter()
            .any(|c| c.eq_ignore_ascii_case(category))
    }

    pub fn set_category_enabled(&mut self, category: &str, enabled: bool) {
        self.disabled_categories
            .retain(|c| !c.eq_ignore_ascii_case(category));
        if !enabled {
            self.disabled_categories.push(category.to_string());
        }
    }

    pub fn set_app_enabled(&mut self, app_id: &str, category: &str, enabled: bool) {
        self.disabled_apps.retain(|id| id != app_id);
        self.allowed_apps.retain(|id| id != app_id);
        if enabled {
            if !self.is_category_enabled(category) {
                self.allowed_apps.push(app_id.to_string());
            }
        } else if self.is_category_enabled(category) {
            self.disabled_apps.push(app_id.to_string());
        }
    }

    /// Returns `true` if `entry` should be exposed in `ListApps` and allowed in `LaunchApp`.
    pub fn allows_app(&self, entry: &AppEntry) -> bool {
        if self.disabled_apps.iter().any(|id| id == &entry.id) {
            return false;
        }
        if self.allowed_apps.iter().any(|id| id == &entry.id) {
            return true;
        }
        let cat = canonical_category(&entry.categories);
        self.is_category_enabled(cat)
    }
}

/// Maps raw XDG `.desktop` `Categories=` values to one canonical category matching the macOS UI.
pub fn canonical_category(categories: &[String]) -> &'static str {
    let lower: Vec<String> = categories.iter().map(|c| c.to_ascii_lowercase()).collect();
    let has_any = |needles: &[&str]| lower.iter().any(|c| needles.contains(&c.as_str()));

    if has_any(&["network", "webbrowser", "email", "instantmessaging", "chat"]) {
        "Internet"
    } else if has_any(&["development", "ide", "debugger", "texteditor", "revisioncontrol"]) {
        "Development"
    } else if has_any(&["office", "wordprocessor", "spreadsheet", "presentation", "math", "science"]) {
        "Office"
    } else if has_any(&["audiovideo", "audio", "video", "graphics", "player", "photography"]) {
        "Media"
    } else if has_any(&["system", "settings", "terminalemulator", "filemanager", "monitor"]) {
        "System"
    } else if has_any(&["utility", "accessories", "calculator", "archiving"]) {
        "Utilities"
    } else {
        "Other"
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_app(id: &str, cats: &[&str]) -> AppEntry {
        AppEntry {
            id: id.to_string(),
            name: id.to_string(),
            comment: None,
            icon_name: None,
            categories: cats.iter().map(|s| s.to_string()).collect(),
            terminal: false,
        }
    }

    #[test]
    fn filters_by_category_and_per_app_overrides() {
        let mut policy = ExportPolicy::default();
        let firefox = sample_app("org.mozilla.firefox", &["Network", "WebBrowser"]);
        let kcalc = sample_app("org.kde.kcalc", &["Utility"]);
        let dolphin = sample_app("org.kde.dolphin", &["System", "FileManager"]);

        assert!(policy.allows_app(&firefox));
        assert!(policy.allows_app(&kcalc));

        policy.set_category_enabled("Internet", false);
        assert!(!policy.allows_app(&firefox));
        assert!(policy.allows_app(&kcalc));

        // Explicit app override allows firefox even while Internet is disabled
        policy.set_app_enabled("org.mozilla.firefox", "Internet", true);
        assert!(policy.allows_app(&firefox));

        // Explicit disable blocks dolphin even while System is enabled
        policy.set_app_enabled("org.kde.dolphin", "System", false);
        assert!(!policy.allows_app(&dolphin));
    }
}
