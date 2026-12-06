# Release preparation in minutes, not half an hour

**Status:** Release 2 approved by Nate on 2026-12-04 and built. Release 1 is not approved and not built.
**Date:** 2026-12-04
**Measured on:** v0.1.53 (`7e0b8f4`) and v0.1.53-peer.11 (`c4187a1`), runs of 2026-12-04.

## Why

Releasing both channels spends about 30 minutes in preparation, and most of it repeats work.

| Prepare run | Supported-release audit | Candidate tests | Fresh advisory check | Total |
|---|---|---|---|---|
| main, run 47271310229 | 203 s | 563 s | 52 s | 13.9 min |
| peer, run 47273094593 | 266 s | 612 s | 102 s | 16.7 min |

1. **The tests already passed on identical code.** The merge commits and the PR heads that CI tested have the same tree: `e359e670ea32` for main (#95), `b48c015e4fbc` for peer (#96). Preparation ran the tests again (`release.yml:133-198`).
2. **Main and peer cannot prepare at the same time.** `release.yml:18-20` puts every run in one group, `ait-release`.
3. **The older releases are audited one at a time.** The loop at `release.yml:115-130` handles 7 tags on main and 8 on peer, 9 to 50 seconds each.
4. **The PR and release test lists have drifted.** Eleven scripts run only at release: the three launcher shell tests, `duplicate-follow-test`, `codex-writer-ownership-test`, `session-picker-test`, `run-codex-appserver-test.sh`, `codex-sink-test`, `codex-recovery-test`, `codex-native-contract-test.sh` and `check-single-lexicon.sh`. A change can pass its PR and first fail at release.

Publishing is not the problem: the two successful publish runs took 105 s and 153 s. This spec leaves publishing as it is.

### Parallel lanes will not fix this

GitHub's documentation allows 5 macOS jobs at once. The runs do not show that. The paired PR runs 47269649525 and 47269656685 were the only runs in the repository from 04:51 to 05:05 UTC, and their 7 macOS jobs never ran more than 2 or 3 at a time. One lane waited from 04:51:59 to 05:02:14, including almost 3 minutes when no other macOS job was running. The 7 jobs took 13.3 minutes of wall time. The cause is unverified.

So splitting preparation into more macOS jobs is not the lever. Running the tests once is.

## What changes

Two parts. Each delivers its saving alone. The first needs no change to the security rules. The second does, and Nate approved it and asked for it first.

### Release 1: both channels prepare at once, and the audit stops waiting on itself

**Outcome:** preparing both channels takes about as long as preparing one.

1. **Each channel has its own release queue.** Two runs on the same channel still wait for each other.
2. **Two publications never overlap, whatever the channel.** The peer publish step reads the stable `latest` release, publishes, and then requires `latest` to be unchanged (`release.yml:397-399`). A stable publish landing between those lines would fail the peer run after its release is already immutable, and a retry is refused because the tag exists (`release.yml:390-392`). Publication therefore keeps one shared queue.
3. **The supported-release audit checks the tags concurrently.** Each tag's audit runs as its own process, because `checkCandidate` blocks on `spawnSync` (`check-advisories.mjs:72`). Fetching the tags and creating their worktrees stays serial. The findings and blockers reported for each tag do not change.

### Release 2: tests run once per code state

**Outcome:** preparation takes 3 to 4 minutes when the code already passed its tests on a pull request.

**One suite.** `bin/candidate-suite.sh` holds every candidate test in three lanes (core, sessions, peer), including the eleven release-only scripts and the `bash -n` syntax checks. A pull request runs one lane per job. Preparation runs the channel's lanes one after another in one job. Each caller picks the lanes for its channel in its own terms, the PR by its base branch and preparation by the branch it was dispatched on. Three things stay out of the suite and are never reused: the PR's own advisory check, the Node 26 compatibility job, and preparation's fresh advisory check.

**Reuse.** Preparation accepts a pull request result when all of these hold. When any does not, it runs the suite itself.

1. The result is a successful `pull_request` run of the PR security workflow in this repository, not a fork.
2. The pull request head the run reports is the candidate commit or one of its parents, and its tree is identical to the candidate's tree.
3. A step in each lane reported that the code it tested had that same tree. A PR run tests GitHub's merge of the branch into its base, which differs from the branch head when the branch is behind. GitHub reports only the head, so preparation relies on the run's own step for this.
4. The run has exactly the lanes the candidate's channel requires, and each passed in the run's final attempt. This is also what ties a result to its channel: a PR into the other channel's branch runs a different set of lanes. GitHub's record of a run no longer names its pull request once the PR is merged (`pull_requests` is empty for run 47269649525), so the base branch cannot be read back.
5. Each lane used the same runner image label as preparation. Both workflows now name `macos-26`. Before, preparation used `macos-latest`, which ran as macOS 26, and the PR lanes used `macos-15`.

**Publication's check follows.** Publication requires a successful preparation of the same commit and channel, named by job and step. It now requires the audit, the build, the fresh advisory check, and exactly one of two steps: the suite ran and passed, or a pull request result was accepted.

**Who reuse trusts.** Condition 3 is the run vouching for itself, and GitHub does not report which base branch a run merged into. Someone who can push a branch to this repository could open a second pull request from the same commit into a branch that holds a doctored security workflow, and preparation would accept that run. Reuse therefore trusts every account that can push a branch here. On 2026-12-06 that is one account, `natewalton`, an administrator who can already bypass the required checks. Fork pull requests cannot do this. Nate accepted this on 2026-12-06. Revisit it before granting anyone else write access.

**What reuse does not cover.** The advisory check, its security regressions and the supported-release audit run fresh at every preparation, and the first two at every publication. Reuse accepts drift in the runner image's patch level, the Node 24 minor version and the Homebrew PostgreSQL build between the PR run and preparation. The Codex binaries the tests download are pinned by SHA-256 (`codex-native-contract-test.sh:15-27`).

**The rule change.** `specs/security-release-and-continuous-checks.md` said: "Reuse compatibility and integration results only from a successful preparation run on the same repository, channel and commit." It now also lets preparation accept a pull request result under the five conditions, recorded there as the 2026-12-04 amendment.

## Expected timing

Estimates built from the measured segments. None has been run in the new layout, and the first preparation of each release is the measurement.

A preparation that reuses a result does what a publication's checks do, plus the audit of older releases. The two publications took 105 s (main) and 153 s (peer), and the audits took 203 s and 266 s.

| | Today | Release 2 only | Releases 1 and 2 |
|---|---|---|---|
| Prepare main | 13.9 min | about 5 min | 3 to 4 min |
| Prepare peer | 16.7 min | about 7 min | 3 to 4 min |
| Prepare both channels | about 30 min | about 12 min | about 4 min |
| Publish both channels | about 4.5 min | about 4.5 min | about 4.5 min |

With only Release 2, the audit of older releases is most of what remains, and the two channels still wait for each other. Release 1 removes both. When no result can be reused, preparation takes as long as it does today.

PR checks grow by the eleven release-only scripts, about 3.5 minutes of work split across two lanes.

## Files touched

Release 2 touches eight files. Release 1 would touch the two workflows and the self-test again.

| File | Change |
|---|---|
| `bin/candidate-suite.sh` (new) | The single suite |
| `.github/workflows/security.yml` | Lanes call the suite, record whether they tested the PR head, and run on `macos-26` |
| `.github/workflows/release.yml` | The reuse check, the suite call, the updated publication check, `macos-26` |
| `bin/security-workflow-test.mjs` | Fixtures for everything under Tests |
| `specs/security-release-and-continuous-checks.md` | The reuse rule and its amendment |
| `specs/faster-release-preparation.md` (new) | This spec |
| `docs/security.md` | Rebinding the six High acceptances to the new candidate, as for every release |
| `VERSION` and the README and guide pins | Release numbers |

## Out of scope

- **Runner-proof timing limits in the hostile-input test.** One publish failed by 4 ms on such a limit. Fixing it changes what a security test asserts, so it gets its own spec and approval.
- **Splitting preparation into parallel lanes.** See "Parallel lanes will not fix this".
- **Moving tests to Linux runners.** Linux runners start faster and run more jobs at once, but which tests need macOS on arm64 has not been measured.
- **Faster publishing.** It is 2 minutes per channel, and overlapping publications is unsafe today.
- **Shortening or deleting tests.**
- **Why macOS jobs queue.** Worth finding out, and separate.

## Tests

All fixtures live in `bin/security-workflow-test.mjs`. Each "must be refused" case is proved by showing the self-test fails when the guard is removed.

1. **Queues.** Dispatching prepare on main and peer together starts both. Two runs on one channel queue. Two publishes on different channels queue.
2. **Audit unchanged.** For every supported tag on each branch, the concurrent audit reports the same status and the same sorted blocker list as the serial loop run the same day. Comparing status alone is not enough: every tag already reports `blocked`, so a failed advisory lookup would hide.
3. **No test lost** (Release 2). Every command in `release.yml:133-198` and `security.yml:77-127` at `7e0b8f4` and `c4187a1` appears in the suite, in the lane the self-test names for it. A peer PR run shows the peer lane present and successful.
4. **Reuse is refused when it should be** (Release 2). One fixture per condition: a fork, a different workflow or event, a PR into the other channel's branch, a missing or repeated lane, a failed lane, a lane passed only in an earlier attempt, a different tree, a branch behind its base, a different runner label, a failed lookup. Each falls back to running the suite. A matching run is accepted, from a merge and from a fast-forward.
5. **Publication's check** (Release 2). A preparation with neither step, or with both, is refused. A preparation that skipped its audit, build or advisory check is refused on either path.
6. **Measured timing.** Record run IDs and durations for the preparation of each release beside the figures above.

## Rollout

1. Release 2 ships on both branches as one release, the way 0.1.53 shipped. A PR run executes the workflow from the PR itself, so that release's own preparation is the first that can reuse a result, and the first measurement.
2. Release 1 waits for Nate's decision.

## What was rejected

- **Parallel lanes at preparation.** The first draft of this spec made them Release 1. The same day's runs showed macOS jobs starting two or three at a time with multi-minute waits, so more jobs buys little.
- **Per-channel queues for publication too.** Breaks the peer publish check described above.
- **A reusable workflow for the suite.** The first revision named one. A script that both workflows call gives the same single list with nothing new for GitHub to resolve, and the self-test can read and run it.
- **Reusing a run made after the merge instead.** A run triggered by the push to the channel branch executes the candidate's own workflow at the candidate's own commit, so nothing can be doctored. It runs every test twice per change and makes preparation wait on how fast GitHub starts macOS jobs. Nate chose to accept the trust above instead.
- **Reuse with no fallback.** A squash merge, a docs-only PR, a fork PR or an admin push leaves no matching result.
- **An age limit on reused results.** Publication already reuses preparation results with no age limit. The checks that depend on the date run fresh.
- **Matching a result by PR number.** Tree identity is what makes a result valid.
- **Skipping the supported-release audit when the inventory is unchanged.** Advisories change daily.
- **Auditing tags as separate jobs.** Seven or eight more macOS jobs per channel, against the queueing above.

## Sources

- Run and job timings: `gh api repos/natewalton/ait-protocol/actions/runs/<id>/jobs` for runs 47271310229, 47273094593, 47275309869, 47275951338, 47269649525, 47269656685.
- Tree identity: `git rev-parse <commit>^{tree}` for `7e0b8f4` and `09644cc`, and for `c4187a1` and `a1c9b39`.
- Branch protection: `gh api repos/natewalton/ait-protocol/branches/main/protection` reports `strict: true`, required context `Security checks`, `enforce_admins: false`. The repository allows merge, squash and rebase merges.
- Documented macOS concurrency: https://docs.github.com/en/actions/reference/limits
