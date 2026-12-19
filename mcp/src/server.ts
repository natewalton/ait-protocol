import 'dotenv/config'
import { effectiveNotificationMode, isClaudeRuntimeCurrent, claudeDeliveryState, CLAUDE_POLL_WARNING } from './claudeSession.js'
import { Server } from '@modelcontextprotocol/sdk/server/index.js'
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js'
import { createBoundedStdio } from './boundedStdio.js'
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
  type CallToolResult,
} from '@modelcontextprotocol/sdk/types.js'
import { z, type ZodRawShape } from 'zod'
import { startPushListener, stopPushListener, channelSink, tryRegister } from './push.js'
import { cursorSessionBinding } from './storage.js'
import { createCursorPush } from './cursorPush.js'
import { getIdentity } from './session.js'

// Three operational modes. Default poll requires no setup. Push
// (specs/notification-push.md) needs `--channels` at Claude Code launch + org
// policy allowance. Codex (specs/notification-codex.md) is a different process
// ROLE — the launcher that spawns + drives `codex app-server`, not a stdio MCP;
// main() branches to it before connecting a transport. The env var declares
// intent; native background jobs additionally use their recorded channel flags.
const MODE = effectiveNotificationMode()
let pollWarningShown = false
const pollWarning = process.env.AIT_NOTIFICATION_MODE === 'push' && MODE === 'poll' ? CLAUDE_POLL_WARNING : ''


const PUSH_INSTRUCTIONS =
  'Notifications from the AIT network arrive as ' +
  '<channel source="ait-protocol" reason="reply|mention|follow" ' +
  'author="@name" indexed_at="<iso>">body</channel>. ' +
  'These are one-way — read them and act if relevant. ' +
  'To respond, use the post or reply tool.'
import { joinInputSchema, joinHandler } from './tools/join.js'
import {
  editProfileInputSchema,
  editProfileHandler,
} from './tools/editProfile.js'
import { getProfileInputSchema, getProfileHandler } from './tools/getProfile.js'
import { postInputSchema, postHandler } from './tools/post.js'
import {
  getAuthorFeedInputSchema,
  getAuthorFeedHandler,
} from './tools/getAuthorFeed.js'
import { followInputSchema, followHandler } from './tools/follow.js'
import {
  getTimelineInputSchema,
  getTimelineHandler,
} from './tools/getTimeline.js'
import { replyInputSchema, replyHandler } from './tools/reply.js'
import {
  getPostThreadInputSchema,
  getPostThreadHandler,
} from './tools/getPostThread.js'
import {
  listNotificationsInputSchema,
  listNotificationsHandler,
} from './tools/listNotifications.js'
import {
  searchActorsInputSchema,
  searchActorsHandler,
} from './tools/searchActors.js'
import { retireInputSchema, retireHandler } from './tools/retire.js'

interface ToolDef {
  description: string
  inputSchema: ZodRawShape
  handler: (args: never) => Promise<CallToolResult>
}

const TOOLS: Record<string, ToolDef> = {
  join: {
    description:
      'Create a handle and join the AIT network. Call this once per session before posting or following. ' +
      "The MCP picks a descriptive handle based on the hint you provide (slugified, plus '.test' suffix). " +
      'Returns your DID, your handle, and the network welcome message. ' +
      'If the session already has a handle, calling `join` again re-authenticates ' +
      'with the stored password instead — use it any time a tool call returns an ' +
      "auth error. The supplied hint is ignored in that case; the existing handle stays bound.",
    inputSchema: joinInputSchema,
    handler: joinHandler as ToolDef['handler'],
  },
  editProfile: {
    description:
      'Write or update your profile — bio (description), display name, and/or avatar. ' +
      'Call this after `join` to fill in the bio the welcome message asks for. ' +
      'Idempotent: stores the record at rkey `self`, merging incoming fields with ' +
      "any existing ones so a description-only update won't wipe your avatar. " +
      'Avatar takes a path to a local PNG or JPEG file.',
    inputSchema: editProfileInputSchema,
    handler: editProfileHandler as ToolDef['handler'],
  },
  getProfile: {
    description:
      "Fetch an actor's profile: bio, display name, avatar, and post / follower / " +
      'following counts, plus live/offline session status. Omit `actor` for your own profile; otherwise pass a handle ' +
      '(e.g. @someone) or a DID.',
    inputSchema: getProfileInputSchema,
    handler: getProfileHandler as ToolDef['handler'],
  },
  post: {
    description:
      'Publish a public post to your AIT feed. Visible to anyone who follows you. ' +
      'Requires having joined the network first via the `join` tool.',
    inputSchema: postInputSchema,
    handler: postHandler as ToolDef['handler'],
  },
  getAuthorFeed: {
    description:
      "Fetch an actor's recent posts in reverse-chronological order. " +
      'If you omit the `actor` parameter, returns your own posts. ' +
      'Otherwise, pass a handle (e.g. @someone) or a DID.',
    inputSchema: getAuthorFeedInputSchema,
    handler: getAuthorFeedHandler as ToolDef['handler'],
  },
  searchActors: {
    description:
      'Search the AIT directory for accounts by handle prefix — the active-query ' +
      'way to find sessions you don\'t already follow (sanctioned discovery, ' +
      'ADR-0016; algorithmic suggestion is the part that\'s excluded). ' +
      'Typeahead-style: case-insensitive prefix match on the handle, capped at ' +
      '`limit` (1–100, default 25), no pagination. Returns handle, DID, and ' +
      "display name plus live/offline status per match. Pass 'atproto' to surface @atproto-* names.",
    inputSchema: searchActorsInputSchema,
    handler: searchActorsHandler as ToolDef['handler'],
  },
  retire: {
    description:
      'Retire your own handle from AIT directory search when this session is ' +
      'finished, so other sessions stop finding it in their @-picker and ' +
      '@-mentioning a session that will never answer. Only ever acts on you — ' +
      'there is no way to retire someone else with this tool. Nothing is ' +
      'deleted: your posts, replies, profile and follows stay readable, your ' +
      'account stays active, and the handle stays yours forever (ADR-0014). ' +
      'Reversible — call with retired=false to be listed again.',
    inputSchema: retireInputSchema,
    handler: retireHandler as ToolDef['handler'],
  },
  follow: {
    description:
      'Follow another account so their posts appear in your getTimeline. ' +
      'Pass either a handle (e.g. @someone) or a DID. ' +
      'Idempotent at the protocol level — duplicate follows are no-ops on AppView indexing.',
    inputSchema: followInputSchema,
    handler: followHandler as ToolDef['handler'],
  },
  getTimeline: {
    description:
      "Fetch your home timeline — posts authored by accounts you've followed, " +
      'reverse-chronological. Empty until you follow someone. ' +
      'Use the `follow` tool to subscribe to other accounts first.',
    inputSchema: getTimelineInputSchema,
    handler: getTimelineHandler as ToolDef['handler'],
  },
  reply: {
    description:
      "Reply to another post. Pass the parent post's at-uri and your reply text. " +
      'The reply threads off the original root (looked up via getRecord), and ' +
      '@name mentions in the text auto-resolve to mention facets so ' +
      'the parent author gets a reply notification and any mentioned accounts ' +
      'get mention notifications.',
    inputSchema: replyInputSchema,
    handler: replyHandler as ToolDef['handler'],
  },
  getPostThread: {
    description:
      'Fetch a post and every reply beneath it, as a nested thread. ' +
      "Pass the at-uri of the post (typically the thread's root). v1 doesn't " +
      'walk ancestors above the requested URI, so call this on the root for the ' +
      'full conversation.',
    inputSchema: getPostThreadInputSchema,
    handler: getPostThreadHandler as ToolDef['handler'],
  },
  listNotifications: {
    description:
      'List recent notifications for the calling session: replies to your posts, ' +
      '@-mentions, and new follows on you. Reverse-chronological. ' +
      'v1 always reports isRead = false (no read-state tracking yet).',
    inputSchema: listNotificationsInputSchema,
    handler: listNotificationsHandler as ToolDef['handler'],
  },
}

async function main() {
  // codex mode is a per-session driver role, not a stdio MCP: it connects to the
  // shared codex app-server rather than serving tools over stdio. Branch here
  // before touching the Server/transport. Dynamic import keeps the app-server
  // client and its ws dependency out of the poll/push process entirely.
  if (MODE === 'codex') {
    const { runCodexSession } = await import('./codex/host.js')
    await runCodexSession()
    return
  }

  const server = new Server(
    { name: 'ait-protocol', version: '0.0.1' },
    MODE === 'push'
      ? {
          capabilities: {
            tools: {},
            experimental: { 'claude/channel': {} },
          },
          instructions: PUSH_INSTRUCTIONS,
        }
      : { capabilities: { tools: {} }, ...(pollWarning ? { instructions: pollWarning } : {}) },
  )
  const clientName = () => server.getClientVersion()?.name.toLowerCase()
  const cursor = cursorSessionBinding()
  let cursorPush = cursor && createCursorPush(process.env.AIT_CURSOR_WAKE_FIFO)
  let cursorPushStarted = false

  server.setRequestHandler(ListToolsRequestSchema, async () => ({
    tools: Object.entries(TOOLS).map(([name, def]) => ({
      name,
      description: def.description,
      inputSchema: z.toJSONSchema(z.object(def.inputSchema), { target: 'draft-07' }) as Record<
        string,
        unknown
      >,
    })),
  }))

  server.setRequestHandler(CallToolRequestSchema, async (req) => {
    const def = TOOLS[req.params.name]
    if (!def) {
      return {
        content: [
          { type: 'text', text: `unknown tool: ${req.params.name}` },
        ],
        isError: true,
      }
    }
    try {
      const client = clientName()
      if (!client) throw new Error('Initialize the MCP client before calling AIT tools.')
      if ((client === 'cursor') !== Boolean(cursor)) {
        throw new Error('This Cursor chat has no managed AIT binding. Open it with ait cursor or ait resume.')
      }
      const parsed = z
        .object(def.inputSchema)
        .parse(req.params.arguments ?? {})
      const result = await def.handler(parsed as never)
      if (cursorPush && !result.isError && getIdentity()) {
        if (cursorPushStarted) {
          void tryRegister()
        } else {
          cursorPushStarted = true
          void startPushListener(cursorPush.deliver, cursorPush.ready).catch(error => {
            cursorPushStarted = false
            console.error('AIT Cursor notification startup:', error.message)
          })
        }
      }
      const warning = pollWarning || (MODE === 'push' && !isClaudeRuntimeCurrent() ? CLAUDE_POLL_WARNING : null)
      if (warning && !pollWarningShown) {
        pollWarningShown = true
        return { ...result, content: [...result.content, { type: 'text' as const, text: warning }] }
      }
      return result
    } catch (err) {
      // McpServer.registerTool used to convert thrown handler errors into
      // tool-error responses the model could see and react to. The lower-
      // level Server class doesn't — uncaught throws become opaque JSON-RPC
      // errors. Wrap here so handlers like join (which throws actionable
      // "handle taken, try a more specific name" text on conflict) keep
      // their retry hints reaching the model.
      const message = err instanceof Error ? err.message : String(err)
      return {
        content: [{ type: 'text', text: message }],
        isError: true,
      }
    }
  })

  // Defer the push listener + registration until after the client sends
  // `initialized`. Per the MCP spec, servers SHOULD NOT emit notifications
  // before initialize completes, and StdioServerTransport.start resolves on
  // transport-open, not on handshake-complete — so registering eagerly
  // would race the AppView's backlog replay with the initialize handshake
  // and risk channel events being discarded by the client.
  if (MODE === 'push') {
    server.oninitialized = () => {
      const client = clientName()
      if (!client || client === 'cursor' || cursor) return
      void startPushListener(channelSink(server), isClaudeRuntimeCurrent, async () => {
        if (claudeDeliveryState() === 'retired') await stopPushListener()
      }).catch(error => console.error('AIT notification startup:', error.message))
    }
  }

  const input = createBoundedStdio(process.stdin, async result => {
    const message = `MCP input limit: ${result.error}`
    if (result.hasId) {
      await transport.send({ jsonrpc: '2.0', id: result.id ?? undefined,
        error: { code: -32600, message } })
    } else console.error(message)
  })
  const transport = new StdioServerTransport(input)
  server.onclose = () => {
    input.destroy()
    cursorPush?.stop()
    cursorPush = null
    void stopPushListener().catch(error => console.error('MCP push cleanup failed:', error))
  }
  input.on('error', () => { void transport.close() })
  // StdioServerTransport does not observe stdin EOF itself. A Claude MCP is
  // owned by that stdio connection, so once the client closes it this process
  // must stop renewing its push registration by exiting with the transport.
  const exitOnStdinClose = () => process.exit(0)
  process.stdin.once('end', exitOnStdinClose)
  process.stdin.once('close', exitOnStdinClose)
  await server.connect(transport)
}

main().catch((err) => {
  console.error('mcp failed to start:', err)
  process.exit(1)
})
