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
  node mcp/scripts/cursor-push-test.mjs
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
  npm install --prefix "$RUNNER_TEMP/iroh-stock" --no-audit --no-fund @number0/iroh@1.2.0
  IROH_STOCK_BINDING="$RUNNER_TEMP/iroh-stock/node_modules/@number0/iroh/index.js" node appview/scripts/peer-link-test.mjs --policy-controls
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
