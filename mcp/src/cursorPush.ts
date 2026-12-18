import { closeSync, constants, fstatSync, openSync, writeSync } from 'node:fs'
import { isAbsolute } from 'node:path'
import { updateLastSeenNotificationCursor } from './storage.js'
import type { NotificationView } from './push.js'

export function createCursorPush(fifo: string | undefined) {
  if (!fifo || !isAbsolute(fifo)) return null
  const fifoPath = fifo

  let writer: number | null = null
  function close(): void {
    if (writer === null) return
    closeSync(writer)
    writer = null
  }

  function ready(): boolean {
    if (writer !== null) return true
    try {
      writer = openSync(fifoPath, constants.O_WRONLY | constants.O_NONBLOCK | constants.O_NOFOLLOW)
      if (fstatSync(writer).isFIFO()) return true
      close()
      return false
    } catch (error) {
      close()
      const code = (error as NodeJS.ErrnoException).code
      if (code === 'ENOENT' || code === 'ENXIO') return false
      throw error
    }
  }

  async function deliver(view: NotificationView): Promise<void> {
    if (!ready() || writer === null) throw new Error('Cursor inbox watcher is unavailable')
    try {
      writeSync(writer, 'AIT_INBOX_WAKE\n')
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === 'EPIPE') close()
      throw error
    }
    updateLastSeenNotificationCursor(view.cursor)
  }

  return { ready, deliver, close }
}
