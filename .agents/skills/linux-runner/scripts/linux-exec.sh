#!/usr/bin/env bash
set -euo pipefail

LINUX_USER="${LINUX_USER:-alejandro}"
LINUX_HOST="${LINUX_HOST:-fedoravm}"
LINUX_DIR="${LINUX_DIR:-Projects/personalProjects/maxgus-mirror}"
SSH_TARGET="${LINUX_USER}@${LINUX_HOST}"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../../.." && pwd)"

usage() {
  cat <<EOF
Usage: $(basename "$0") <subcommand> [args...]

Subcommands:
  sync                 Rsync local macOS workspace to ${SSH_TARGET}:~/${LINUX_DIR}
  run <cmd...>         Sync workspace, then run command on Linux in ~/${LINUX_DIR}
  exec <cmd...>        Run command on Linux in ~/${LINUX_DIR} without syncing first
  status               Compare local macOS and remote Linux Git branch/commit/dirty state
  git-sync             Fast-forward remote Linux Git checkout to match origin
EOF
}

do_sync() {
  ssh "${SSH_OPTS[@]}" "${SSH_TARGET}" "mkdir -p \"\$HOME/${LINUX_DIR}\""
  rsync -az --delete \
    --exclude='.git/' \
    --exclude='target/' \
    --exclude='.build/' \
    --exclude='.swiftpm/' \
    --exclude='DerivedData/' \
    --exclude='.DS_Store' \
    -e "ssh -o BatchMode=yes -o ConnectTimeout=10" \
    "${REPO_ROOT}/" "${SSH_TARGET}:${LINUX_DIR}/"
}

do_exec() {
  if [[ $# -eq 0 ]]; then
    echo "Error: missing command to run on ${SSH_TARGET}" >&2
    exit 1
  fi
  local remote_cmd="$*"
  ssh "${SSH_OPTS[@]}" "${SSH_TARGET}" \
    "export PATH=\"\$HOME/.cargo/bin:\$PATH\"; cd \"\$HOME/${LINUX_DIR}\" && ${remote_cmd}"
}

do_status() {
  echo "=== macOS (local: ${REPO_ROOT}) ==="
  git -C "${REPO_ROOT}" status -sb
  git -C "${REPO_ROOT}" log -1 --oneline
  echo ""
  echo "=== Linux (${SSH_TARGET}:~/${LINUX_DIR}) ==="
  ssh "${SSH_OPTS[@]}" "${SSH_TARGET}" \
    "cd \"\$HOME/${LINUX_DIR}\" && git status -sb && git log -1 --oneline"
}

do_git_sync() {
  local branch
  branch="$(git -C "${REPO_ROOT}" rev-parse --abbrev-ref HEAD)"
  ssh "${SSH_OPTS[@]}" "${SSH_TARGET}" \
    "cd \"\$HOME/${LINUX_DIR}\" && git fetch --all --prune && git checkout -f -B \"${branch}\" --track \"origin/${branch}\""
}

subcmd="${1:-}"
shift || true

case "${subcmd}" in
  sync)
    do_sync
    ;;
  run)
    do_sync
    do_exec "$@"
    ;;
  exec)
    do_exec "$@"
    ;;
  status)
    do_status
    ;;
  git-sync)
    do_git_sync
    ;;
  -h|--help|"")
    usage
    [[ -n "${subcmd}" ]] || exit 1
    ;;
  *)
    echo "Unknown subcommand: ${subcmd}" >&2
    usage >&2
    exit 1
    ;;
esac
