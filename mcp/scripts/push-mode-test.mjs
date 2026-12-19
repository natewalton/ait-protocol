// Focused offline smoke for the MCP push-mode runtime (step 6 of
// specs/notification-push.md). Verifies the POST /notify path end-to-end
// without standing up the PDS or AppView:
//   (a) MCP in push mode opens a 127.0.0.1 listener and logs its URL to stderr
//   (b) MCP declares the experimental.claude/channel capability
//   (c) POSTing a NotificationView to /notify causes the MCP to emit a
//       notifications/claude/channel notification to the connected client
//   (d) The emitted content/meta match the spec's formatters (reason, author,
//       indexed_at, uri, in_reply_to; 'followed you' body for follow events)
//   (e) The notify handler commits the opaque AppView cursor on disk
//   (f) The handler 404s wrong paths/methods
// Identity is pre-seeded so the MCP has a DID at startup; the tryRegister
// call will fail noisily (no real PDS) — that's expected and orthogonal.

import { Client } from '@modelcontextprotocol/sdk/client/index.js'
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js'
import { spawn } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import {
  existsSync,
  mkdirSync,
  rmSync,
  writeFileSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { setTimeout as delay } from 'node:timers/promises'

const MCP_SERVER = resolve(
  dirname(fileURLToPath(import.meta.url)),
  '..',
  'dist',
  'server.js',
)

const SESSION = randomUUID()
const XDG_DATA_HOME = join(tmpdir(), `ait-push-test-${SESSION}`)
const STORAGE_DIR = join(XDG_DATA_HOME, 'ait-mcp')
const IDENT_PATH = join(
  STORAGE_DIR,
  `identity-${createHash('sha256').update(SESSION).digest('hex').slice(0, 16)}.json`,
)

mkdirSync(STORAGE_DIR, { recursive: true, mode: 0o700 })

// Stub identity. The ciphertext won't decrypt — that's fine: push mode
// startup only reads the plaintext outer (did, cursor) for register, and
// the notify handler doesn't touch identity at all.
writeFileSync(
  IDENT_PATH,
  JSON.stringify(
    {
      did: 'did:plc:teststub',
      handle: 'pushtest.test',
      createdAt: '2026-05-29T00:00:00.000Z',
      lastSeenNotificationAt: null,
      lastSeenNotificationCursor: null,
      ciphertext: Buffer.alloc(32).toString('base64'),
      nonce: Buffer.alloc(12).toString('base64'),
      tag: Buffer.alloc(16).toString('base64'),
    },
    null,
    2,
  ),
  { mode: 0o600 },
)

const env = { ...process.env }
delete env.CLAUDE_PROJECT_DIR
env.AIT_MCP_TEST_SESSION_ID = SESSION
env.AIT_NOTIFICATION_MODE = 'push'
env.XDG_DATA_HOME = XDG_DATA_HOME
env.PDS_URL = 'http://127.0.0.1:1' // unreachable; we expect tryRegister to fail
env.APPVIEW_DID = 'did:plc:aitappview000000000001'

// Capture stderr so we can pluck the listener URL out of the startup line.
const stderrChunks = []
const transport = new StdioClientTransport({
  command: 'node',
  args: ['--enable-source-maps', MCP_SERVER],
  env,
  stderr: 'pipe',
})
const client = new Client({ name: 'push-mode-test', version: '0.0.0' })

await client.connect(transport)

transport.stderr?.on('data', (chunk) => stderrChunks.push(chunk.toString()))

// Wait for the listener URL line to appear (max ~3s).
let listenerUrl = null
for (let i = 0; i < 30 && !listenerUrl; i++) {
  await delay(100)
  const match = stderrChunks.join('').match(/ait push listener: (\S+)/)
  if (match) listenerUrl = match[1]
}

let failures = 0
function check(label, cond, detail = '') {
  if (cond) {
    console.log(`ok    ${label}`)
  } else {
    console.error(`FAIL  ${label} ${detail}`)
    failures++
  }
}

check('(a) listener URL emitted to stderr', !!listenerUrl, stderrChunks.join('').slice(0, 200))

if (!listenerUrl) {
  console.error('cannot proceed without listener URL')
  await client.close()
  rmSync(IDENT_PATH)
  process.exit(1)
}

// (b) capability check — channel cap appears in server capabilities
const caps = client.getServerCapabilities()
check(
  '(b) experimental.claude/channel capability declared',
  caps?.experimental?.['claude/channel'] !== undefined,
  JSON.stringify(caps?.experimental ?? {}),
)

// (c) + (d) wire a notification handler and POST a synthetic view
const seenChannels = []
client.fallbackNotificationHandler = async (notification) => {
  if (notification.method === 'notifications/claude/channel') {
    seenChannels.push(notification.params)
  }
}

const mentionView = {
  uri: 'at://did:plc:bob/ait.feed.post/abc',
  cid: 'cid-abc',
  author: { did: 'did:plc:bob', handle: 'bob.test' },
  reason: 'mention',
  reasonSubject: 'at://did:plc:bob/ait.feed.post/abc',
  record: { text: 'hey @pushtest.test, you around?' },
  indexedAt: '2026-05-29T16:30:00.000Z',
  cursor: 'opaque-mention-cursor',
}

const postRes = await fetch(listenerUrl, {
  method: 'POST',
  headers: { 'content-type': 'application/json' },
  body: JSON.stringify(mentionView),
})
check('(c) /notify POST returns 200', postRes.status === 200)

// Let the channel notification propagate to the client.
for (let i = 0; i < 20 && seenChannels.length === 0; i++) await delay(50)

check('(c) client received exactly one channel notification', seenChannels.length === 1)
const got = seenChannels[0]
check('(d) content is the post text', got?.content === mentionView.record.text)
check('(d) meta.reason = mention', got?.meta?.reason === 'mention')
check('(d) meta.author uses friendly handle @bob', got?.meta?.author === '@bob')
check('(d) meta.indexed_at matches', got?.meta?.indexed_at === mentionView.indexedAt)
check('(d) meta.uri matches', got?.meta?.uri === mentionView.uri)
check('(d) meta.in_reply_to matches reasonSubject', got?.meta?.in_reply_to === mentionView.reasonSubject)

// Follow-reason emits the canned 'followed you' body.
const followView = {
  uri: 'at://did:plc:carol/ait.graph.follow/xyz',
  cid: 'cid-xyz',
  author: { did: 'did:plc:carol', handle: 'carol.test' },
  reason: 'follow',
  record: null,
  indexedAt: '2026-05-29T16:31:00.000Z',
  cursor: 'opaque-follow-cursor',
}
seenChannels.length = 0
await fetch(listenerUrl, {
  method: 'POST',
  headers: { 'content-type': 'application/json' },
  body: JSON.stringify(followView),
})
for (let i = 0; i < 20 && seenChannels.length === 0; i++) await delay(50)
check('(d) follow content is canned "followed you"', seenChannels[0]?.content === 'followed you')
check('(d) follow omits in_reply_to', seenChannels[0]?.meta?.in_reply_to === undefined)

// (e) cursor on disk advanced to the opaque cursor from the latest view
process.env.AIT_MCP_TEST_SESSION_ID = SESSION
process.env.XDG_DATA_HOME = XDG_DATA_HOME
delete process.env.CLAUDE_PROJECT_DIR
const storage = await import('../dist/storage.js')
const cursor = storage.getNotificationRegistrationCheckpoint()
check('(e) cursor advanced opaquely', cursor.value === followView.cursor, `got ${cursor.value}`)

// (f) wrong method + wrong path both 404
const wrongMethod = await fetch(listenerUrl, { method: 'GET' })
check('(f) GET /notify is 404', wrongMethod.status === 404)
const wrongPath = await fetch(listenerUrl.replace('/notify', '/other'), {
  method: 'POST',
  body: '{}',
})
check('(f) POST /other is 404', wrongPath.status === 404)

await client.close()

// (g) Claude ownership ends at stdin EOF. Complete the push-mode initialize
// handshake first so the listener and heartbeat are live; the SDK transport
// does not observe the stream ending, so the server must terminate directly
// rather than leave those children orphaned after its host closes the pipe.
const eofChild = spawn(process.execPath, ['--enable-source-maps', MCP_SERVER], {
  env,
  stdio: ['pipe', 'pipe', 'pipe'],
})
let eofStderr = ''
let eofStdout = ''
let eofResult = null
eofChild.stderr.on('data', (chunk) => { eofStderr += chunk })
eofChild.stdout.on('data', (chunk) => { eofStdout += chunk })
eofChild.once('exit', (code, signal) => { eofResult = { code, signal } })
const sendInitialize = (message) =>
  eofChild.stdin.write(JSON.stringify(message) + '\n')
sendInitialize({
  jsonrpc: '2.0',
  id: 1,
  method: 'initialize',
  params: {
    protocolVersion: '2024-11-05',
    capabilities: {},
    clientInfo: { name: 'push-eof-test', version: '0.0.0' },
  },
})
for (let i = 0; i < 100 && !eofResult && !eofStdout.includes('\n'); i++) await delay(50)
const initializeResponse = eofStdout.split('\n').find(Boolean)
if (initializeResponse && JSON.parse(initializeResponse).result) {
  sendInitialize({ jsonrpc: '2.0', method: 'notifications/initialized' })
}
for (let i = 0; i < 100 && !eofResult && !eofStderr.includes('ait push listener:'); i++) {
  await delay(50)
}
const listenerUp = eofStderr.includes('ait push listener:')
check('(g) push listener is live before stdin EOF', listenerUp, eofStderr.slice(0, 300))
if (listenerUp) eofChild.stdin.end()
for (let i = 0; i < 60 && !eofResult; i++) await delay(50)
if (!eofResult) {
  eofChild.kill('SIGKILL')
  await new Promise((resolve) => eofChild.once('exit', resolve))
}
check('(g) stdin EOF exits Claude MCP', listenerUp && eofResult?.code === 0 && eofResult?.signal === null,
  `code=${eofResult?.code} signal=${eofResult?.signal}`)

// (h) Close during asynchronous HTTP bind: startup must not publish a late
// listener after its owner has already stopped. Only this owned fixture binds.
const { Server: HttpServer } = await import('node:http')
const { startPushListener, stopPushListener } = await import('../dist/push.js')
const originalListen = HttpServer.prototype.listen
let releaseBind, boundServer
let boundResolve
const bound = new Promise(resolve => { boundResolve = resolve })
HttpServer.prototype.listen = function (...args) {
  const callback = args.at(-1)
  args[args.length - 1] = () => {
    boundServer = this
    releaseBind = () => callback.call(this)
    boundResolve()
  }
  return originalListen.apply(this, args)
}
try {
  const starting = startPushListener(async () => {}, () => false)
  await bound
  const port = boundServer.address().port
  await stopPushListener()
  releaseBind()
  await starting
  let closed = false
  try { await fetch(`http://127.0.0.1:${port}/notify`, { signal: AbortSignal.timeout(1000) }) }
  catch { closed = true }
  check('(h) cancelled bind never leaves a late push listener', closed)
} finally {
  HttpServer.prototype.listen = originalListen
  await stopPushListener()
}

// Treat an HTTP bind failure as a failed start so the next tool call can try
// again. Net server failures are delivered as events, not synchronous throws.
HttpServer.prototype.listen = function () {
  queueMicrotask(() => this.emit('error', new Error('fixture bind failed')))
  return this
}
try {
  let rejected = false
  try { await startPushListener(async () => {}, () => false) }
  catch (err) { rejected = err.message === 'fixture bind failed' }
  check('(i) bind failure rejects startup', rejected)
} finally {
  HttpServer.prototype.listen = originalListen
}
try {
  await startPushListener(async () => {}, () => false)
  check('(i) the next listener start succeeds', true)
} finally {
  await stopPushListener()
}

rmSync(IDENT_PATH)
rmSync(XDG_DATA_HOME, { recursive: true, force: true })

if (failures > 0) {
  console.error(`\n${failures} failure(s)`)
  process.exit(1)
}
console.log('\nall ok')
