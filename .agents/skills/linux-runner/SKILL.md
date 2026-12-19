---
name: linux-runner
description: >-
  Synchronize files and execute Linux-specific builds, Rust/Cargo commands,
  systemd --user services, Wayland/D-Bus checks, and cross-machine tests on
  alejandro@fedoravm in ~/Projects/personalProjects/maxgus-mirror. Use whenever
  a task requires the Linux host or checking sync status between macOS and Linux.
---

# Linux Runner (`alejandro@fedoravm`)

Use this skill to execute any Linux-side work for `maxgus-mirror` while keeping
macOS as the single coordinator for edits, shared context, and Git pushes.

## Remote Target

- **SSH target:** `alejandro@fedoravm` (override with `LINUX_USER` / `LINUX_HOST`)
- **Remote folder:** `~/Projects/personalProjects/maxgus-mirror` (override with `LINUX_DIR`)
- **Helper script:** [linux-exec.sh](./scripts/linux-exec.sh)

## Commands

Run from the macOS repository root:

1. **Sync local workspace to Linux (fast dev loop, preserves remote `target/` and `.git/`):**
   ```bash
   .agents/skills/linux-runner/scripts/linux-exec.sh sync
   ```
2. **Sync and execute a Linux command (automatically puts `~/.cargo/bin` on `PATH`):**
   ```bash
   .agents/skills/linux-runner/scripts/linux-exec.sh run cargo check
   .agents/skills/linux-runner/scripts/linux-exec.sh run cargo test
   ```
3. **Execute a command on Linux without syncing first (logs, `systemd --user`, status):**
   ```bash
   .agents/skills/linux-runner/scripts/linux-exec.sh exec "systemctl --user status maxgus-mirror"
   ```
4. **Compare macOS and Linux Git status side-by-side:**
   ```bash
   .agents/skills/linux-runner/scripts/linux-exec.sh status
   ```
5. **Fast-forward Linux's Git checkout after pushing from macOS:**
   ```bash
   .agents/skills/linux-runner/scripts/linux-exec.sh git-sync
   ```

## Coordination Rules

- **Do not commit or push from `fedoravm`** unless the user explicitly asks to.
  Always commit and push from macOS, then run `linux-exec.sh git-sync`.
- **Do not sync build artifacts:** `sync` excludes `.git/`, `target/`, `.build/`,
  `.swiftpm/`, `DerivedData/`, and `.DS_Store` so incremental Rust compilation
  on Linux stays fast.
- **Pulling generated files back (rare):** If a Linux tool generates a file you
  need to commit on macOS (for example `Cargo.lock`), fetch just that file via
  `scp alejandro@fedoravm:~/Projects/personalProjects/maxgus-mirror/Cargo.lock ./`
  and commit it from macOS.
