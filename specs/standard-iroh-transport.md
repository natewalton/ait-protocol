# Link AIT peers when direct UDP is blocked

Status: direct and relay journeys passed with the patched binding in isolation.
Package publication and the combined peer release gate are pending.
Date: 2026-12-19

## Why

The peer.12 AppView called `directApplicationDataOnly()` and waited for an
eligible path before it could pair or sync (`peerNetwork.mjs` at `f9370d0`).
An invitation could identify the other Mac even when neither could send
application traffic. On networks that block direct UDP, linking needs to work
over Iroh's encrypted relay.

## The proposed work

Use upstream Iroh with patched dependencies and a standalone Apple Silicon
Node package from the Iroh fork. Keep AppView’s `@number0/iroh` import key
through the exact npm lock alias. Its loader requires the one bundled native
file, which rules out selecting a different addon through environment settings
or a registry fallback. AIT accepts an authenticated open
connection over either route. Iroh can move traffic to a direct path when one
is available. Keep the existing relay URL and `APPVIEW_PEER_RELAY` override,
including the empty value for installations that deliberately disable relays.
Tickets carry that configured URL even if relay registration is still in
progress. Existing tickets that only advertised direct addresses can use the
locally configured relay. Public discovery stays off. The relay can see endpoint and connection
metadata. It cannot read the encrypted content.

The existing machine keys, saved approvals, invitation expiry and one-use
redemption still govern access. `ait status` reports an open approved DATA
connection as Linked. Repository indexing remains a separate status.

## Files touched

- AppView runtime and dependency pin (7). `appview/package.json`,
  `appview/package-lock.json`, `appview/src/peerNetwork.mjs`,
  `appview/src/peerState.mjs`, `appview/src/peerPrepare.mjs`,
  `appview/src/peerCli.mjs`, `appview/src/server.ts`.
- Peer and startup tests (3). `appview/scripts/peer-link-test.mjs`,
  `appview/scripts/peer-lifecycle-test.mjs`,
  `appview/scripts/startup-readiness-test.mjs`.
- CI and dependency audit (8). `bin/candidate-suite.sh`,
  `bin/security-workflow-test.mjs`, `bin/check-advisories.mjs`,
  `bin/check-native-advisories.mjs`, `bin/check-native-advisories-test.mjs`,
  `bin/iroh-macos-artifact-test.mjs`,
  `pds/scripts/default-mail-scope-test.mjs`, `docs/security.md`.
- Operator and design documentation (7). `ait`, `README.md`,
  `appview/.env.example`, `docs/architecture.md`, `docs/reference.md`,
  `docs/private-peer-second-mac-test.md`, this spec.

## Out of scope

Stable AIT, changes to repository projection, public discovery, operating a new
production relay, and changes to the installed AIT instances.

## Tests

`bin/candidate-suite.sh peer` runs the direct journey and a second run with
the official local relay and UDP egress denied in both AppView processes.
The second run requires successful `ait link`, history replay, live MCP
mentions and replies both ways, and sync after reopening a saved link whose older ticket only advertised UDP.
The existing pending-connect cancellation and timeout tests still run.

`node bin/check-native-advisories-test.mjs` verifies the pinned tarball, npm
integrity, embedded addon hash and exact fork Cargo.lock. The candidate-bound
artifact regression checks the file Node actually loaded. Historical artifacts
retain full lock coverage.

## Sequencing or rollout

Update both Macs to a peer release that contains this change before testing
relay-only links. Published peer.12 still requires a direct path. The public
development relay has no uptime guarantee.

The official 1.2.0 lockfile has unscored security findings. The fork applies
published dependency fixes and disables Postcard’s unused default
`heapless-cas` feature. The full replacement lockfile audit reports zero
vulnerabilities and zero unsoundness findings, with two maintenance notices.
Both notices remain visible in the gate. Verify the exact artifact, review the
notice decisions and current npm acceptances, then run the normal peer gates.

## What was rejected

- A separate proxy or fallback protocol would duplicate Iroh's route selection.
- The full discovery preset would add public discovery to invitation-based linking.
- Reusing the fork's advisory dispositions would drop exact-artifact coverage.

## Sources

- [Iroh relay behavior](https://docs.iroh.computer/concepts/relays)
- [Official binding release and source](https://github.com/n0-computer/iroh-ffi/releases/tag/v1.2.0)
