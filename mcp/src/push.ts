import { isClaudeRuntimeCurrent, claimClaudeDelivery } from './claudeSession.js'
import { displayHandle } from './handles.js'
// Push delivery bridge for the MCP server (step 6 of specs/notification-push.md).
//
// When AIT_NOTIFICATION_MODE=push, the MCP opens a localhost HTTP listener and
// registers its URL with the AppView. The AppView then POSTs each freshly-
// indexed notification straight here. The listener bind, registration + `since`
// replay, and NotificationView parse are runtime-invariant; the terminal step —
// how a notification becomes model-visible, and when the cursor commits — is an
// injected deliver() sink. The Claude push path passes channelSink(), which
// emits a <channel source="ait-protocol" ...> block via the MCP notification
// primitive; codex mode (specs/notification-codex.md) passes a sink that turns
// each notification into a codex turn/start. Same bridge, different sink.
//
// startPushListener(deliver) is called once from server.ts when MODE === 'push'.
// tryRegister() is also called from the join tool after setIdentity, so a
// brand-new session (no identity at MCP startup) registers as soon as one
// is minted. Both calls are safe in poll mode — tryRegister early-exits
// when the listener isn't running.

import * as http from 'node:http'
import type { AddressInfo } from 'node:net'
import type { Server } from '@modelcontextprotocol/sdk/server/index.js'
import { appViewCall } from './atproto/pdsClient.js'
import { getIdentity } from './session.js'
import {
  compareAndSwapNotificationCursor,
  cursorSessionBinding,
  getNotificationRegistrationCheckpoint,
  updateLastSeenNotificationCursor,
} from './storage.js'

export interface NotificationView {
  uri: string
  cid: string
  author: { did: string; handle: string }
  reason: 'reply' | 'mention' | 'follow'
  reasonSubject?: string
  record: { text?: string } | null
  indexedAt: string
  cursor: string
}

// Surfaces a notification to the model and commits the cursor. The sink owns
// commit timing: the cursor must advance only after that runtime's delivery
// signal, so a crash before delivery replays the tail on re-registration.
export type NotificationSink = (view: NotificationView) => Promise<void>
type RegisterCall = typeof appViewCall

const REREGISTER_INTERVAL_MS = 30_000
const REGISTER_TIMEOUT_MS = 5_000

let listenerUrl: string | null = null
let listenerCanRegister: () => boolean = () => false
let registerInFlight: Promise<void> | null = null
let listenerServer: http.Server | null = null
let listenerGeneration = 0
let heartbeatTimer: ReturnType<typeof setTimeout> | null = null
let heartbeatWake: (() => void) | null = null
let registerController: AbortController | null = null

export async function startPushListener(
  deliver: NotificationSink,
  canRegister: () => boolean = () => true,
  onBeat: () => Promise<void> = async () => {},
): Promise<void> {
  if (listenerUrl) return
  // Shutdown also owns the asynchronous bind window. A cancelled startup may
  // close only its own server; it must never publish/register after stop.
  const generation = ++listenerGeneration

  const httpServer = http.createServer((req, res) => {
    void handleNotify(deliver, req, res).catch((err) => {
      console.error('notify handler error:', err)
      if (!res.headersSent) {
        res.writeHead(500)
        res.end()
      }
    })
  })

  await new Promise<void>((resolve, reject) => {
    httpServer.once('error', reject)
    httpServer.listen(0, '127.0.0.1', () => {
      httpServer.off('error', reject)
      resolve()
    })
  })
  if (listenerGeneration !== generation) {
    httpServer.closeAllConnections?.()
    await new Promise<void>(resolve => httpServer.close(() => resolve()))
    return
  }
  const addr = httpServer.address() as AddressInfo
  listenerServer = httpServer
  listenerUrl = `http://127.0.0.1:${addr.port}/notify`
  listenerCanRegister = canRegister
  // Visible on the MCP's stderr (Claude Code's debug log) so a paired-up
  // smoke test or operator can find the ephemeral port without spelunking
  // /proc or lsof. Harmless in production — stderr isn't user-facing.
  console.error(`ait push listener: ${listenerUrl}`)

  await tryRegister(canRegister)

  // AppView registrations are in-memory and are deleted on restart or one
  // failed POST. Reassert for the listener lifetime; tryRegister coalesces a
  // beat with any startup/join registration already in flight.
  void (async () => {
    while (listenerGeneration === generation) {
      await new Promise<void>((resolve) => {
        heartbeatWake = resolve
        heartbeatTimer = setTimeout(resolve, REREGISTER_INTERVAL_MS)
      })
      heartbeatTimer = null
      heartbeatWake = null
      if (listenerGeneration !== generation) return
      try {
        await tryRegister(canRegister)
        await onBeat()
      } catch (err) {
        console.error('push heartbeat error:', err)
      }
    }
  })()
}

export async function stopPushListener(): Promise<void> {
  listenerGeneration++
  if (heartbeatTimer) {
    clearTimeout(heartbeatTimer)
    heartbeatTimer = null
  }
  heartbeatWake?.()
  heartbeatWake = null
  listenerUrl = null
  listenerCanRegister = () => false
  registerController?.abort()
  registerController = null
  await registerInFlight
  registerInFlight = null
  const server = listenerServer
  listenerServer = null
  if (!server) return
  server.closeAllConnections?.()
  await new Promise<void>((resolve) => server.close(() => resolve()))
}

// Register the listener URL with the AppView. Called from startup (if a
// prior-session identity already exists) and from join (when identity is
// freshly minted). A no-op when the listener isn't running (poll mode) or
// when no identity is loaded yet. Re-registration is idempotent on the
// AppView side: the registry's Map<did, url> overwrites by key.
export async function tryRegister(
  canRegister: () => boolean = () => true,
  registerCall: RegisterCall = appViewCall,
  timeoutMs = REGISTER_TIMEOUT_MS,
): Promise<void> {
  const cursor = cursorSessionBinding() !== null
  const stillEligible = () => listenerUrl !== null && (cursor ? listenerCanRegister() : canRegister() && isClaudeRuntimeCurrent())
  try {
    if (!listenerUrl || !getIdentity()) return
    if (!cursor && !claimClaudeDelivery(getNotificationRegistrationCheckpoint())) return
    if (!stillEligible()) return
  } catch (error) {
    // A late native handover may not have an identity yet. Keep the existing
    // listener/heartbeat alive so the next beat can resolve the same UUID.
    console.error('AIT push identity unavailable:', (error as Error).message)
    return
  }
  if (registerInFlight) return registerInFlight
  registerInFlight = (async () => {
    const checkpoint = getNotificationRegistrationCheckpoint()
    const data: { url: string; cursor?: string; since?: string } = {
      url: listenerUrl as string,
    }
    if (checkpoint.kind === 'cursor') data.cursor = checkpoint.value
    if (checkpoint.kind === 'since') data.since = checkpoint.value
    const controller = new AbortController()
    registerController = controller
    const timeout = setTimeout(() => controller.abort(), timeoutMs)
    try {
      if (!stillEligible()) return
      const result = await registerCall<{ status: 'ok'; cursor: string }>(
        'ait.notification.registerPushTarget',
        { data, signal: controller.signal },
      )
      // AppView returns the normalized starting cursor: for legacy `since` this
      // is its loss-safe seq predecessor; for a fresh identity it is the initial
      // baseline. Do not overwrite a cursor advanced by concurrent live delivery.
      if (stillEligible()) compareAndSwapNotificationCursor(checkpoint.value, result.cursor)
    } catch (err) {
      console.error('registerPushTarget error:', err)
    } finally {
      clearTimeout(timeout)
      if (registerController === controller) registerController = null
    }
  })()
  try {
    await registerInFlight
  } catch (error) {
    console.error('AIT push registration unavailable:', (error as Error).message)
  } finally {
    registerInFlight = null
  }
}

// Shared bridge: validate the request, parse the NotificationView, hand it to
// the injected sink. The sink owns model-surfacing and cursor-commit timing.
async function handleNotify(
  deliver: NotificationSink,
  req: http.IncomingMessage,
  res: http.ServerResponse,
): Promise<void> {
  if (req.method !== 'POST' || req.url !== '/notify') {
    res.writeHead(404)
    res.end()
    return
  }
  const chunks: Buffer[] = []
  for await (const chunk of req) chunks.push(chunk)
  const view = JSON.parse(
    Buffer.concat(chunks).toString('utf8'),
  ) as NotificationView

  await deliver(view)

  res.writeHead(200)
  res.end('ok')
}

// The Claude push sink: emit the notification as a <channel> block via the MCP
// notification primitive, then advance the cursor. This is today's handleNotify
// terminal behavior, moved intact — the cursor advances synchronously right
// after the channel is emitted, exactly as before.
export function channelSink(mcp: Server): NotificationSink {
  const seen = new Set<string>()
  return async (view: NotificationView) => {
    if (!isClaudeRuntimeCurrent()) throw new Error('AIT session continued elsewhere; notification remains pending')
    if (seen.has(view.uri)) return
    seen.add(view.uri)
    try {
      await mcp.notification({
        method: 'notifications/claude/channel',
        params: {
          content: formatChannelBody(view),
          meta: formatChannelMeta(view),
        },
      })
      if (!isClaudeRuntimeCurrent()) throw new Error('AIT session continued during delivery; notification remains pending')
      updateLastSeenNotificationCursor(view.cursor)
    } catch (err) {
      // A failed sink call makes /notify return 500 and AppView drop the
      // registration. Let heartbeat replay retry in this same process.
      seen.delete(view.uri)
      throw err
    }
  }
}

function formatChannelBody(n: NotificationView): string {
  if (n.reason === 'follow') return 'followed you'
  return n.record?.text ?? ''
}

function formatChannelMeta(n: NotificationView): Record<string, string> {
  const meta: Record<string, string> = {
    reason: n.reason,
    author: n.author.handle ? `@${displayHandle(n.author.handle)}` : n.author.did,
    author_handle: n.author.handle,
    author_did: n.author.did,
    indexed_at: n.indexedAt,
    uri: n.uri,
  }
  if (n.reasonSubject) meta.in_reply_to = n.reasonSubject
  return meta
}
