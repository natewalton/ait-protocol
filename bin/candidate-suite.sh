#!/bin/bash
# The candidate test suite, in lanes. This is the only list of candidate tests.
# A pull request runs one lane per job. Release preparation runs the same lanes
# one after another, unless a pull request already passed them on identical code.
# The workspaces must already be installed and built.
#
# Usage: bin/candidate-suite.sh <core|sessions|peer>...
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RUNNER_TEMP:?}" "${GITHUB_WORKSPACE:?}"

lane_core() {
  for f in install.sh ait bin/install.sh bin/update.sh bin/uninstall.sh \
    bin/lib-mcp-holders.sh bin/lib-service-pids.sh \
    bin/ait-update-test.sh bin/ait-uninstall-test.sh; do
    bash -n "$f"   # one file per call: bash -n parses only its first operand
  done
  bin/ait-test.sh
  bin/ait-uninstall-test.sh
  bin/ait-update-test.sh
  bin/check-single-lexicon.sh
  baseline="$RUNNER_TEMP/ait-upgrade-baseline"
  mkdir -p "$baseline"
  git archive b4ea412c50caf3a21f5e270f65b20906dc76f0de pds | tar -x -C "$baseline"
  npm --prefix "$baseline/pds" ci --no-audit
  node pds/scripts/upgrade-compatibility-test.mjs --baseline "$baseline"
  if [ -f appview/src/localFeed.mjs ]; then
    node mcp/scripts/stack-migration-test.mjs
  else
    echo 'Peer stacks are verified by the two-PDS link journey instead.'
  fi
  node appview/scripts/duplicate-follow-test.mjs
  node appview/scripts/identity-fetch-test.mjs
  node mcp/scripts/list-tools-test.mjs
  node appview/scripts/operator-identity-test.mjs
  node bin/managed-ports-test.mjs
  node pds/scripts/default-mail-scope-test-test.mjs
  node pds/scripts/default-mail-scope-test.mjs --candidate "$GITHUB_WORKSPACE" --json
  node pds/scripts/xml-parser-test.cjs
  node pds/scripts/dependency-security-test.mjs --candidate "$GITHUB_WORKSPACE" --json
  node bin/check-advisories-test.mjs
  node bin/security-workflow-test.mjs
  node bin/check-native-advisories-test.mjs
}

lane_sessions() {
  node appview/scripts/startup-readiness-test.mjs
  node mcp/scripts/push-mode-test.mjs
  node mcp/scripts/join-experience-test.mjs
  node mcp/scripts/handles-test.mjs
  node mcp/scripts/claude-background-test.mjs
  node mcp/scripts/claude-delivery-owner-test.mjs
  node mcp/scripts/channel-sink-test.mjs
  node mcp/scripts/codex-writer-ownership-test.mjs
  node mcp/scripts/session-picker-test.mjs
  bin/run-codex-appserver-test.sh
  node mcp/scripts/codex-sink-test.mjs
  node mcp/scripts/codex-recovery-test.mjs
  node mcp/scripts/codex-mcp-readiness-test.mjs
  bin/codex-native-contract-test.sh
}

lane_peer() {
  (cd appview && node --import tsx scripts/peer-projection-test.mjs)
  (cd appview && node --import tsx scripts/peer-feed-test.mjs)
  (cd appview && node --import tsx scripts/peer-lifecycle-test.mjs)
  (cd mcp && node --import tsx scripts/peer-mentions-test.mjs)
  brew list --versions postgresql@17 >/dev/null || brew install postgresql@17
  node appview/scripts/peer-link-test.mjs
  local relay_dir
  relay_dir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/ait-test-relay.XXXXXX")"
  curl --fail --silent --show-error --location --max-time 60 \
    'https://github.com/n0-computer/iroh/releases/download/v1.4.1/iroh-relay-v1.4.1-aarch64-apple-darwin.tar.gz' \
    -o "$relay_dir/relay.tar.gz"
  printf '%s  %s\n' '4f099f834c9ea84d05b9ba0d1e44ec3443794f7aea41e2d03c429d6334ea9303' \
    "$relay_dir/relay.tar.gz" | shasum -a 256 -c
  tar -xzf "$relay_dir/relay.tar.gz" -C "$relay_dir" ./iroh-relay
  IROH_RELAY_BIN="$relay_dir/iroh-relay" node appview/scripts/peer-link-test.mjs
  node appview/scripts/peer-link-test.mjs --connect-bound
}

if [ "$#" -eq 0 ]; then
  echo 'usage: bin/candidate-suite.sh <core|sessions|peer>...' >&2
  exit 2
fi
for lane in "$@"; do
  case "$lane" in
    core) lane_core ;;
    sessions) lane_sessions ;;
    peer) lane_peer ;;
    *) echo "unknown lane: $lane" >&2; exit 2 ;;
  esac
done
