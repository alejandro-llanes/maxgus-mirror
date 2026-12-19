//! XDG `.desktop` application discovery, export filtering policy, and Exec field-code sanitizer.

pub mod policy;

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use maxgus_protocol::AppEntry;

/// Discovered desktop application ready for catalog publishing and launching.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiscoveredApp {
    pub entry: AppEntry,
    pub exec_argv: Vec<String>,
    pub desktop_path: PathBuf,
    pub no_display: bool,
    pub hidden: bool,
}

/// Returns standard XDG application directories (lowest to highest precedence).
pub fn default_application_dirs() -> Vec<PathBuf> {
    let mut dirs = vec![
        PathBuf::from("/usr/share/applications"),
        PathBuf::from("/usr/local/share/applications"),
        PathBuf::from("/var/lib/flatpak/exports/share/applications"),
    ];

    if let Ok(home) = std::env::var("HOME") {
        let home = PathBuf::from(home);
        dirs.push(home.join(".local/share/flatpak/exports/share/applications"));
        dirs.push(home.join(".local/share/applications"));
    }

    dirs
}

/// Scans the given XDG directories for `.desktop` files.
/// Later directories override earlier ones with the same desktop ID (XDG precedence).
pub fn discover_apps_in(dirs: &[PathBuf], include_hidden: bool) -> Vec<DiscoveredApp> {
    let mut by_id: BTreeMap<String, DiscoveredApp> = BTreeMap::new();

    for dir in dirs {
        let Ok(read_dir) = fs::read_dir(dir) else {
            continue;
        };

        for entry in read_dir.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("desktop") {
                continue;
            }
            let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
                continue;
            };
            let Ok(content) = fs::read_to_string(&path) else {
                continue;
            };
            if let Some(app) = parse_desktop_entry(stem, &path, &content) {
                by_id.insert(app.entry.id.clone(), app);
            }
        }
    }

    by_id
        .into_values()
        .filter(|app| include_hidden || (!app.hidden && !app.no_display))
        .collect()
}

/// Parses the `[Desktop Entry]` section of a `.desktop` file.
pub fn parse_desktop_entry(id: &str, path: &Path, content: &str) -> Option<DiscoveredApp> {
    let mut in_desktop_entry = false;
    let mut entry_type: Option<String> = None;
    let mut name: Option<String> = None;
    let mut comment: Option<String> = None;
    let mut exec_raw: Option<String> = None;
    let mut icon_name: Option<String> = None;
    let mut categories: Vec<String> = Vec::new();
    let mut terminal = false;
    let mut no_display = false;
    let mut hidden = false;

    for raw_line in content.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            in_desktop_entry = line == "[Desktop Entry]";
            continue;
        }
        if !in_desktop_entry {
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        let key = key.trim();
        let value = value.trim();

        match key {
            "Type" => entry_type = Some(value.to_string()),
            "Name" => name = Some(value.to_string()),
            "Comment" => comment = Some(value.to_string()),
            "Exec" => exec_raw = Some(value.to_string()),
            "Icon" => icon_name = Some(value.to_string()),
            "Categories" => {
                categories = value
                    .split(';')
                    .filter(|c| !c.is_empty())
                    .map(ToString::to_string)
                    .collect();
            }
            "Terminal" => terminal = value.eq_ignore_ascii_case("true"),
            "NoDisplay" => no_display = value.eq_ignore_ascii_case("true"),
            "Hidden" => hidden = value.eq_ignore_ascii_case("true"),
            _ => {}
        }
    }

    if entry_type.as_deref() != Some("Application") {
        return None;
    }

    let name = name?;
    let exec_argv = parse_exec_line(&exec_raw?);
    if exec_argv.is_empty() {
        return None;
    }

    Some(DiscoveredApp {
        entry: AppEntry {
            id: id.to_string(),
            name,
            comment,
            categories,
            icon_name,
            terminal,
        },
        exec_argv,
        desktop_path: path.to_path_buf(),
        no_display,
        hidden,
    })
}

/// Splits an XDG `Exec=` string and removes field codes (`%u`, `%U`, `%f`, `%F`, `%i`, `%c`, `%k`, etc.).
pub fn parse_exec_line(exec: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    let mut in_quotes = false;
    let mut chars = exec.chars().peekable();

    while let Some(ch) = chars.next() {
        match ch {
            '"' => in_quotes = !in_quotes,
            '\\' if in_quotes => {
                if let Some(escaped) = chars.next() {
                    current.push(escaped);
                }
            }
            c if c.is_whitespace() && !in_quotes => {
                if !current.is_empty() {
                    tokens.push(std::mem::take(&mut current));
                }
            }
            c => current.push(c),
        }
    }
    if !current.is_empty() {
        tokens.push(current);
    }

    tokens
        .into_iter()
        .filter_map(|token| {
            if token == "%%" {
                Some("%".to_string())
            } else if token.len() == 2 && token.starts_with('%') {
                None
            } else {
                Some(token)
            }
        })
        .collect()
}

/// Resolved icon file data ready to send in an `AppIcon` response.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedIcon {
    pub mime_type: String,
    pub data: Vec<u8>,
}

/// Resolves an XDG icon name (or absolute path) to PNG bytes (rasterizing SVG
/// icons to Retina PNG via `ksvgtopng` / `magick` and caching in `~/.cache/maxgus-mirror/icons/`
/// so macOS SwiftUI `NSImage(data:)` renders every Breeze/Adwaita/hicolor icon crisply).
pub fn resolve_icon(icon_name: &str, preferred_size: u32) -> Option<ResolvedIcon> {
    let direct = Path::new(icon_name);
    if direct.is_absolute() && direct.is_file() {
        return load_icon_file(direct, preferred_size);
    }

    let mut search_roots = Vec::new();
    if let Ok(home) = std::env::var("HOME") {
        let home = PathBuf::from(home);
        search_roots.push(home.join(".local/share/icons"));
        search_roots.push(home.join(".local/share/flatpak/exports/share/icons"));
    }
    search_roots.push(PathBuf::from("/var/lib/flatpak/exports/share/icons"));
    search_roots.push(PathBuf::from("/usr/local/share/icons"));
    search_roots.push(PathBuf::from("/usr/share/icons"));

    // Order candidate sizes closest to preferred_size, preferring crisp PNG first then SVG.
    let mut png_sizes: Vec<u32> = vec![128, 64, 256, 48, 96, 32, 512];
    png_sizes.sort_by_key(|&s| s.abs_diff(preferred_size));

    let themes = ["hicolor", "breeze", "Adwaita"];
    let categories = ["apps", "categories", "places", "mimetypes", "devices", "actions"];

    for root in &search_roots {
        for theme in &themes {
            for &size in &png_sizes {
                for cat in &categories {
                    let candidate = root
                        .join(theme)
                        .join(format!("{size}x{size}"))
                        .join(cat)
                        .join(format!("{icon_name}.png"));
                    if candidate.is_file()
                        && let Some(icon) = load_icon_file(&candidate, preferred_size)
                    {
                        return Some(icon);
                    }
                }
            }
            for cat in &categories {
                let scalable = root
                    .join(theme)
                    .join("scalable")
                    .join(cat)
                    .join(format!("{icon_name}.svg"));
                if scalable.is_file()
                    && let Some(icon) = load_icon_file(&scalable, preferred_size)
                {
                    return Some(icon);
                }
                let breeze_cat = root
                    .join(theme)
                    .join(cat)
                    .join("48")
                    .join(format!("{icon_name}.svg"));
                if breeze_cat.is_file()
                    && let Some(icon) = load_icon_file(&breeze_cat, preferred_size)
                {
                    return Some(icon);
                }
            }
        }
    }

    for ext in ["png", "svg"] {
        let pixmap = PathBuf::from("/usr/share/pixmaps").join(format!("{icon_name}.{ext}"));
        if pixmap.is_file()
            && let Some(icon) = load_icon_file(&pixmap, preferred_size)
        {
            return Some(icon);
        }
    }

    None
}

fn load_icon_file(path: &Path, preferred_size: u32) -> Option<ResolvedIcon> {
    let ext = path.extension()?.to_str()?.to_ascii_lowercase();
    match ext.as_str() {
        "png" => {
            let data = fs::read(path).ok()?;
            Some(ResolvedIcon {
                mime_type: "image/png".to_string(),
                data,
            })
        }
        "svg" => {
            let px = (preferred_size.clamp(32, 128) * 2).min(256);
            if let Some(png) = rasterize_svg_cached(path, px) {
                return Some(ResolvedIcon {
                    mime_type: "image/png".to_string(),
                    data: png,
                });
            }
            let data = fs::read(path).ok()?;
            Some(ResolvedIcon {
                mime_type: "image/svg+xml".to_string(),
                data,
            })
        }
        _ => None,
    }
}

fn rasterize_svg_cached(svg_path: &Path, size_px: u32) -> Option<Vec<u8>> {
    let cache_dir = std::env::var("HOME")
        .map(|h| PathBuf::from(h).join(".cache/maxgus-mirror/icons"))
        .unwrap_or_else(|_| std::env::temp_dir().join("maxgus-mirror-icons"));
    let _ = fs::create_dir_all(&cache_dir);

    let key: String = svg_path
        .to_string_lossy()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '_' })
        .collect();
    let cached_png = cache_dir.join(format!("{key}_{size_px}.png"));

    if cached_png.is_file()
        && let Ok(bytes) = fs::read(&cached_png)
        && !bytes.is_empty()
    {
        return Some(bytes);
    }

    let size_str = size_px.to_string();
    // Prefer KDE's fast native `ksvgtopng`, falling back to ImageMagick `magick`.
    let converted = Command::new("ksvgtopng")
        .args([&size_str, &size_str])
        .arg(svg_path)
        .arg(&cached_png)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success());

    let ok = if converted {
        true
    } else {
        Command::new("magick")
            .args(["-background", "none"])
            .arg(svg_path)
            .args(["-resize", &format!("{size_px}x{size_px}")])
            .arg(&cached_png)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success())
    };

    if ok {
        fs::read(&cached_png).ok().filter(|b| !b.is_empty())
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_standard_desktop_entry_and_strips_field_codes() {
        let sample = r#"
[Desktop Entry]
Type=Application
Name=Konsole
Comment=Terminal emulator
Exec=konsole --new-tab %U
Icon=utilities-terminal
Categories=System;TerminalEmulator;
Terminal=false

[Desktop Action new-window]
Name=Open a New Window
Exec=konsole
"#;

        let parsed = parse_desktop_entry(
            "org.kde.konsole",
            Path::new("/usr/share/applications/org.kde.konsole.desktop"),
            sample,
        )
        .expect("should parse Application desktop entry");

        assert_eq!(parsed.entry.id, "org.kde.konsole");
        assert_eq!(parsed.entry.name, "Konsole");
        assert_eq!(parsed.entry.comment.as_deref(), Some("Terminal emulator"));
        assert_eq!(parsed.entry.icon_name.as_deref(), Some("utilities-terminal"));
        assert_eq!(parsed.entry.categories, vec!["System", "TerminalEmulator"]);
        assert_eq!(parsed.exec_argv, vec!["konsole", "--new-tab"]);
        assert!(!parsed.no_display);
    }

    #[test]
    fn ignores_non_application_entries() {
        let sample = "[Desktop Entry]\nType=Link\nName=Docs\nURL=https://example.com\n";
        assert!(parse_desktop_entry("docs", Path::new("docs.desktop"), sample).is_none());
    }
}
