#!/bin/bash
# Isolated behavioral checks for `ait uninstall`.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/ait-uninstall-test.XXXXXX")"
TEST_ROOT="$(cd -P "$TEST_ROOT" && pwd)"
SHIMS="$TEST_ROOT/shims"
PG_PREFIX="$TEST_ROOT/postgresql"
PASS=0

cleanup() {
  chmod -R u+w "$TEST_ROOT" 2>/dev/null || true
  rm -rf "$TEST_ROOT"
}
trap cleanup EXIT INT TERM

fail() { echo "not ok: $*" >&2; exit 1; }
pass() { PASS=$((PASS + 1)); echo "ok $PASS - $*"; }
contains() { printf '%s' "$1" | grep -Fq "$2" || fail "$3: missing '$2'"; }
absent() { [ ! -e "$1" ] && [ ! -L "$1" ] || fail "$2: still present: $1"; }
present() { [ -e "$1" ] || [ -L "$1" ] || fail "$2: missing: $1"; }

mkdir -p "$SHIMS" "$PG_PREFIX/bin"
for command_name in lsof pgrep; do
  printf '#!/bin/bash\nexit 1\n' > "$SHIMS/$command_name"
  chmod +x "$SHIMS/$command_name"
done
printf '#!/bin/bash\nexit 0\n' > "$SHIMS/launchctl"
cat > "$SHIMS/brew" <<'EOF'
#!/bin/bash
if [ "$*" = "--prefix postgresql@17" ]; then printf '%s\n' "$AIT_TEST_PG_PREFIX"
elif [ "$*" = "--prefix" ]; then printf '%s\n' "$AIT_TEST_BREW_PREFIX"
else exit 2; fi
EOF
# The process table the holder check reads. Only the -ax listing is answered
# from the fixture, so any other ps caller still sees real processes.
cat > "$SHIMS/ps" <<'EOF'
#!/bin/bash
case "$1" in
  -ax) [ -z "${AIT_TEST_PS_OUTPUT:-}" ] || { printf '%s\n' "$AIT_TEST_PS_OUTPUT"; exit 0; } ;;
esac
exec /bin/ps "$@"
EOF
cat > "$SHIMS/rm" <<'EOF'
#!/bin/bash
for arg in "$@"; do
  if [ -n "${AIT_TEST_RM_FAIL_ON:-}" ] && [ "$arg" = "$AIT_TEST_RM_FAIL_ON" ]; then exit 1; fi
done
exec /bin/rm "$@"
EOF
cat > "$PG_PREFIX/bin/dropdb" <<'EOF'
#!/bin/bash
[ "$*" = "--if-exists plc_directory" ] || exit 2
[ -z "${PGHOST:-}${PGHOSTADDR:-}${PGPORT:-}${PGSERVICE:-}${PGSERVICEFILE:-}" ] || exit 2
rm -f "$AIT_TEST_DB"
EOF
chmod +x "$SHIMS/launchctl" "$SHIMS/brew" "$SHIMS/ps" "$SHIMS/rm" "$PG_PREFIX/bin/dropdb"
cat > "$SHIMS/curl" <<'EOF'
#!/bin/bash
case "$*" in
  "-q -fsS --max-time 15 https://api.github.com/repos/natewalton/ait-protocol/releases/tags/$AIT_TEST_PEER_TAG")
    cat "$AIT_TEST_PEER_JSON" ;;
  "-q -fsS --max-time 15 https://api.github.com/repos/natewalton/ait-protocol/commits/refs%2Ftags%2F$AIT_TEST_PEER_TAG")
    printf '{"sha":"%s"}\n' "$AIT_TEST_PEER_COMMIT" ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$SHIMS/curl"
ln -s "$(command -v node)" "$SHIMS/node"
TEST_PATH="$SHIMS:/usr/bin:/bin:/usr/sbin:/sbin"

make_fixture() {
  local name="$1"
  FX_HOME="$TEST_ROOT/$name/home"
  FX_REPO="$FX_HOME/.local/share/ait-protocol"
  FX_DATA="$FX_HOME/data"
  FX_STATE="$FX_HOME/state"
  FX_LOGS="$FX_HOME/logs"
  FX_RUNTIME="$FX_HOME/runtime"
  FX_CLI="$FX_HOME/homebrew/bin/ait"
  FX_PROJECT="$FX_HOME/project"
  FX_DB="$FX_HOME/postgres/plc_directory"
  FX_OTHER_DB="$FX_HOME/postgres/unrelated_database"
  mkdir -p "$FX_HOME" "$(dirname "$FX_REPO")"
  git clone -q "$ROOT" "$FX_REPO"
  git -C "$FX_REPO" remote set-url origin https://github.com/natewalton/ait-protocol
  cp "$ROOT/ait" "$FX_REPO/ait"
  cp "$ROOT/VERSION" "$FX_REPO/VERSION"
  cp "$ROOT/bin/install.sh" "$FX_REPO/bin/install.sh"
  cp "$ROOT/bin/uninstall.sh" "$FX_REPO/bin/uninstall.sh"
  cp "$ROOT/bin/lib-mcp-holders.sh" "$FX_REPO/bin/lib-mcp-holders.sh"
  chmod +x "$FX_REPO/ait" "$FX_REPO/bin/install.sh" "$FX_REPO/bin/uninstall.sh"
  cat > "$FX_REPO/bin/stop-all.sh" <<'EOF'
#!/bin/bash
if [ -n "${AIT_TEST_STOP_RECORD:-}" ]; then printf '%s\n' "$AIT_TEST_PROCESS_STATE" > "$AIT_TEST_STOP_RECORD"; fi
EOF
  chmod +x "$FX_REPO/bin/stop-all.sh"
  git -C "$FX_REPO" update-ref "refs/ait-release/v$(tr -d '[:space:]' < "$FX_REPO/VERSION")" HEAD
  mkdir -p "$FX_HOME/homebrew/bin" "$FX_HOME/.claude/skills" "$FX_HOME/.agents/skills" \
    "$FX_DATA/ait-mcp" "$FX_DATA/ait-watcher" "$FX_STATE/ait-protocol" \
    "$FX_HOME/.ait" "$FX_LOGS" "$FX_RUNTIME" "$FX_PROJECT" "$(dirname "$FX_DB")" \
    "$FX_HOME/Library/LaunchAgents"
  FX_REPO_REAL="$(cd "$FX_REPO" && pwd -P)"
  ln -s "$FX_REPO_REAL/ait" "$FX_CLI"
  ln -s "$FX_REPO/.agents/skills/delivery-coordination" "$FX_HOME/.claude/skills/delivery-coordination"
  ln -s "$FX_REPO/.agents/skills/delivery-coordination" "$FX_HOME/.agents/skills/delivery-coordination"
  touch "$FX_DATA/ait-mcp/identity.json" "$FX_DATA/ait-watcher/identity.json" \
    "$FX_STATE/ait-protocol/stale" "$FX_HOME/.ait/codex-shared.sock" \
    "$FX_LOGS/ait-plc.log" "$FX_LOGS/ait-pds.pid" "$FX_RUNTIME/ait-codex-sock.test" \
    "$FX_RUNTIME/ait-codex-log.test" "$FX_DB" "$FX_OTHER_DB"
  printf '{"mcpServers":{"ait-protocol":{}}}\n' > "$FX_PROJECT/.mcp.json"
  touch "$FX_HOME/Library/LaunchAgents/com.ait.plc.plist" \
    "$FX_HOME/Library/LaunchAgents/com.ait.codex-appserver.plist" \
    "$FX_HOME/Library/LaunchAgents/foreign.plist"
}

run_uninstall() {
  local input="$1"
  shift
  set +e
  OUTPUT="$(printf '%b' "$input" | env PATH="$TEST_PATH" HOME="$FX_HOME" \
    TMPDIR="$FX_RUNTIME" \
    XDG_DATA_HOME="$FX_DATA" XDG_STATE_HOME="$FX_STATE" \
    AIT_LOG_DIR="$FX_LOGS" AIT_TEST_DB="$FX_DB" AIT_TEST_PG_PREFIX="$PG_PREFIX" \
    AIT_TEST_BREW_PREFIX="$FX_HOME/homebrew" "$@" "$FX_REPO/bin/uninstall.sh" 2>&1)"
  STATUS=$?
  set -e
}

make_peer_test_fixture() {
  make_fixture "$1"
  FX_TAG="v$(tr -d '[:space:]' < "$FX_REPO/VERSION")"
  FX_JSON="$FX_HOME/peer-release.json"
  git -C "$FX_REPO" update-ref -d "refs/ait-release/$FX_TAG"
  git -C "$FX_REPO" add -- ait VERSION bin/install.sh bin/uninstall.sh bin/lib-mcp-holders.sh bin/stop-all.sh
  git -C "$FX_REPO" -c user.name='Fixture' -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -q -m 'Fixture peer prerelease'
  FX_HEAD="$(git -C "$FX_REPO" rev-parse HEAD)"
  printf '{"tag_name":"%s","target_commitish":"%s","draft":false,"prerelease":true,"immutable":true}\n' \
    "$FX_TAG" "$FX_HEAD" > "$FX_JSON"
}

run_peer_cli() {
  local input="$1" when="${2:-}"
  set +e
  OUTPUT="$(env -i PATH="$TEST_PATH" HOME="$FX_HOME" TMPDIR="$FX_RUNTIME" \
    XDG_DATA_HOME="$FX_DATA" XDG_STATE_HOME="$FX_STATE" AIT_LOG_DIR="$FX_LOGS" \
    AIT_TEST_DB="$FX_DB" AIT_TEST_PG_PREFIX="$PG_PREFIX" AIT_TEST_BREW_PREFIX="$FX_HOME/homebrew" \
    AIT_TEST_PEER_TAG="$FX_TAG" AIT_TEST_PEER_JSON="$FX_JSON" AIT_TEST_CLI="$FX_CLI" \
    AIT_TEST_PEER_COMMIT="${FX_REMOTE_HEAD:-$FX_HEAD}" \
    PGHOST=elsewhere.invalid PGHOSTADDR=192.0.2.1 PGPORT=6543 PGSERVICE=other PGSERVICEFILE=/missing \
    AIT_TEST_PEER_README="$FX_REPO/README.md" AIT_TEST_CONFIRM="$input" AIT_TEST_CHANGE_AT_PROMPT="$when" \
    /usr/bin/expect -c '
      set timeout 10
      spawn -noecho $env(AIT_TEST_CLI) uninstall --remove-peer-test
      expect {
        -exact "Type exactly: uninstall AIT" {
          switch $env(AIT_TEST_CHANGE_AT_PROMPT) {
            dirty {
              set file [open $env(AIT_TEST_PEER_README) a]
              puts $file "changed while waiting for confirmation"
              close $file
            }
            update {
              set lock "$env(XDG_STATE_HOME)/ait-protocol/update.lock"
              file mkdir $lock
              set file [open "$lock/pid" w]
              puts $file [pid]
              close $file
            }
          }
          send -- "$env(AIT_TEST_CONFIRM)\r"
          exp_continue
        }
        timeout { exit 91 }
        eof {}
      }
      exit [lindex [wait] 3]
    ' 2>&1)"
  STATUS=$?
  set -e
}

help_output="$($ROOT/ait uninstall --help)"
contains "$help_output" 'Usage: ait uninstall [--remove-peer-test]' "uninstall help"
contains "$($ROOT/ait help uninstall)" 'no backup' "help topic"
set +e
invalid_output="$($ROOT/ait uninstall extra 2>&1)"; invalid_status=$?
set -e
[ "$invalid_status" -eq 2 ] || fail "invalid arguments exited $invalid_status"
contains "$invalid_output" 'Run: ait help' "invalid arguments"
pass "help and invalid arguments"

make_fixture cancel
run_uninstall 'not this\n'
[ "$STATUS" -eq 0 ] || fail "wrong confirmation exited $STATUS: $OUTPUT"
contains "$OUTPUT" 'nothing changed' "wrong confirmation"
present "$FX_REPO" "wrong confirmation"
run_uninstall ''
[ "$STATUS" -eq 0 ] || fail "EOF cancellation exited $STATUS"
present "$FX_CLI" "EOF cancellation"
pass "wrong input and EOF cancel before mutation"

make_fixture signal
signal_fifo="$FX_RUNTIME/uninstall-signal.fifo"
output_fifo="$FX_RUNTIME/uninstall-output.fifo"
mkfifo "$signal_fifo"
mkfifo "$output_fifo"
exec 3<> "$signal_fifo"
exec 5<> "$output_fifo"
env PATH="$TEST_PATH" HOME="$FX_HOME" XDG_DATA_HOME="$FX_DATA" \
  TMPDIR="$FX_RUNTIME" XDG_STATE_HOME="$FX_STATE" AIT_LOG_DIR="$FX_LOGS" AIT_TEST_DB="$FX_DB" \
  AIT_TEST_PG_PREFIX="$PG_PREFIX" AIT_TEST_BREW_PREFIX="$FX_HOME/homebrew" \
  "$FX_REPO/bin/uninstall.sh" <&3 >&5 2>&1 &
signal_pid=$!
exec 3>&-
exec 5>&-
exec 4< "$output_fifo"
signal_output=""
while IFS= read -r signal_line <&4; do
  signal_output+="$signal_line"$'\n'
  if [[ "$signal_line" == *"Type exactly: uninstall AIT"* ]]; then
    kill -TERM "$signal_pid"
  fi
done
set +e
wait "$signal_pid"
signal_status=$?
set -e
exec 4>&-
[ "$signal_status" -eq 130 ] || fail "confirmation interrupt did not exit 130: $signal_output"
contains "$signal_output" 'nothing changed' "confirmation interrupt"
present "$FX_REPO" "confirmation interrupt"
pass "interrupt cancels at the confirmation event"

make_fixture development
git -C "$FX_REPO" update-ref -d "refs/ait-release/v$(tr -d '[:space:]' < "$FX_REPO/VERSION")"
run_uninstall 'uninstall AIT\n'
[ "$STATUS" -eq 1 ] || fail "development checkout exited $STATUS"
contains "$OUTPUT" 'development or package-managed' "development checkout"
present "$FX_REPO" "development checkout"

make_fixture foreign_cli
/bin/rm "$FX_CLI"
ln -s "$FX_HOME/foreign-ait" "$FX_CLI"
run_uninstall 'uninstall AIT\n'
[ "$STATUS" -eq 1 ] || fail "foreign CLI exited $STATUS"
contains "$OUTPUT" 'installer-owned AIT CLI link was not found' "foreign CLI"
present "$FX_CLI" "foreign CLI"
pass "release and CLI ownership fail closed"

make_peer_test_fixture peer_success
run_peer_cli cancel
[ "$STATUS" -eq 0 ] || fail "peer test cancellation exited $STATUS: $OUTPUT"
contains "$OUTPUT" 'nothing changed' "peer test cancellation"
present "$FX_DB" "peer test cancellation"
if git -C "$FX_REPO" show-ref --quiet --verify "refs/ait-release/$FX_TAG"; then
  fail 'peer test cancellation registered an installer release'
fi
run_peer_cli 'uninstall AIT'
[ "$STATUS" -eq 0 ] || fail "peer test uninstall exited $STATUS: $OUTPUT"
contains "$OUTPUT" 'AIT has been uninstalled' "peer test success"
contains "$OUTPUT" 'releases/latest/download/install.sh' "separate stable installer instructions"
absent "$FX_REPO" "peer test cleanup only"
absent "$FX_DB" "peer test AIT database"
present "$FX_OTHER_DB" "peer test unrelated database"
present "$FX_PROJECT/.mcp.json" "peer test project config"
pass "public peer test uninstall verifies an unmarked release, confirms cleanup and prints reinstall instructions"

make_peer_test_fixture peer_refusal
trusted_json="$(cat "$FX_JSON")"
for mismatch in commit prerelease immutable draft tag unavailable; do
  if [ "$mismatch" = unavailable ]; then
    /bin/rm -f "$FX_JSON"
  else
    node -e '
      const [json, mismatch] = process.argv.slice(1), release = JSON.parse(json);
      const changes = { commit: ["target_commitish", "a".repeat(40)], prerelease: ["prerelease", false],
        immutable: ["immutable", false], draft: ["draft", true], tag: ["tag_name", "v0.0.0-peer.1"] };
      const [field, value] = changes[mismatch];
      release[field] = value;
      console.log(JSON.stringify(release));
    ' "$trusted_json" "$mismatch" > "$FX_JSON"
  fi
  run_peer_cli 'uninstall AIT'
  [ "$STATUS" -eq 1 ] || fail "peer test $mismatch exited $STATUS: $OUTPUT"
  contains "$OUTPUT" 'could not verify this checkout against the immutable peer release' "peer test $mismatch"
  present "$FX_DB" "peer test $mismatch"
done
printf '%s\n' "$trusted_json" > "$FX_JSON"
FX_REMOTE_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
run_peer_cli 'uninstall AIT'
unset FX_REMOTE_HEAD
[ "$STATUS" -eq 1 ] || fail "moved peer tag exited $STATUS: $OUTPUT"
contains "$OUTPUT" 'could not be verified at the installed commit' "moved peer tag"
present "$FX_DB" "moved peer tag"

git -C "$FX_REPO" config status.showUntrackedFiles no
printf 'local notes\n' > "$FX_REPO/untracked-test-notes"
run_peer_cli 'uninstall AIT'
[ "$STATUS" -eq 1 ] || fail "dirty peer test exited $STATUS: $OUTPUT"
contains "$OUTPUT" 'checkout has local changes' "dirty peer test"
present "$FX_DB" "dirty peer test"
/bin/rm "$FX_REPO/untracked-test-notes"

run_peer_cli 'uninstall AIT' update
[ "$STATUS" -eq 1 ] || fail "update during prompt exited $STATUS: $OUTPUT"
contains "$OUTPUT" 'AIT update is active' "update during prompt"
present "$FX_DB" "update during prompt"
/bin/rm -r "$FX_STATE/ait-protocol/update.lock"

run_peer_cli 'uninstall AIT' dirty
[ "$STATUS" -eq 1 ] || fail "changed peer checkout exited $STATUS: $OUTPUT"
contains "$OUTPUT" 'checkout has local changes' "changed peer checkout at confirmation"
present "$FX_DB" "changed peer checkout at confirmation"
pass "peer test refuses unverified releases and local edits before cleanup"

make_fixture session
run_uninstall 'uninstall AIT\n' "AIT_TEST_PS_OUTPUT=123 1 node $FX_REPO/mcp/dist/server.js"
[ "$STATUS" -eq 1 ] || fail "active session exited $STATUS"
contains "$OUTPUT" 'active AIT harness session' "active session"
present "$FX_REPO" "active session"

make_fixture spare
run_uninstall 'uninstall AIT\n' "AIT_TEST_PS_OUTPUT=11613 11571 node $FX_REPO/mcp/dist/server.js
11571 1 claude bg-spare --bg-spare /tmp/cc-daemon/spare/b1a"
[ "$STATUS" -eq 0 ] || fail "idle spare blocked the uninstall: $OUTPUT"
contains "$OUTPUT" 'kill 11571' "idle spare"
absent "$FX_REPO" "idle spare"

make_fixture appserver
run_uninstall 'uninstall AIT\n' "AIT_TEST_PS_OUTPUT=1645 1 /opt/bin/codex app-server --listen unix:///tmp/codex.sock -c mcp_servers.ait.args=[\"$FX_REPO/mcp/dist/server.js\"]"
[ "$STATUS" -eq 0 ] || fail "codex app-server counted as a session: $OUTPUT"
absent "$FX_REPO" "codex app-server"

make_fixture prompt_session
run_uninstall 'uninstall AIT\n' "AIT_TEST_PS_OUTPUT=47525 47382 node $FX_REPO/mcp/dist/server.js
47382 1 claude --resume abc review the bg-spare classifier"
[ "$STATUS" -eq 1 ] || fail "session naming bg-spare in its prompt was waved through: $OUTPUT"
contains "$OUTPUT" 'active AIT harness session' "prompt names bg-spare"
present "$FX_REPO" "prompt names bg-spare"

make_fixture mixed
run_uninstall 'uninstall AIT\n' "AIT_TEST_PS_OUTPUT=11613 11571 node $FX_REPO/mcp/dist/server.js
11571 1 claude bg-spare --bg-spare /tmp/cc-daemon/spare/b1a
22222 22221 node $FX_REPO/mcp/dist/server.js
22221 1 claude --resume def --model claude-opus-5"
[ "$STATUS" -eq 1 ] || fail "a spare masked a live session: $OUTPUT"
contains "$OUTPUT" '22222' "spare beside a live session"
present "$FX_REPO" "spare beside a live session"

make_fixture desktop_spare
run_uninstall 'uninstall AIT\n' "AIT_TEST_PS_OUTPUT=11613 11571 node $FX_REPO/mcp/dist/server.js
11571 1 /Users/x/Library/Application Support/Claude/claude-code/2.1.270/claude.app/Contents/MacOS/claude bg-spare --bg-spare /tmp/cc-daemon/spare/b1a"
[ "$STATUS" -eq 0 ] || fail "spare at a path containing a space blocked the uninstall: $OUTPUT"
contains "$OUTPUT" 'kill 11571' "spare at a spacey path"
absent "$FX_REPO" "spare at a spacey path"

make_fixture live_lock
mkdir -p "$FX_STATE/ait-protocol/update.lock"
printf '%s\n' "$$" > "$FX_STATE/ait-protocol/update.lock/pid"
run_uninstall 'uninstall AIT\n'
[ "$STATUS" -eq 1 ] || fail "live lock exited $STATUS"
contains "$OUTPUT" 'AIT update is active' "live lock"
present "$FX_REPO" "live lock"
pass "active sessions and lifecycle operations block before mutation"

make_fixture success
/bin/rm "$FX_HOME/.agents/skills/delivery-coordination"
mkdir -p "$FX_HOME/.agents/skills/delivery-coordination"
touch "$FX_HOME/.agents/skills/delivery-coordination/foreign"
mkdir -p "$FX_STATE/ait-protocol/update.lock"
printf '999999\n' > "$FX_STATE/ait-protocol/update.lock/pid"
run_uninstall 'uninstall AIT\n'
[ "$STATUS" -eq 0 ] || fail "confirmed uninstall exited $STATUS: $OUTPUT"
contains "$OUTPUT" 'AIT has been uninstalled' "confirmed uninstall output: $OUTPUT"
contains "$OUTPUT" 'database plc_directory was deleted' "database deletion notice"
contains "$OUTPUT" 'Project .mcp.json entries and shared prerequisites were preserved' "preservation notice"
contains "$OUTPUT" 'releases/latest/download/install.sh' "reinstall command"
absent "$FX_REPO" "confirmed uninstall"
absent "$FX_CLI" "confirmed uninstall"
absent "$FX_DATA/ait-mcp" "confirmed uninstall"
absent "$FX_DATA/ait-watcher" "confirmed uninstall"
absent "$FX_STATE/ait-protocol" "confirmed uninstall"
absent "$FX_HOME/.ait" "confirmed uninstall"
absent "$FX_LOGS/ait-plc.log" "confirmed uninstall"
absent "$FX_RUNTIME/ait-codex-sock.test" "confirmed uninstall"
absent "$FX_HOME/.claude/skills/delivery-coordination" "owned skill"
present "$FX_HOME/.agents/skills/delivery-coordination/foreign" "foreign skill"
absent "$FX_HOME/Library/LaunchAgents/com.ait.plc.plist" "owned launchd"
present "$FX_HOME/Library/LaunchAgents/foreign.plist" "foreign launchd"
present "$FX_PROJECT/.mcp.json" "project config"
absent "$FX_DB" "AIT PostgreSQL database"
present "$FX_OTHER_DB" "unrelated PostgreSQL database"
present "$SHIMS/ps" "shared prerequisite"
pass "confirmation removes fixed AIT targets and preserves external and foreign state"

for process_state in stopped partial running; do
  make_fixture "process-$process_state"
  record="$FX_HOME/stopped-state"
  run_uninstall 'uninstall AIT\n' "AIT_TEST_PROCESS_STATE=$process_state" "AIT_TEST_STOP_RECORD=$record"
  [ "$STATUS" -eq 0 ] || fail "$process_state process state exited $STATUS"
  [ "$(cat "$record")" = "$process_state" ] || fail "$process_state did not use the shared stop path"
done
pass "stopped, partial, and running services use one cleanup path"

make_fixture early_failure
cat > "$FX_REPO/bin/stop-all.sh" <<'EOF'
#!/bin/bash
exit 1
EOF
chmod +x "$FX_REPO/bin/stop-all.sh"
run_uninstall 'uninstall AIT\n'
[ "$STATUS" -eq 1 ] || fail "early child failure exited $STATUS"
contains "$OUTPUT" 'failed while stopping AIT processes' "early child failure"
contains "$OUTPUT" "  $FX_REPO" "remaining checkout"
contains "$OUTPUT" 'recovery: ait uninstall' "same-command recovery"
present "$FX_REPO" "early child failure"
present "$FX_CLI" "early child failure"
pass "pre-CLI failure reports residue and same-command recovery"

make_fixture late_failure
run_uninstall 'uninstall AIT\n' "AIT_TEST_RM_FAIL_ON=$FX_DATA/ait-mcp"
[ "$STATUS" -eq 1 ] || fail "late child failure exited $STATUS"
contains "$OUTPUT" 'failed while removing AIT MCP identities' "late child failure"
contains "$OUTPUT" 'releases/latest/download/install.sh' "public recovery"
absent "$FX_CLI" "late child failure"
present "$FX_DATA/ait-mcp" "late child failure"
present "$FX_REPO" "late child failure"
pass "post-CLI failure reports residue and public recovery"

grep -Fq '"$REPO/bin/uninstall-services.sh"' "$ROOT/bin/uninstall.sh" || fail "launchd remover is not composed"
grep -Fq '"$REPO/bin/stop-all.sh"' "$ROOT/bin/uninstall.sh" || fail "service remover is not composed"
grep -Fq '"$REPO/bin/install-skill.sh" --remove' "$ROOT/bin/uninstall.sh" || fail "skill remover is not composed"
grep -Fq '"$REPO/bin/install.sh" --drop-database' "$ROOT/bin/uninstall.sh" || fail "AIT database remover is not composed"
! grep -Eq 'psql|createdb|dropdb|status\.sh|mktemp' "$ROOT/bin/uninstall.sh" || fail "uninstall gained database-probe, service-state, or temp-copy machinery"
pass "source stays on the four-concept cleanup model"

echo "$PASS uninstall cases passed"
