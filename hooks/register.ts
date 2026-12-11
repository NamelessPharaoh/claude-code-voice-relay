import type { EngineInterface, NextBudget, PermissionRequestDecision, PluginOptions, Register } from 'claude-code'

const RETRY_MS = 5000
const START_MS = 600_000 // the first start installs the server
const LINE_CHARS = 400
const TARGET_CHARS = 60
const HISTORY_CHARS = 24_000 // the newest messages of the session, about 6k tokens
const MESSAGE_CHARS = 4_000
const TOKEN_FILE = '.config/voice-relay/token'
const REMINDER = /<system-reminder>[\s\S]*?<\/system-reminder>/g
const STOPPED =
  'The operator stopped the previous request before it finished. Resume it only if this prompt asks for it.'
const ABORTED = '(The operator stopped this turn before it finished.)'
const UV = 'https://docs.astral.sh/uv/getting-started/installation/'
const APP_ID = 'dev.voice-relay.app'
const PROBE_MS = 5000
const APP_START_MS = 10_000
const APP_QUIT_MS = 5000
const HEALTH_MS = 500
const PERMISSION_HOLD_SECONDS = 30 // the most a prompt is held; the hook budget usually ends it sooner
const BUDGET_SPARE_MS = 1000 // own time the hook keeps after the hold, to answer
const DENIED = 'Denied by voice'

type Command = { kind: 'task' | 'abort' | 'context' | 'decision'; text: string }
type Reply = { status: number; text: string }
type Waiter = { id: string; done: (verdict?: string) => void }
type Link = {
  on: boolean
  polling: boolean
  base: string
  attempt: number // a newer /voice-relay or off ends an older connect
  name?: string
  headers?: Record<string, string>
  running?: string
  stopped?: boolean
  app?: boolean // the server that answers is the menu bar app, the one that sends decisions; set on each link
  waiter?: Waiter // the one permission prompt held for a voice decision
}

export const register: Register = (on, options) => {
  const link: Link = { on: false, polling: false, attempt: 0, base: `http://127.0.0.1:${options.port || 7860}` }

  on('session.start', async ($, e, next) => {
    const started = await next(e)
    await $.command.register({
      name: 'voice-relay',
      description: 'Talk to this session by voice. /voice-relay settings, classic, off, quit.',
      argumentHint: '[settings|classic|off|quit]',
    })
    if ((await $.env.get('VOICE_RELAY_LINK')) === '1') void installed($).then(app => connect($, link, options, app))
    return started
  })

  on('command.run', { command: 'voice-relay' }, async ($, e) => {
    const args = e.args.trim()
    if (args === 'off' || args === 'quit') {
      link.attempt += 1
      link.on = false
      link.waiter?.done()
      $.ui.status(undefined)
      void call($, link, args === 'quit' ? '/desktop/quit' : '/claude/unlink', {})
      return { text: args === 'quit' ? 'The voice server stops for all sessions.' : 'Voice link off in this session.' }
    }
    if (args === 'settings') {
      void settings($, link, options)
      return { text: 'Voice relay settings opening.' }
    }
    if (args === 'classic') {
      void classic($, link, options)
      return { text: `Voice link starting on the classic server. The voice window opens at ${link.base}/voice.` }
    }
    const app = await installed($)
    void connect($, link, options, app)
    return { text: app ? 'Voice link starting in the menu bar app.' : `Voice link starting. The voice window opens at ${link.base}/voice.` }
  }).catch(() => ({ text: 'The voice link did not start. Run /voice-relay again.' }))

  on('session.end', async ($, e, next) => {
    link.waiter?.done()
    if (link.on) await call($, link, '/claude/unlink', {})
    // after /clear the process goes on under a new session id: nothing of this link holds
    Object.assign(link, { on: false, attempt: link.attempt + 1, name: undefined, headers: undefined, running: undefined, stopped: false })
    $.ui.status(undefined)
    return next(e)
  }).catch(($, e, next) => next(e))

  on('prompt.submit', async ($, e, next) => {
    const stopped = link.stopped === true
    link.stopped = false
    const submitted = await next(stopped ? { ...e, context: [...(e.context ?? []), STOPPED] } : e)
    if (link.on && e.origin.kind === 'composer' && e.text.trim() !== '') {
      void call($, link, '/claude/typed', { text: e.text })
    }
    return submitted
  }).catch(($, e, next) => next(e))

  on('turn.start', ($, e, next) => {
    if (e.agentId === undefined) link.running = e.turnId
    return next(e)
  })

  on('turn.step', async function* ($, e, next) {
    const step = yield* next(e)
    if (!link.on || e.agentId !== undefined || step.stopReason !== 'tool_use') return step
    const line = progress(step.answer, step.toolUses)
    if (line !== '') void call($, link, '/claude/progress', { line })
    return step
  })

  on('classic.PermissionRequest', async ($, e, next) => {
    // one prompt at a time is held for a voice decision; a second goes straight to the screen, unannounced
    if (!link.on || e.agent_id !== undefined || link.waiter !== undefined) return next(e)
    const action = `${e.tool_name} ${target(e.tool_input)}`.trim()
    if (!link.app) {
      // the classic server sends no decisions: today's order
      const decided = await next(e)
      if (decided.decision === undefined) void call($, link, '/claude/waiting', { action }).catch(() => undefined)
      return decided
    }
    const id = promptId()
    await call($, link, '/claude/waiting', { action, id })
    const said = verdict(await hold($, link, id, next.signal, next.budget))
    // on the screen now: the app stops taking a voice decision for it
    if (said === undefined) await call($, link, '/claude/waiting', { action: '', id, cleared: true })
    const decided = await next(e)
    // a voice allow never lifts a deny from beneath
    return said === undefined || decided.decision?.behavior === 'deny' ? decided : { ...decided, decision: said }
  })

  on('turn.complete', async ($, e, next) => {
    const completed = await next(e)
    if (e.agentId !== undefined) return completed
    if (link.running === e.turnId) link.running = undefined
    const answer = e.isAborted ? ABORTED : e.answer
    if (link.on && answer !== '') await call($, link, '/claude/answer', { answer })
    return completed
  })
}

/** Links the session and opens the voice window, which asks for any missing key itself. */
async function connect($: EngineInterface, link: Link, options: PluginOptions, app: boolean): Promise<void> {
  const attempt = ++link.attempt
  link.on = false
  if (!(await ready($, link, options, app)) || link.attempt !== attempt || !(await linkSession($, link))) return
  link.on = true
  if (!link.polling) void poll($, link)
  await call($, link, '/desktop/open', { page: 'client' })
}

async function settings($: EngineInterface, link: Link, options: PluginOptions): Promise<void> {
  if (await ready($, link, options, await installed($))) await call($, link, '/desktop/open', { page: 'settings' })
}

/** Stops the menu bar app (or whatever server answers), then links through the Python server. */
async function classic($: EngineInterface, link: Link, options: PluginOptions): Promise<void> {
  if (await up($, link)) {
    await call($, link, '/desktop/quit', {})
    if (!(await waitFor($, async () => !(await up($, link)), APP_QUIT_MS))) {
      $.ui.status('the voice app did not quit. Quit it from the menu bar, then run /voice-relay classic.')
      return
    }
  }
  await connect($, link, options, false)
}

/**
 * Starts the menu bar app when Spotlight finds it installed, else the Python server. Which server answers is
 * read from its health on each link, not from this.
 */
async function ready($: EngineInterface, link: Link, options: PluginOptions, app: boolean): Promise<boolean> {
  if (!app) return (await up($, link)) || (await start($, options))
  $.ui.status('starting the voice app')
  const opened = await $.process.run(['open', '-b', APP_ID], { timeoutMs: PROBE_MS }).catch(() => undefined)
  if (opened?.exitCode === 0 && (await waitFor($, () => up($, link), APP_START_MS))) return true
  $.ui.status('the voice app did not answer. Run /voice-relay classic to use the Python voice server instead.')
  return false
}

/**
 * True when an app with the bundle id is installed. Spotlight finds it by bundle id; `open -Ra` matches a
 * name and opens a Finder window. `mdfind` exits 0 on a miss too, with nothing on stdout.
 */
async function installed($: EngineInterface): Promise<boolean> {
  const found = await $.process
    .run(['mdfind', `kMDItemCFBundleIdentifier == '${APP_ID}'`], { timeoutMs: PROBE_MS })
    .catch(() => undefined)
  return found?.exitCode === 0 && found.stdout.trim() !== ''
}

async function start($: EngineInterface, options: PluginOptions): Promise<boolean> {
  $.ui.status('starting the voice server, the first start installs it')
  const root = $.plugin.root
  const started = await $.process
    .run(['uv', 'run', '--frozen', '--no-dev', '--quiet', '--project', root, 'voice-relay', 'start'], {
      cwd: root,
      env: { VOICE_RELAY_PORT: String(options.port || 7860) },
      timeoutMs: START_MS,
    })
    .catch((error: unknown) => String(error))
  if (typeof started === 'string') {
    const missing = /ENOENT|not found|no such file/i.test(started)
    $.ui.status(missing ? `install uv to run the voice server, see ${UV}` : `the voice server did not start: ${started}`)
    return false
  }
  if (started.exitCode !== 0) {
    const said = `${started.stderr}\n${started.stdout}`.trim().split('\n').at(-1)
    $.ui.status(`the voice server did not start: ${said || `exit code ${started.exitCode}`}`)
    return false
  }
  return true
}

async function linkSession($: EngineInterface, link: Link): Promise<boolean> {
  const cwd = await $.session.cwd()
  const folder = cwd.split(/[\\/]/).filter(Boolean).at(-1) ?? 'session'
  link.app = await isApp($, link)
  const reply = await call($, link, '/claude/link', { name: folder, cwd })
  if (reply.status !== 200) {
    $.ui.status(`the voice server answers ${reply.status || 'nothing'}`)
    return false
  }
  link.name = (JSON.parse(reply.text) as { name: string }).name
  $.ui.status(`connected as ${link.name}`)
  return true
}

async function poll($: EngineInterface, link: Link) {
  link.polling = true
  while (link.on) {
    const { status, text } = await call($, link, '/claude/next')
    if (!link.on) break
    if (status === 409) {
      if (!(await linkSession($, link))) await pause($, RETRY_MS)
    } else if (status === 200 || status === 204) {
      $.ui.status(`connected as ${link.name}`)
      if (status === 200) {
        await run($, JSON.parse(text) as Command, link).catch(error => $.ui.log(`A voice command failed: ${String(error)}`))
      }
    } else {
      $.ui.status(`the voice server answers ${status || 'nothing'}. Run /voice-relay to start it.`)
      await pause($, RETRY_MS)
    }
  }
  link.polling = false
}

async function run($: EngineInterface, command: Command, link: Link): Promise<void> {
  if (command.kind === 'task') {
    void $.prompt.submit({ text: command.text, asUser: true }).catch(() => $.ui.status('a voice task failed'))
  } else if (command.kind === 'context') {
    await call($, link, '/claude/context', { history: await history($) })
  } else if (command.kind === 'decision') {
    // `allow:<id>` or `deny:<id>`: it answers that prompt alone, and is dropped when it no longer waits
    const [said, id] = command.text.split(':')
    if (link.waiter !== undefined && link.waiter.id === id) link.waiter.done(said)
  } else if (command.kind === 'abort' && link.running !== undefined) {
    await $.turn.abort({ turnId: link.running })
    link.stopped = true
  }
}

/**
 * Waits for the voice decision on the waiting prompt, at most PERMISSION_HOLD_SECONDS. The hook's own-time
 * budget runs on through the wait (only `$` calls stop it), so the hold also ends before the budget does.
 */
function hold($: EngineInterface, link: Link, id: string, signal: AbortSignal, budget: NextBudget): Promise<string | undefined> {
  const ms = Math.min(PERMISSION_HOLD_SECONDS * 1000, budget.remainingMs - BUDGET_SPARE_MS)
  if (ms <= 0 || signal.aborted) return Promise.resolve(undefined)
  return new Promise(resolve => {
    const waiter: Waiter = {
      id,
      done: said => {
        timer.cancel()
        signal.removeEventListener('abort', ended)
        if (link.waiter === waiter) link.waiter = undefined
        resolve(said)
      },
    }
    const ended = () => waiter.done()
    const timer = $.clock.after(ms, ended)
    signal.addEventListener('abort', ended)
    link.waiter = waiter
  })
}

/** An id for one held prompt, so a decision answers it and no other. */
function promptId(): string {
  return Math.random().toString(36).slice(2, 10)
}

function verdict(text: string | undefined): PermissionRequestDecision | undefined {
  if (text === 'allow') return { behavior: 'allow' }
  if (text === 'deny') return { behavior: 'deny', message: DENIED }
  return undefined
}

/** Checks `ready` every HEALTH_MS until it holds, at most `ms`. */
async function waitFor($: EngineInterface, ready: () => Promise<boolean>, ms: number): Promise<boolean> {
  for (let waited = 0; ; waited += HEALTH_MS) {
    if (await ready()) return true
    if (waited >= ms) return false
    await pause($, HEALTH_MS)
  }
}

async function up($: EngineInterface, link: Link): Promise<boolean> {
  return $.http
    .fetch(`${link.base}/claude/health`)
    .then(reply => reply.status === 200 && reply.text.includes('voice-relay'))
    .catch(() => false)
}

/** True when the server that answers is the menu bar app. The Python server's health has no `server` field. */
async function isApp($: EngineInterface, link: Link): Promise<boolean> {
  return $.http
    .fetch(`${link.base}/claude/health`)
    .then(reply => reply.status === 200 && (JSON.parse(reply.text) as { server?: unknown }).server === 'app')
    .catch(() => false)
}

/** One bridge call: a POST with a body, else a GET. Status 0 means no answer. */
async function call($: EngineInterface, link: Link, path: string, body?: Record<string, string | boolean>): Promise<Reply> {
  link.headers ??= await headers($)
  if (link.headers === undefined) return { status: 0, text: '' }
  const init = body === undefined ? { headers: link.headers } : { method: 'POST', headers: link.headers, body: JSON.stringify(body) }
  const reply = await $.http.fetch(`${link.base}${path}`, init).catch(() => undefined)
  if (reply?.status === 401) link.headers = undefined
  return reply === undefined ? { status: 0, text: '' } : { status: reply.status, text: reply.text }
}

async function headers($: EngineInterface): Promise<Record<string, string> | undefined> {
  const home = (await $.env.get('HOME')) ?? (await $.env.get('USERPROFILE'))
  const token = await $.fs
    .read(`${home}/${TOKEN_FILE}`)
    .then(text => text.trim())
    .catch(() => undefined)
  if (home === undefined || token === undefined) return undefined
  return { authorization: `Bearer ${token}`, 'content-type': 'application/json', 'x-claude-session': await $.session.id() }
}

async function history($: EngineInterface): Promise<string> {
  const rows = (await $.session.messages())
    .map(row => ({ role: row.role, text: row.text.replace(REMINDER, '').trim() }))
    .filter(row => row.text !== '')
    .map(row => `${row.role === 'user' ? 'Operator' : 'Claude Code'}: ${clip(row.text, MESSAGE_CHARS)}`)
  const kept: string[] = []
  let size = 0
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index] ?? ''
    if (size + row.length > HISTORY_CHARS) break
    kept.unshift(row)
    size += row.length
  }
  const omitted = rows.length - kept.length
  return [omitted > 0 ? `(${omitted} earlier messages omitted)` : '', ...kept].filter(Boolean).join('\n\n')
}

function clip(text: string, chars: number): string {
  return text.length <= chars ? text : `${text.slice(0, chars)} (cut)`
}

function progress(text: string, uses: readonly { name: string; input: unknown }[]): string {
  const said = text.trim().slice(0, LINE_CHARS)
  const tools = uses.map(use => `${use.name} ${target(use.input)}`.trim()).join(', ')
  return [said, tools && `tools: ${tools}`].filter(part => part !== '').join(' | ')
}

function target(input: unknown): string {
  if (typeof input !== 'object' || input === null) return ''
  const fields = input as Record<string, unknown>
  const named = fields.file_path ?? fields.path ?? fields.pattern ?? fields.command
  return typeof named === 'string' ? named.slice(0, TARGET_CHARS) : ''
}

function pause($: EngineInterface, ms: number): Promise<void> {
  return new Promise(resolve => {
    $.clock.after(ms, resolve)
  })
}
