#!/bin/bash
# Permanently remove one installer-owned AIT machine installation.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
INSTALL_ROOT="$HOME/.local/share/ait-protocol"
EXPECTED_ORIGIN="https://github.com/natewalton/ait-protocol"
DATA_ROOT="${XDG_DATA_HOME:-$HOME/.local/share}"
STATE_ROOT="${XDG_STATE_HOME:-$HOME/.local/state}"
UPDATE_LOCK="$STATE_ROOT/ait-protocol/update.lock"
LOG_ROOT="${AIT_LOG_DIR:-/tmp}"
RUNTIME_TMP="${TMPDIR:-/tmp}"
PUBLIC_INSTALL='/bin/bash -c "$(curl -fsSL https://github.com/natewalton/ait-protocol/releases/latest/download/install.sh)"'
CLI_LINK="$(brew --prefix 2>/dev/null || true)/bin/ait"
SPARE_PIDS=''
PEER_TEST_OPTION=''
VERIFIED_PEER_HEAD=''
# shellcheck source=bin/lib-mcp-holders.sh
. "$REPO/bin/lib-mcp-holders.sh"

fail() {
  echo "error: $*" >&2
  exit 1
}

find_owned_cli() {
  [ -n "${CLI_LINK%/bin/ait}" ] || return 1
  [ -L "$CLI_LINK" ] || return 1
  [ "$(readlink "$CLI_LINK")" = "$REPO/ait" ]
}

check_peer_checkout() {
  local head="$1" status
  [ "$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null)" = "$REPO" ] &&
    [ "$(git -C "$REPO" rev-parse HEAD 2>/dev/null)" = "$head" ] ||
    fail 'peer test checkout identity changed or is unavailable'
  status="$(git -C "$REPO" status --porcelain --untracked-files=normal)" || fail 'could not read peer test checkout status'
  [ -z "$status" ] || fail 'peer test checkout has local changes; preserve them before uninstalling'
}

verify_peer_test_release() {
  local version="$1" head="$2" tag
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+-peer\.[1-9][0-9]*$ ]] ||
    fail '--remove-peer-test requires a peer prerelease checkout'
  check_peer_checkout "$head"
  tag="v$version"
  curl -q -fsS --max-time 15 "https://api.github.com/repos/natewalton/ait-protocol/releases/tags/$tag" |
    node -e '
      const [tag, commit] = process.argv.slice(1);
      const release = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
      if (release.tag_name !== tag || release.target_commitish !== commit ||
          release.draft !== false || release.prerelease !== true || release.immutable !== true) process.exit(1);
    ' "$tag" "$head" || fail "could not verify this checkout against the immutable peer release $tag"
  curl -q -fsS --max-time 15 "https://api.github.com/repos/natewalton/ait-protocol/commits/refs%2Ftags%2F$tag" |
    node -e '
      const commit = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
      if (commit.sha !== process.argv[1]) process.exit(1);
    ' "$head" || fail "published peer tag $tag could not be verified at the installed commit"
  VERIFIED_PEER_HEAD="$head"
}

preflight() {
  local head origin release_commit rows sessions version lock_pid=""
  case "$REPO" in ""|/|"$HOME") fail "refusing unsafe managed checkout path: $REPO" ;; esac
  [ -d "$INSTALL_ROOT" ] || fail "managed checkout not found: $INSTALL_ROOT"
  [ "$(cd -P "$INSTALL_ROOT" && pwd)" = "$REPO" ] ||
    fail "this is not the managed checkout at $INSTALL_ROOT"
  origin="$(git -C "$REPO" remote get-url origin 2>/dev/null || true)"
  [ "$origin" = "$EXPECTED_ORIGIN" ] || [ "$origin" = "$EXPECTED_ORIGIN.git" ] ||
    fail "checkout origin is not installer-owned: ${origin:-missing}"
  version="$(tr -d '[:space:]' < "$REPO/VERSION" 2>/dev/null || true)"
  head="$(git -C "$REPO" rev-parse HEAD 2>/dev/null || true)"
  [ -n "$version" ] && [[ "$head" =~ ^[0-9a-f]{40}$ ]] || fail 'cannot read the installed release identity'
  if [ -z "$PEER_TEST_OPTION" ]; then
    release_commit="$(git -C "$REPO" rev-parse "refs/ait-release/v$version^{commit}" 2>/dev/null || true)"
    [ "$release_commit" = "$head" ] ||
      fail "development or package-managed checkouts are not removed by ait uninstall"
  fi
  find_owned_cli || fail "installer-owned AIT CLI link was not found"
  for required in bin/uninstall-services.sh bin/stop-all.sh bin/install-skill.sh; do
    [ -x "$REPO/$required" ] || fail "required cleanup script is missing: $REPO/$required"
  done
  if [ -e "$UPDATE_LOCK" ]; then
    lock_pid="$(sed -n '1p' "$UPDATE_LOCK/pid" 2>/dev/null || true)"
    if [ -n "$lock_pid" ] && kill -0 "$lock_pid" 2>/dev/null; then
      fail "AIT update is active (pid $lock_pid); let it finish, then retry"
    fi
  fi
  rows="$(mcp_holders "$REPO")"
  sessions="$(mcp_session_pids "$rows")"
  [ -z "$sessions" ] || fail "active AIT harness session process(es):$sessions; exit them and retry"
  SPARE_PIDS="$(mcp_spare_pids "$rows")"
  if [ -n "$VERIFIED_PEER_HEAD" ]; then
    check_peer_checkout "$VERIFIED_PEER_HEAD"
  elif [ -n "$PEER_TEST_OPTION" ]; then
    verify_peer_test_release "$version" "$head"
  fi
}

confirm() {
  local answer=""
  trap 'echo; echo "Uninstall cancelled; nothing changed."; exit 130' INT TERM
  printf '%s\n' \
    'WARNING: this permanently deletes the AIT installation at:' \
    "  $REPO" \
    '' \
    'It also deletes AIT identities, state, sockets, PID files, logs, the owned CLI' \
    'and skill links, and the four com.ait.* launchd agents. This includes generated' \
    '.env secrets and checkout-local PDS/AppView data. No backup is created.' \
    '' \
    'It deletes the local PostgreSQL database plc_directory. It leaves project' \
    '.mcp.json entries and shared prerequisites such as Claude, Codex, Node,' \
    'PostgreSQL, Homebrew, and Git. In each initialized project, remove the preserved entry with:' \
    '  claude mcp remove ait-protocol --scope project' \
    '' \
    'Type exactly: uninstall AIT'
  if ! IFS= read -r answer || [ "$answer" != "uninstall AIT" ]; then
    trap - INT TERM
    echo "Uninstall cancelled; nothing changed."
    return 1
  fi
  trap - INT TERM
  return 0
}

remaining() {
  local target
  echo "Remaining AIT targets:" >&2
  for target in "$CLI_LINK" "$HOME/.claude/skills/delivery-coordination" \
    "$HOME/.agents/skills/delivery-coordination" "$DATA_ROOT/ait-mcp" \
    "$DATA_ROOT/ait-watcher" "$STATE_ROOT/ait-protocol" "$HOME/.ait" "$REPO"; do
    if [ -e "$target" ] || [ -L "$target" ]; then echo "  $target" >&2; fi
  done
  for target in "$HOME/Library/LaunchAgents"/com.ait.{plc,pds,appview,codex-appserver}.plist \
    "$LOG_ROOT"/ait-{plc,pds,appview,codex-appserver}.{pid,log,err} \
    "$RUNTIME_TMP"/ait-codex-sock.* "$RUNTIME_TMP"/ait-codex-log.* \
    "$RUNTIME_TMP"/ait-codex-tui-relay.*; do
    if [ -e "$target" ] || [ -L "$target" ]; then echo "  $target" >&2; fi
  done
}

step() {
  local label="$1"
  shift
  if ! "$@"; then
    echo "error: uninstall failed while $label" >&2
    remaining
    if [ -L "$CLI_LINK" ]; then
      echo "  recovery: ait uninstall${PEER_TEST_OPTION:+ $PEER_TEST_OPTION}" >&2
    else
      echo "  recovery: $PUBLIC_INSTALL" >&2
    fi
    exit 1
  fi
}

remove_runtime_files() {
  local target
  for target in "$LOG_ROOT"/ait-{plc,pds,appview,codex-appserver}.{pid,log,err} \
    "$RUNTIME_TMP"/ait-codex-sock.* "$RUNTIME_TMP"/ait-codex-log.* \
    "$RUNTIME_TMP"/ait-codex-tui-relay.*; do
    if [ -e "$target" ] || [ -L "$target" ]; then rm -rf "$target" || return 1; fi
  done
}

drop_installation_database() (
  if [ -n "$PEER_TEST_OPTION" ]; then
    # The test guide installs its own local database. Use the local default
    # socket even if this Terminal is configured to use another server.
    unset PGHOST PGHOSTADDR PGPORT PGSERVICE PGSERVICEFILE
  fi
  "$REPO/bin/install.sh" --drop-database
)

uninstall() {
  preflight
  confirm || return 0
  if [ -n "$PEER_TEST_OPTION" ]; then
    preflight
  fi

  step "removing AIT launchd agents" "$REPO/bin/uninstall-services.sh"
  step "stopping AIT processes" "$REPO/bin/stop-all.sh"
  step "deleting the PostgreSQL database plc_directory" drop_installation_database
  step "removing owned skill links" "$REPO/bin/install-skill.sh" --remove
  step "removing the AIT CLI link" rm "$CLI_LINK"
  step "removing AIT MCP identities" rm -rf "$DATA_ROOT/ait-mcp"
  step "removing the AIT terminal identity" rm -rf "$DATA_ROOT/ait-watcher"
  step "removing AIT state" rm -rf "$STATE_ROOT/ait-protocol"
  step "removing AIT sockets" rm -rf "$HOME/.ait"
  step "removing AIT PID files and logs" remove_runtime_files
  step "removing the managed checkout" rm -rf "$REPO"

  echo "AIT has been uninstalled."
  echo "The PostgreSQL database plc_directory was deleted."
  echo "Project .mcp.json entries and shared prerequisites were preserved."
  echo "Project cleanup: claude mcp remove ait-protocol --scope project"
  echo "Reinstall: $PUBLIC_INSTALL"
  if [ -n "$SPARE_PIDS" ]; then
    case "$SPARE_PIDS" in
      *\ *) echo "warning: idle Claude Code spares still run the removed checkout's MCP server." ;;
      *) echo "warning: an idle Claude Code spare still runs the removed checkout's MCP server." ;;
    esac
    echo "  Run: kill $SPARE_PIDS"
  fi
}

if [ "$#" -ne 0 ]; then
  if [ "$#" -ne 1 ] || [ "$1" != "--remove-peer-test" ]; then
    echo 'Usage: ait uninstall [--remove-peer-test]' >&2
    exit 2
  fi
  PEER_TEST_OPTION="$1"
fi

uninstall
