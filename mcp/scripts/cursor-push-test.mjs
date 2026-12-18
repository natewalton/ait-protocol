import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { closeSync, constants, mkdtempSync, openSync, readSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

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
