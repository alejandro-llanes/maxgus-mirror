---
description: Multi-machine macOS and Linux coordination rules for maxgus-mirror
---

# Maxgus-mirror Multi-Machine Development Rules

This repository builds **Maxgus-mirror** across two platforms (see `maxgus_mirror_architecture.md`):

- **macOS (local coordinator):** Swift client (`SwiftUI`, `AppKit`, `Metal`, `VideoToolbox`, `Network.framework`)
- **Linux (`alejandro@fedoravm`):** Rust daemon (`tokio`, `quinn`, `rustls`, Wayland proxy, `systemd --user`, `zbus`)
- **Shared contract:** Cross-language Control Plane schema (Protobuf / CBOR)

## Single-Coordinator Ownership Model

1. **macOS is the single source of truth for edits and Git history.**
   - Make all code, schema, and documentation edits in the local macOS workspace.
   - Only create Git commits and push to `origin` from macOS (unless the user explicitly requests otherwise) so macOS and Linux never diverge or conflict.
2. **Linux (`alejandro@fedoravm`) is the execution host for Linux tasks.**
   - Target directory on Linux: `~/Projects/personalProjects/maxgus-mirror`
   - Never run `cargo` / Linux-only builds or Wayland/`systemd --user` tests locally on macOS when they belong on Linux—use the `linux-runner` skill (`.agents/skills/linux-runner/SKILL.md`) to sync and execute them on `fedoravm`.
3. **Syncing workflow:**
   - **During active iteration:** Use `.agents/skills/linux-runner/scripts/linux-exec.sh run <cmd>` (which `rsync`s local changes to `fedoravm` while preserving Linux's `target/` cache and `.git/`, then runs the command).
   - **After committing & pushing from macOS:** Run `.agents/skills/linux-runner/scripts/linux-exec.sh git-sync` so `fedoravm`'s Git checkout stays aligned with `origin`.
4. **Shared context & task tracking:**
   - When changing the shared Control Plane schema or wire protocol, verify *both* macOS (Swift) and Linux (Rust) builds/tests before pushing.
   - Keep `maxgus_mirror_architecture.md` updated when architectural decisions change.
