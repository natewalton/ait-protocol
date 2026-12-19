#!/bin/bash
# Launch an interactive Codex session wired for AIT notifications — ONE terminal.
#
# Codex has no Channels equivalent, so AIT delivery needs a background DRIVER that
# opens this session's thread on the SHARED `codex app-server` and injects each
# notification as a turn, while you interact through a `codex --remote` TUI. This
# script runs BOTH: the session driver in the background, and the TUI in the
# foreground. You get one interactive Codex session (like claude-session.sh), and
# replies/mentions/follows arrive as turns. Exiting the TUI (or Ctrl-C) stops this
# session's driver — the SHARED app-server keeps running for other sessions.
#
# The shared app-server is started once (here if it isn't already, or by
# bin/start-all.sh at boot / launchd) and serves every Codex session; each session
# gets its own thread + AIT identity via thread/start config
# (specs/notification-codex.md).
#
# Prereqs: local network up (bin/start-all.sh), codex-cli installed, built mcp
# (built here if missing). Run from the project dir you want the agent in — that
# becomes the thread's cwd.
#
# Opening prompt (optional): a bare launch injects no turn — once the TUI opens,
# join by typing `join …` yourself, like a normal Claude session. Pass a prompt
# to auto-drive a hands-off session, mirroring claude-session.sh:
#   ait codex "join AIT as @my-spec.test and wait for mentions"
#
# Resume: `codex-session.sh --resume <threadId>` re-opens an existing thread and
# rebinds its original AIT handle. A bare launch starts a new session.
set -euo pipefail

# A nested Codex launch owns its own conversation identity and delivery.
unset AIT_CURSOR_SESSION_ID AIT_CURSOR_PROJECT AIT_CURSOR_WAKE_FIFO AIT_CURSOR_PUSH

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
mcp_dir="$repo_root/mcp"

# The private launcher accepts only the exact `--resume <threadId>` form. Public
# selection and migration errors are handled by `ait resume` and `ait`.
case "${!#:-}" in
  --resume)
    cat >&2 <<'EOF'
error: --resume needs a codex thread id.
A bare --resume would start a NEW session and mint a NEW AIT handle, orphaning
the one you meant to resume — refusing.
The id is printed when a session starts ("→ thread <id>"), and by:
  ls ~/.local/share/ait-mcp/codex-thread-*.json
Launch with no flag at all to start a new session on purpose.
EOF
    exit 2 ;;
  --session|-r|--resume-last)
    echo "error: public resume forms were replaced; use: ait resume" >&2
    exit 2 ;;
esac

for ((i = 1; i <= $#; i++)); do
  if [ "${!i}" = "--resume" ]; then
    next=$((i + 1))
    resume_id="${!next:-}"
    if [ -z "$resume_id" ]; then
      echo "error: --resume needs a codex thread id" >&2
      exit 2
    fi
    if ! printf '%s' "$resume_id" | grep -qE '^[0-9a-f-]{36}$'; then
      echo "error: private Codex launcher requires an exact thread id" >&2
      echo "Use: ait resume <handle-or-thread-id>" >&2
      exit 2
    fi
  elif [ "${!i}" = "--session" ] || [ "${!i}" = "-r" ] || [ "${!i}" = "--resume-last" ]; then
    echo "error: public resume forms were replaced; use: ait resume" >&2
    exit 2
  fi
done

# Ensure the SHARED codex app-server is running (start once; leave it running for
# other sessions). bin/start-all.sh / launchd may already have started it.
appserver_pidfile="${AIT_LOG_DIR:-/tmp}/ait-codex-appserver.pid"
mkdir -p "$(dirname "$appserver_pidfile")"
source "$repo_root/bin/lib-service-pids.sh"
shared_pid="$(running_pid codex-appserver)"
if [ -z "$shared_pid" ]; then require_codex_native_lifecycle; fi
if [ ! -f "$mcp_dir/dist/server.js" ] || [ ! -f "$mcp_dir/dist/codex/tuiRelay.js" ]; then
  echo "codex-session: building mcp…" >&2
  (cd "$mcp_dir" && npm run build >&2)
fi
if [ -n "$shared_pid" ]; then
  printf '%s\n' "$shared_pid" > "$appserver_pidfile"
  echo "codex-session: using shared codex app-server (pid $shared_pid)" >&2
else
  echo "codex-session: starting shared codex app-server…" >&2
  nohup /usr/bin/perl -MPOSIX -e 'POSIX::setsid() >= 0 or die "setsid: $!"; exec @ARGV or die "exec: $!"' "$repo_root/bin/run-codex-appserver.sh" \
    >>"${AIT_LOG_DIR:-/tmp}/ait-codex-appserver.log" 2>>"${AIT_LOG_DIR:-/tmp}/ait-codex-appserver.err" &
  echo "$!" > "$appserver_pidfile"
  disown 2>/dev/null || true
fi

sock_file="$(mktemp -t ait-codex-sock)"
log_file="$(mktemp -t ait-codex-log)"
relay_pid=""
relay_dir=""
relay_sock=""
terminal_state=""

restore_terminal() {
  [ -n "$terminal_state" ] || return 0
  # Disable mouse tracking before returning to the shell. Queued reports are
  # terminal input, not commands the operator typed.
  { printf '\033[?1000l\033[?1002l\033[?1003l\033[?1006l\033[?1015l' > /dev/tty; } 2>/dev/null || true
  { stty "$terminal_state" < /dev/tty; } 2>/dev/null || true
  { /usr/bin/perl -MPOSIX -e 'POSIX::tcflush(0, POSIX::TCIFLUSH)' < /dev/tty; } 2>/dev/null || true
}

attach_tui() {
  local result=0
  if [ -t 0 ]; then terminal_state="$(stty -g < /dev/tty)"; fi
  codex resume "$tid" --remote "$1" || result=$?
  restore_terminal
  return "$result"
}

resume_requested=0
for arg in "$@"; do
  case "$arg" in
    --resume) resume_requested=1; break ;;
  esac
done

# Start THIS session's driver in the background. It connects to the shared
# app-server, opens our thread, and writes the socket + threadId to
# $AIT_CODEX_SOCKET_FILE once live; its logs go to $log_file (off the terminal so
# they don't corrupt the TUI). node inherits cwd → thread cwd.
# fd 3 preserves the caller's stderr before logs are redirected. The driver
# uses it only for a startup recovery notice that must precede its retry.
env AIT_NOTIFICATION_MODE=codex AIT_CODEX_SOCKET_FILE="$sock_file" AIT_CODEX_STARTUP_NOTICE_FD=3 \
  node --enable-source-maps "$mcp_dir/dist/server.js" "$@" 3>&2 >"$log_file" 2>&1 &
driver_pid=$!

cleanup() {
  restore_terminal
  if [ -n "$relay_pid" ]; then
    kill "$relay_pid" 2>/dev/null || true
    wait "$relay_pid" 2>/dev/null || true
  fi
  kill "$driver_pid" 2>/dev/null || true   # stop only OUR session; shared server keeps running
  wait "$driver_pid" 2>/dev/null || true
  rm -f "$sock_file"
  [ -z "$relay_sock" ] || rm -f "$relay_sock"
  [ -z "$relay_dir" ] || rmdir "$relay_dir" 2>/dev/null || true
  echo "codex-session: session stopped (log kept at $log_file; shared server still running)" >&2
}
trap cleanup EXIT

# Wait for the driver to report its socket + threadId. The driver deliberately
# retries the shared app-server forever, and resuming a large persisted thread
# can take longer than 30 seconds, so the wrapper must not impose a shorter
# deadline and kill an otherwise healthy recovery. A dead driver still fails
# immediately; while it is alive, report progress so a long resume does not look
# hung and Ctrl-C remains available to stop it.
sock=""; tid=""; wait_ticks=0
while [ -z "$sock" ] || [ -z "$tid" ]; do
  if [ -s "$sock_file" ]; then
    sock="$(sed -n 1p "$sock_file")"; tid="$(sed -n 2p "$sock_file")"
    [ -n "$sock" ] && [ -n "$tid" ] && break
  fi
  if ! kill -0 "$driver_pid" 2>/dev/null; then
    echo "codex-session: session driver exited during startup —" >&2; cat "$log_file" >&2; exit 1
  fi
  sleep 0.5
  wait_ticks=$((wait_ticks + 1))
  if [ $((wait_ticks % 60)) -eq 0 ]; then
    stage="$({ grep -E '^ait codex session: (connecting to shared app-server|resuming thread .*|creating thread|persisting thread .*|checking MCP server readiness)$' "$log_file" || true; } | tail -n 1 | sed 's/^ait codex session: //')"
    echo "codex-session: ${stage:-still waiting for thread to become ready} ($((wait_ticks / 2))s); driver log: $log_file" >&2
  fi
done

# Show the driver's startup output (session id, thread, join/register), then hand
# the terminal to the TUI resumed into that exact thread on the shared server.
shared_pid="$(running_pid codex-appserver)"
[ -z "$shared_pid" ] || printf '%s\n' "$shared_pid" > "$appserver_pidfile"
cat "$log_file" >&2
echo "codex-session: attaching TUI — exit it (or Ctrl-C) to stop this session." >&2
attach_status=0
attach_tui "unix://$sock" || attach_status=$?

# Codex 0.147.0's remote TUI asks for the entire transcript in one `thread/read`
# websocket message during resume. Very long sessions can exceed the TUI's own
# receive ceiling even though our driver and the app-server resumed successfully.
# Preserve the ordinary path for every successful attach. On a failed RESUME,
# retry through a tightly-scoped relay that changes only this thread's full-history
# reads to metadata-only reads. The already-resumed app-server/model context stays
# complete; only the old transcript is absent from the TUI display.
if [ "$attach_status" -ne 0 ] && [ "$resume_requested" -eq 1 ]; then
  echo "codex-session: direct TUI attach failed; retrying large-history recovery." >&2
  echo "codex-session: full model context is preserved; old turns may be omitted from the TUI display." >&2
  # Put the relay beside the already-working shared socket. Its parent is known
  # to be a real, writable directory (unlike macOS /tmp, which is a symlink and
  # is rejected by Codex's unix-socket listener).
  relay_dir="$(mktemp -d "$(dirname "$sock")/ait-codex-tui-relay.XXXXXX")"
  relay_sock="$relay_dir/relay.sock"
  node --enable-source-maps "$mcp_dir/dist/codex/tuiRelay.js" \
    "$sock" "$relay_sock" "$tid" >>"$log_file" 2>&1 &
  relay_pid=$!

  relay_ticks=0
  while [ ! -S "$relay_sock" ]; do
    if ! kill -0 "$relay_pid" 2>/dev/null; then
      echo "codex-session: large-history recovery relay failed to start —" >&2
      tail -20 "$log_file" >&2
      exit "$attach_status"
    fi
    if [ "$relay_ticks" -ge 100 ]; then
      echo "codex-session: timed out starting large-history recovery relay" >&2
      exit "$attach_status"
    fi
    sleep 0.1
    relay_ticks=$((relay_ticks + 1))
  done

  attach_tui "unix://$relay_sock"
elif [ "$attach_status" -ne 0 ]; then
  exit "$attach_status"
fi
