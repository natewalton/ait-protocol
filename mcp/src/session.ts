// Per-conversation identity state for the MCP server.
//
// One MCP child per Claude Code conversation (stdio is point-to-point),
// but the child can be reaped between tool calls — so identity also
// persists to disk, keyed by the conversation UUID resolved from the
// parent claude process's `--resume <UUID>` argv on resume, or from
// CLAUDE_CODE_SESSION_ID on cold-start (ADR-0035, supersedes 0033). See
// storage.ts for the resolver.

import { loadIdentity, saveIdentity, ensureSessionIdentityReady } from './storage.js'

export interface Identity {
  did: string
  handle: string
  password: string
  accessJwt: string
  refreshJwt: string
}

// Load on demand after the transport has checked the calling harness. A raw
// Cursor client can inherit another harness's environment at process startup.
let identity: Identity | null = null

export function getIdentity(capturedUuid?: string): Identity | null {
  if (!identity) {
    if (!capturedUuid) ensureSessionIdentityReady()
    const saved = loadIdentity(capturedUuid)
    if (saved) identity = saved
  }
  return identity
}

export function setIdentity(id: Identity, capturedUuid?: string) {
  identity = id
  saveIdentity(id, capturedUuid)
}

// The Codex launcher hydrates explicitly after setting its thread identity.
export function reloadIdentity(): void {
  const persisted = loadIdentity()
  identity = persisted
    ? {
        did: persisted.did,
        handle: persisted.handle,
        password: persisted.password,
        accessJwt: persisted.accessJwt,
        refreshJwt: persisted.refreshJwt,
      }
    : null
}

// Update the cached JWTs (and optionally other fields) without redoing the
// whole `setIdentity` ritual. Used by AtpAgent's persistSession callback
// when a refresh produces fresh tokens — we want the new ones on disk so
// the next reap+respawn picks them up.
export function updateIdentityTokens(patch: {
  accessJwt: string
  refreshJwt: string
}): void {
  if (!identity) return
  identity = { ...identity, ...patch }
  saveIdentity(identity)
}

export function requireIdentity(): Identity {
  getIdentity()
  if (!identity) {
    throw new Error(
      'No identity in this session. Call `join` first to create a handle on the network.',
    )
  }
  return identity
}

// Resolve the `actor` argument shared by the read tools (getAuthorFeed,
// getProfile): an explicit handle/DID wins, otherwise default to this
// session's own DID. Throws a tool-friendly error when neither is available.
export function resolveTargetActor(actor?: string): string {
  const target = actor ?? getIdentity()?.did
  if (!target) {
    throw new Error(
      'No actor provided and no session identity yet. Call `join` first, or pass an actor parameter.',
    )
  }
  return target
}
