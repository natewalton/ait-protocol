import assert from 'node:assert/strict'
import { execFileSync, spawn } from 'node:child_process'
import { once } from 'node:events'
import { closeSync, constants, mkdtempSync, openSync, readSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { setTimeout as delay } from 'node:timers/promises'

const dir = mkdtempSync(join(tmpdir(), 'ait-cursor-fifo-'))
process.env.XDG_DATA_HOME = dir
process.env.AIT_CURSOR_SESSION_ID = ''
process.env.AIT_CURSOR_PROJECT = ''
process.env.AIT_MCP_TEST_SESSION_ID = ''
process.env.CLAUDE_CODE_SESSION_ID = ''
process.env.AIT_SESSION_ID = ''
process.env.AIT_NOTIFICATION_MODE = ''
const { createCursorPush } = await import('../dist/cursorPush.js')

const fifo = join(dir, 'inbox')
execFileSync('mkfifo', ['-m', '600', fifo])
const push = createCursorPush(fifo)
let reader
try {
  assert.equal(push.ready(), false, 'no reader means no registration')
  reader = openSync(fifo, constants.O_RDONLY | constants.O_NONBLOCK)
  assert.equal(push.ready(), true)
  assert.equal(push.ready(), true, 'rechecking eligibility must keep the watcher attached')
  await push.deliver({ cursor: 'fixture' })
  const data = Buffer.alloc(64)
  assert.equal(data.toString('utf8', 0, readSync(reader, data)), 'AIT_INBOX_WAKE\n')

  closeSync(reader)
  reader = undefined
  assert.equal(push.ready(), false, 'an idle reader that exits cannot keep renewing registration')
  await assert.rejects(push.deliver({ cursor: 'fixture' }), /watcher is unavailable/)
  reader = openSync(fifo, constants.O_RDONLY | constants.O_NONBLOCK)
  assert.equal(push.ready(), true, 'a replacement reader can receive replay')
  push.stop()
  assert.equal(push.ready(), false, 'a closed MCP transport cannot reopen the writer')
  await assert.rejects(push.deliver({ cursor: 'fixture' }), /watcher is unavailable/)
  console.log('PASS Cursor watcher attach, idle exit, reattach, and terminal stop')
} finally {
  push.stop()
  if (reader !== undefined) closeSync(reader)
  rmSync(dir, { recursive: true, force: true })
}

// Exercise the shell watcher across two separate MCP writer lifetimes. The
// marker is fixture-only and makes each blocking open observable.
const restartDir = mkdtempSync(join(tmpdir(), 'ait-cursor-restart-'))
const restartFifo = join(restartDir, 'inbox')
execFileSync('mkfifo', ['-m', '600', restartFifo])
const shell = spawn('/bin/sh', ['-c', 'while printf "reader-open\\n" && /bin/cat "$1"; do :; done', 'watcher', restartFifo],
  { detached: true, stdio: ['ignore', 'pipe', 'ignore'] })
const shellClosed = once(shell, 'close')
let output = ''
shell.stdout.on('data', chunk => { output += chunk })
const writers = [createCursorPush(restartFifo), createCursorPush(restartFifo)]
async function waitFor(predicate) {
  for (let i = 0; i < 100 && !predicate(); i++) await delay(25)
  assert.ok(predicate(), output)
}
try {
  for (const [i, writer] of writers.entries()) {
    await waitFor(() => output.split('reader-open\n').length > i + 1 && writer.ready())
    await writer.deliver({ cursor: 'fixture' })
    await waitFor(() => output.split('AIT_INBOX_WAKE\n').length > i + 1)
    writer.stop()
  }
  console.log('PASS one watcher receives wakes across two MCP writer lifetimes')
} finally {
  for (const writer of writers) writer.stop()
  try { process.kill(-shell.pid, 'SIGTERM') } catch (err) { if (err.code !== 'ESRCH') throw err }
  await shellClosed
  rmSync(restartDir, { recursive: true, force: true })
}
