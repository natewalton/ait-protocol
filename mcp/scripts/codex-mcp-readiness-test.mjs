#!/usr/bin/env node

// Regression for the launcher's MCP readiness gate (waitForMcpStartup). The
// gate holds a thread back from the remote TUI only while an MCP runtime is
// starting. A runtime reported as notStarted has no startup round in progress:
// Codex starts some plugin servers lazily and, on thread/resume, never emits a
// startup event for them, so waiting on one hangs `ait resume` forever.
//
// A scripted app-server stands in for Codex so every snapshot/event ordering
// is deterministic. "Still waiting" is asserted after a request round-trip,
// which proves every earlier notification was processed; no timer decides it.

import assert from 'node:assert/strict'
import * as fs from 'node:fs'
import * as http from 'node:http'
import * as os from 'node:os'
import * as path from 'node:path'
import { WebSocketServer } from 'ws'

const { AppServerClient } = await import('../dist/codex/appServerClient.js')

const root = fs.mkdtempSync(path.join(os.tmpdir(), 'ait-mcp-ready-'))
const socketPath = path.join(root, 'app.sock')
const THREAD = 'thread-under-test'

// Per-scenario behavior for mcpServerStatus/list. Returning { error } answers
// with a JSON-RPC error; a handler may send notifications before it returns.
let listHandler = null
let clientSocket = null
const server = http.createServer()
const wss = new WebSocketServer({ server })
wss.on('connection', (socket) => {
  clientSocket = socket
  // Synchronous on purpose: replies leave in request order, so a later ping's
  // reply proves the snapshot reply (and any events sent before it) arrived.
  socket.on('message', (bytes) => {
    const message = JSON.parse(bytes.toString())
    if (message.id == null) return
    if (message.method === 'initialize') {
      socket.send(JSON.stringify({ id: message.id, result: {} }))
    } else if (message.method === 'mcpServerStatus/list') {
      const reply = listHandler(message.params)
      socket.send(JSON.stringify({ id: message.id, ...reply }))
    } else {
      socket.send(JSON.stringify({ id: message.id, result: {} }))
    }
  })
})
await new Promise((resolve, reject) => {
  server.once('error', reject)
  server.listen(socketPath, resolve)
})

const statusEvent = (name, status, threadId = THREAD) => {
  clientSocket.send(JSON.stringify({
    method: 'mcpServer/startupStatus/updated',
    params: { threadId, name, environmentId: null, status, error: null, failureReason: null },
  }))
}
const snapshot = (entries) => ({
  result: { data: entries.map(([name, runtimeStatus]) => ({ name, runtimeStatus })), nextCursor: null },
})

// Starts the gate and returns a probe that reports whether it has settled once
// every message sent before the probe has been handled by the client.
async function startGate(client) {
  let settled = false
  let outcome
  const gate = client.waitForMcpStartup(THREAD).then(
    (value) => { settled = true; outcome = { value }; return value },
    (error) => { settled = true; outcome = { error }; throw error },
  )
  gate.catch(() => {})
  const isSettled = async () => {
    await client.request('ping', {})
    await new Promise((resolve) => setImmediate(resolve))
    return settled
  }
  return { gate, isSettled, outcome: () => outcome }
}

const client = new AppServerClient(socketPath)
await client.connect()

try {
  // 1. The reported hang: a resumed thread whose plugin server is notStarted
  //    and never emits an event. Everything else is up, so the gate is open.
  listHandler = () => snapshot([
    ['ait', 'connected'],
    ['codex_app', 'disabled'],
    ['data', 'notStarted'],
    ['node_repl', 'connected'],
  ])
  {
    const { gate, isSettled } = await startGate(client)
    assert.equal(await isSettled(), true, 'a notStarted runtime must not hold the readiness gate')
    assert.deepEqual(await gate, [])
  }

  // 2. A runtime reported as starting holds the gate until its own terminal
  //    event; events for another thread do not release it.
  listHandler = () => snapshot([
    ['ait', 'connected'],
    ['cua_repl', 'starting'],
    ['data', 'notStarted'],
  ])
  {
    const { gate, isSettled } = await startGate(client)
    assert.equal(await isSettled(), false, 'a starting runtime must hold the gate')
    statusEvent('cua_repl', 'ready', 'another-thread')
    assert.equal(await isSettled(), false, 'another thread\'s event must not release the gate')
    statusEvent('cua_repl', 'ready')
    assert.deepEqual(await gate, ['cua_repl'])
  }

  // 3. A runtime whose starting event arrives while the snapshot is in flight
  //    is pending even if the snapshot still says notStarted.
  listHandler = () => {
    statusEvent('data', 'starting')
    return snapshot([['ait', 'connected'], ['data', 'notStarted']])
  }
  {
    const { gate, isSettled } = await startGate(client)
    assert.equal(await isSettled(), false, 'an observed starting event must hold the gate')
    statusEvent('data', 'failed')
    assert.deepEqual(await gate, ['data'])
  }

  // 4. A runtime that begins starting while the gate waits on another one
  //    keeps the gate closed until it settles too.
  listHandler = () => snapshot([['ait', 'connected'], ['cua_repl', 'starting'], ['data', 'notStarted']])
  {
    const { gate, isSettled } = await startGate(client)
    assert.equal(await isSettled(), false)
    statusEvent('data', 'starting')
    statusEvent('cua_repl', 'ready')
    assert.equal(await isSettled(), false, 'a runtime that started during the wait must hold the gate')
    statusEvent('data', 'ready')
    assert.deepEqual(await gate, ['cua_repl'])
  }

  // 5. A runtime whose terminal event arrived before the snapshot is not pending.
  listHandler = () => {
    statusEvent('cua_repl', 'starting')
    statusEvent('cua_repl', 'ready')
    return snapshot([['cua_repl', 'starting']])
  }
  {
    const { gate, isSettled } = await startGate(client)
    assert.equal(await isSettled(), true, 'an already-ready runtime must not hold the gate')
    assert.deepEqual(await gate, ['cua_repl'])
  }

  // 6. Older app-servers without the readiness API answer -32601: no gate.
  listHandler = () => ({ error: { code: -32601, message: 'method not found' } })
  assert.deepEqual(await client.waitForMcpStartup(THREAD), [])

  // 7. Losing the connection while waiting rejects, so the host can reconnect.
  listHandler = () => snapshot([['cua_repl', 'starting']])
  {
    const { gate, isSettled } = await startGate(client)
    assert.equal(await isSettled(), false)
    clientSocket.terminate()
    await assert.rejects(gate)
  }

  console.log('codex MCP readiness gate: 7 scenarios passed')
} finally {
  client.close()
  for (const socket of wss.clients) socket.terminate()
  await new Promise((resolve) => server.close(resolve))
  fs.rmSync(root, { recursive: true, force: true })
}
