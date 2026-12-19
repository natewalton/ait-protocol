#!/bin/bash
# Open the stock Grok terminal without sharing AIT identities across launches.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd -P)"
grok_command="$(command -v grok)" || { echo "error: install Grok Build 2.0.25" >&2; exit 1; }
grok_home="${GROK_HOME:-$HOME/.grok}"
hook_path="$grok_home/hooks/ait-protocol.json"
server_path="$repo/mcp/dist/server.js"
mcp_env=(AIT_CURSOR_SESSION_ID AIT_CURSOR_PROJECT AIT_CURSOR_WAKE_FIFO PDS_URL APPVIEW_DID XDG_DATA_HOME)

case "$("$grok_command" --version)" in
  "grok 2.0.25"|"grok 2.0.25 "*) ;;
  *)
    echo "error: AIT Cursor support has been verified with Grok Build 2.0.25; install that version and retry" >&2
    exit 1
    ;;
esac

hook_command="$(printf '/bin/bash %q' "$repo/bin/cursor-identity-hook.sh")"
hook_contents="$(node -e '
  const hook = { type: "command", command: process.argv[1], timeout: 5, failClosed: true };
  console.log(JSON.stringify({ hooks: { PreToolUse: [{ matcher: "^ait-protocol__", hooks: [hook] }] } }, null, 2));
' "$hook_command")"

mcp_config_state() {
  local name
  local probes=()
  for name in "${mcp_env[@]}"; do probes+=("$name=ait-config-check-$name"); done
  env "${probes[@]}" "$grok_command" --no-auto-update mcp list --json | node -e '
    const fs = require("node:fs");
    const [server, ...keys] = process.argv.slice(1);
    const entries = JSON.parse(fs.readFileSync(0, "utf8")).filter(entry => entry.name === "ait-protocol");
    const [entry] = entries;
    const expectedEnv = Object.fromEntries(keys.map(key => [key, "ait-config-check-" + key]));
    const ready = entries.length === 1 && entry.scope === "user" && entry.enabled === true &&
      entry.command === "node" && JSON.stringify(entry.args) === JSON.stringify(["--enable-source-maps", server]) &&
      Object.keys(entry.env ?? {}).length === keys.length &&
      Object.entries(expectedEnv).every(([key, value]) => entry.env[key] === value);
    console.log(ready ? "ready" : entries.length === 0 ? "missing" : "conflict");
  ' "$server_path" "${mcp_env[@]}"
}

hook_config_matches() {
  [ -f "$hook_path" ] && [ ! -L "$hook_path" ] &&
    [ "$(cat "$hook_path")" = "$hook_contents" ]
}

configure() {
  local state name backup
  local native_args=()
  state="$(mcp_config_state)" || return 1
  if [ "$state" = "conflict" ]; then
    echo "error: conflicting ait-protocol entry in Grok; inspect it with grok mcp list" >&2
    return 1
  fi
  if [ -e "$hook_path" ] || [ -L "$hook_path" ]; then
    hook_config_matches || { echo "error: conflicting Grok hook at $hook_path" >&2; return 1; }
  else
    mkdir -p -- "$(dirname "$hook_path")" || return 1
    (umask 077; set -o noclobber; printf '%s\n' "$hook_contents" > "$hook_path") || return 1
  fi
  if [ "$state" = "missing" ]; then
    if [ -f "$grok_home/config.toml" ]; then
      backup="$(mktemp "$grok_home/config.toml.ait-backup.XXXXXX")" || return 1
      cat "$grok_home/config.toml" > "$backup" || return 1
      echo "Backed up Grok's user configuration to $backup"
    fi
    for name in "${mcp_env[@]}"; do native_args+=(--env "$name=\${$name}"); done
    "$grok_command" --no-auto-update mcp add --scope user "${native_args[@]}" \
      ait-protocol -- node --enable-source-maps "$server_path" || return 1
  fi
  [ "$(mcp_config_state)" = "ready" ] || { echo "error: Grok did not load the AIT user entry" >&2; return 1; }
  echo "AIT is enabled for Grok Build. Run ait cursor from a project you trust in Grok."
}

if [ "${1:-}" = "--configure" ]; then
  [ "$#" -eq 1 ] || exit 2
  configure
  exit
fi

if ! hook_config_matches || [ "$(mcp_config_state)" != "ready" ]; then
  echo "error: AIT's Grok hook and user entry must be active; run ait init --cursor" >&2
  exit 1
fi
# Grok can defer user hooks until the current folder is trusted. In that state
# a launch must not supply an AIT binding to a daemon that may skip the hook.
if ! "$grok_command" --no-auto-update inspect --json | node -e '
  const fs = require("node:fs");
  const config = JSON.parse(fs.readFileSync(0, "utf8"));
  const hook = config.hooks?.some(entry => entry.event === "pre_tool_use" &&
    entry.source?.type === "user" && entry.matcher === "^ait-protocol__" && entry.target === process.argv[1]);
  if (config.projectTrusted !== true || !hook) process.exit(1);
' "$hook_command"; then
  echo "error: Grok must trust this project and load the AIT chat hook; open Grok here to review trust, then retry" >&2
  exit 1
fi

resume=0
prompt=""
if [ "${1:-}" = "--resume" ]; then
  [ "$#" -eq 2 ] || exit 2
  uuid="$2"
  resume=1
  native_args=(--resume "$uuid")
else
  [ "$#" -le 1 ] || exit 2
  prompt="${1:-}"
  uuid="$(node -e 'console.log(require("node:crypto").randomUUID())')"
  native_args=(--session-id "$uuid")
fi

if [[ ! "$uuid" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
  echo "error: invalid Grok chat UUID" >&2
  exit 2
fi

unset AIT_SESSION_ID CLAUDE_CODE_SESSION_ID AIT_NOTIFICATION_MODE AIT_MCP_TEST_SESSION_ID AIT_JOIN_DELIVERY
export AIT_CURSOR_SESSION_ID="$uuid"
export AIT_CURSOR_PROJECT="$(pwd -P)"
export AIT_CURSOR_WAKE_FIFO=""
export PDS_URL="${PDS_URL:-http://localhost:2583}"
export APPVIEW_DID="${APPVIEW_DID:-did:plc:aitappview000000000001}"
export XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"

wake_dir=""
cleanup() {
  if [ -n "$wake_dir" ]; then
    rm -f -- "$wake_dir/inbox"
    rmdir -- "$wake_dir" 2>/dev/null || true
  fi
}
trap cleanup EXIT

if [ "${AIT_CURSOR_PUSH:-}" != "off" ]; then
  if wake_dir="$(mktemp -d "${TMPDIR:-/tmp}/ait-cursor.XXXXXX")" &&
     mkfifo -m 600 "$wake_dir/inbox"; then
    export AIT_CURSOR_WAKE_FIFO="$wake_dir/inbox"
    printf -v watch_command 'while /bin/cat %q; do :; done' "$AIT_CURSOR_WAKE_FIFO"
    if [ "$resume" -eq 1 ]; then
      prompt="Restore AIT inbox wake for this existing chat."
    elif [ -n "$prompt" ]; then
      prompt="$prompt"$'\n\n'"After the request above, set up AIT inbox wake."
    else
      prompt="Set up AIT inbox wake. Ask the user for a handle before joining an AIT account."
    fi
    prompt="$prompt"$'\n\n'"Run exactly one background Shell task: $watch_command. Use block_until_ms=40 and notify_on_output matching AIT_INBOX_WAKE. Keep the task running. Immediately after starting it, call AIT listNotifications if this chat has joined. On each later AIT_INBOX_WAKE, call AIT listNotifications to check for new targeted messages. A wake means check the inbox. If the task cannot start, report that automatic wake is unavailable and use the manual AIT inbox. Do not poll or start a second watcher."
    echo "AIT automatic inbox wake uses one startup model turn."
  else
    echo "AIT automatic inbox wake is unavailable. Use the manual AIT inbox." >&2
  fi
fi
if [ -n "$prompt" ]; then
  "$grok_command" --no-auto-update --no-leader "${native_args[@]}" -- "$prompt"
else
  "$grok_command" --no-auto-update --no-leader "${native_args[@]}"
fi
