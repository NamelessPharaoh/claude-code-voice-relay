import { expect, mock, test } from 'claude-code/testing'

type Reply = { status: number; text: string }

type Server = 'app' | 'python'
// server: which one answers when `up` at the start (default: the app when installed, else Python)
type Machine = { installed?: boolean; up?: boolean; answers?: boolean; decision?: string; server?: Server }

function setup(on: any, replies: Reply[], env: Record<string, string> = {}, machine: Machine = {}) {
  const started: { argv: readonly string[]; env?: Record<string, string> }[] = []
  const ran: string[] = []
  const submitted: { text: string; asUser?: boolean }[] = []
  const opened: string[] = []
  const linked: string[] = []
  const calls: string[] = []
  const waiting: Record<string, unknown>[] = []
  const statuses: string[] = []
  const state = {
    up: machine.up === true,
    id: 'session-1',
    server: machine.server ?? ((machine.installed ? 'app' : 'python') as Server),
  }
  const done = (exitCode: number, stdout = '') => ({
    value: { exitCode, stdout, stderr: '', isStdoutTruncated: false, isStderrTruncated: false },
  })

  on('session.start', () => ({ cwd: '/work/shop' }))
  on('session.end', ($: any, e: any) => ({ sessionId: e.sessionId }))
  on('command.register', ($: any, e: any) => ({ value: { command: e.name } }))
  on('ui.status', ($: any, e: any) => {
    if (typeof e.text === 'string') statuses.push(e.text)
    return { value: undefined }
  })
  on('env.get', ($: any, e: any) => ({ value: env[e.name] ?? '/home/op' }))
  on('fs.read', () => ({ value: 'token-1\n' }))
  on('session.id', () => ({ value: state.id }))
  on('session.cwd', () => ({ value: '/work/shop' }))
  on('process.run', ($: any, e: any) => {
    ran.push(e.argv.join(' '))
    if (e.argv[0] === 'mdfind') return done(0, machine.installed ? '/Applications/VoiceRelay.app\n' : '')
    if (e.argv[0] === 'open') {
      if (!machine.installed) return done(1)
      // a server already on the port keeps it: the app cannot listen there
      if (!state.up) state.server = 'app'
      state.up = state.up || machine.answers !== false
      return done(0)
    }
    started.push({ argv: e.argv, env: e.init?.env })
    state.up = true
    state.server = 'python'
    return done(0, 'started')
  })
  on('prompt.submit', ($: any, e: any) => {
    submitted.push({ text: e.text, asUser: e.origin.kind === 'plugin' ? e.origin.asUser : undefined })
    return { text: e.text }
  })
  on('http.fetch', ($: any, e: any) => {
    const path = new URL(e.url).pathname
    const reply = (status: number, text = '') => ({ value: { status, ok: status < 300, headers: {}, text } })
    if (path !== '/claude/next') calls.push(`${path} ${e.init?.headers?.['x-claude-session'] ?? ''}`.trim())
    if (path === '/claude/health') {
      const app = state.server === 'app' ? { server: 'app' } : {}
      return state.up ? reply(200, JSON.stringify({ service: 'voice-relay', problems: [], ...app })) : reply(502)
    }
    if (path === '/claude/link') {
      const body = JSON.parse(e.init.body)
      linked.push(`${body.name} ${body.cwd}`)
      return reply(200, JSON.stringify({ name: 'shop' }))
    }
    if (path === '/desktop/open') {
      opened.push(JSON.parse(e.init.body).page)
      return reply(204)
    }
    if (path === '/desktop/quit') state.up = false
    if (path === '/claude/waiting') {
      const body = JSON.parse(e.init.body)
      waiting.push(body)
      if (machine.decision !== undefined && body.cleared !== true) {
        replies.push({ status: 200, text: JSON.stringify({ kind: 'decision', text: `${machine.decision}:${body.id}` }) })
      }
    }
    const next = path === '/claude/next' ? (replies.shift() ?? { status: 503, text: '' }) : { status: 204, text: '' }
    return reply(next.status, next.text)
  })
  return { started, ran, submitted, opened, linked, calls, waiting, statuses, replies, state }
}

function command(args: string) {
  return { command: 'voice-relay', args, origin: { kind: 'composer' as const }, presentation: { isFullscreen: false, columns: 80 } }
}

test('/voice-relay starts the server, links the session by folder and submits a voice task', { options: { port: 7999 } }, async ($, on) => {
  const clock = mock.clock(on)
  const task = { status: 200, text: JSON.stringify({ kind: 'task', text: 'The operator says: "run the lint"' }) }
  const run = setup(on, [task])
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work/shop' })
  const answer = await $.command.run(command(''))
  expect(answer.text).toContain('http://127.0.0.1:7999/voice')
  await clock.advance(2000)
  await clock.settle()

  expect(run.started).toHaveLength(1)
  expect(run.started[0]?.argv.slice(-2)).toEqual(['voice-relay', 'start'])
  expect(run.started[0]?.env).toEqual({ VOICE_RELAY_PORT: '7999' })
  expect(run.linked).toEqual(['shop /work/shop'])
  expect(run.opened).toEqual(['client'])
  expect(run.submitted).toEqual([{ text: 'The operator says: "run the lint"', asUser: true }])
  await $.command.run(command('off'))
  await clock.settle()
})

test('/voice-relay links again after the server forgot the session', { options: { port: 7999 } }, async ($, on) => {
  const clock = mock.clock(on)
  const run = setup(on, [{ status: 409, text: '' }])
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work/shop' })
  await $.command.run(command(''))
  await clock.advance(2000)
  await clock.settle()
  expect(run.linked).toEqual(['shop /work/shop', 'shop /work/shop'])
  await $.command.run(command('off'))
  await clock.settle()
})

test('after /clear the link ends, and /voice-relay links the new session id', { options: { port: 7999 } }, async ($, on) => {
  const clock = mock.clock(on)
  const run = setup(on, [])
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work/shop' })
  await $.command.run(command(''))
  await clock.advance(2000)
  await clock.settle()
  await $.session.end({ reason: 'clear', sessionId: 'session-1', resume: { id: 'session-1' } } as any)
  run.state.id = 'session-2'
  await $.command.run(command(''))
  await clock.advance(2000)
  await clock.settle()
  expect(run.calls.filter(call => /link/.test(call))).toEqual([
    '/claude/link session-1',
    '/claude/unlink session-1',
    '/claude/link session-2',
  ])
  await $.command.run(command('off'))
  await clock.settle()
})

test('a session started with VOICE_RELAY_LINK=1 links with no command', { options: { port: 7999 } }, async ($, on) => {
  const clock = mock.clock(on)
  const run = setup(on, [], { VOICE_RELAY_LINK: '1' })
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work/shop' })
  await clock.advance(2000)
  await clock.settle()
  expect(run.linked).toEqual(['shop /work/shop'])
  await $.command.run(command('off'))
  await clock.settle()
})

test('/voice-relay launches the menu bar app when it is installed', { options: { port: 7999 } }, async ($, on) => {
  const clock = mock.clock(on)
  const run = setup(on, [], {}, { installed: true })
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work/shop' })
  await $.command.run(command(''))
  await clock.advance(2000)
  await clock.settle()

  expect(run.ran).toContain('open -b dev.voice-relay.app')
  expect(run.started).toEqual([])
  expect(run.linked).toEqual(['shop /work/shop'])
  expect(run.opened).toEqual(['client'])
  await $.command.run(command('off'))
  await clock.settle()
})

test('/voice-relay classic stops the app and starts the server', { options: { port: 7999 } }, async ($, on) => {
  const clock = mock.clock(on)
  const run = setup(on, [], {}, { installed: true, up: true })
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work/shop' })
  await $.command.run(command('classic'))
  await clock.advance(2000)
  await clock.settle()

  expect(run.calls).toContain('/desktop/quit session-1')
  expect(run.ran.filter(line => line.startsWith('open'))).toEqual([])
  expect(run.started).toHaveLength(1)
  expect(run.started[0]?.argv.slice(-2)).toEqual(['voice-relay', 'start'])
  expect(run.linked).toEqual(['shop /work/shop'])
  await $.command.run(command('off'))
  await clock.settle()
})

test('a voice decision answers a permission prompt', { options: { port: 7999 } }, async ($, on) => {
  const clock = mock.clock(on)
  const run = setup(on, [], {}, { installed: true, decision: 'allow' })
  const beneath: string[] = []
  on('classic.PermissionRequest', () => {
    beneath.push(run.calls.at(-1) ?? '')
    return {}
  })
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work/shop' })
  await $.command.run(command(''))
  await clock.advance(2000)
  await clock.settle()
  const asked = $.classic.PermissionRequest({ tool_name: 'Bash', tool_input: { command: 'npm test' } })
  await clock.settle()
  expect(run.calls).toContain('/claude/waiting session-1')
  expect(beneath).toEqual([])
  await clock.advance(5000)

  expect((await asked).decision).toEqual({ behavior: 'allow' })
  await $.command.run(command('off'))
  await clock.settle()
})

test('a voice deny answers a permission prompt', { options: { port: 7999 } }, async ($, on) => {
  const clock = mock.clock(on)
  setup(on, [], {}, { installed: true, decision: 'deny' })
  on('classic.PermissionRequest', () => ({}))
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work/shop' })
  await $.command.run(command(''))
  await clock.advance(2000)
  await clock.settle()
  const asked = $.classic.PermissionRequest({ tool_name: 'Bash', tool_input: { command: 'git push' } })
  await clock.settle()
  await clock.advance(5000)

  expect((await asked).decision).toEqual({ behavior: 'deny', message: 'Denied by voice' })
  await $.command.run(command('off'))
  await clock.settle()
})

test('no decision in time falls through to the screen', { options: { port: 7999 } }, async ($, on) => {
  const clock = mock.clock(on)
  const run = setup(on, [], {}, { installed: true })
  const beneath: string[] = []
  on('classic.PermissionRequest', () => {
    beneath.push('screen')
    return {}
  })
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work/shop' })
  await $.command.run(command(''))
  await clock.advance(2000)
  await clock.settle()
  const asked = $.classic.PermissionRequest({ tool_name: 'Bash', tool_input: { command: 'npm test' } })
  await clock.settle()
  expect(run.calls).toContain('/claude/waiting session-1')
  await clock.advance(29_000)
  expect(beneath).toEqual([])
  await clock.advance(1_000)

  expect((await asked).decision).toBeUndefined()
  expect(beneath).toEqual(['screen'])
  await $.command.run(command('off'))
  await clock.settle()
})

test('the app answers no health: the status line points to classic', { options: { port: 7999 } }, async ($, on) => {
  const clock = mock.clock(on)
  const run = setup(on, [], {}, { installed: true, answers: false })
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work/shop' })
  await $.command.run(command(''))
  await clock.advance(11_000)

  expect(run.started).toEqual([])
  expect(run.linked).toEqual([])
  expect(run.statuses.at(-1)).toContain('/voice-relay classic')
})

test('a second prompt while one is held goes to the screen unannounced', { options: { port: 7999 } }, async ($, on) => {
  const clock = mock.clock(on)
  const run = setup(on, [], {}, { installed: true })
  on('classic.PermissionRequest', () => ({}))
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work/shop' })
  await $.command.run(command(''))
  await clock.advance(2000)
  await clock.settle()
  const first = $.classic.PermissionRequest({ tool_name: 'Bash', tool_input: { command: 'npm test' } })
  await clock.settle()
  const second = await $.classic.PermissionRequest({ tool_name: 'Bash', tool_input: { command: 'git push' } })

  expect(second.decision).toBeUndefined()
  expect(run.waiting).toEqual([{ action: 'Bash npm test', id: expect.any(String) }])
  await clock.advance(30_000)
  await first
  await $.command.run(command('off'))
  await clock.settle()
})

test('a prompt that falls through is cleared in the app, and its late decision answers nothing', { options: { port: 7999 } }, async ($, on) => {
  const clock = mock.clock(on)
  const run = setup(on, [], {}, { installed: true })
  on('classic.PermissionRequest', () => ({}))
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work/shop' })
  await $.command.run(command(''))
  await clock.advance(2000)
  await clock.settle()
  const first = $.classic.PermissionRequest({ tool_name: 'Bash', tool_input: { command: 'npm test' } })
  await clock.settle()
  await clock.advance(30_000)
  expect((await first).decision).toBeUndefined()
  const old = run.waiting[0]?.id
  expect(run.waiting[1]).toEqual({ action: '', id: old, cleared: true })

  const second = $.classic.PermissionRequest({ tool_name: 'Bash', tool_input: { command: 'git push' } })
  await clock.settle()
  expect(run.waiting[2]?.id).not.toBe(old)
  run.replies.push({ status: 200, text: JSON.stringify({ kind: 'decision', text: `allow:${old}` }) })
  await clock.advance(30_000)
  expect((await second).decision).toBeUndefined()
  await $.command.run(command('off'))
  await clock.settle()
})

test('a relink to the Python server stops holding prompts', { options: { port: 7999 } }, async ($, on) => {
  const clock = mock.clock(on)
  const run = setup(on, [], {}, { installed: true })
  on('classic.PermissionRequest', () => ({}))
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work/shop' })
  await $.command.run(command(''))
  await clock.advance(2000)
  await clock.settle()
  // the app quit and the Python server took the port: it forgot the session
  run.state.server = 'python'
  run.replies.push({ status: 409, text: '' })
  await clock.advance(5000)
  await clock.settle()
  expect(run.linked).toEqual(['shop /work/shop', 'shop /work/shop'])

  const asked = await $.classic.PermissionRequest({ tool_name: 'Bash', tool_input: { command: 'npm test' } })
  expect(asked.decision).toBeUndefined()
  expect(run.waiting).toEqual([{ action: 'Bash npm test' }])
  await $.command.run(command('off'))
  await clock.settle()
})

test('the app is installed but the Python server answers: no prompt is held', { options: { port: 7999 } }, async ($, on) => {
  const clock = mock.clock(on)
  const run = setup(on, [], {}, { installed: true, up: true, server: 'python' })
  on('classic.PermissionRequest', () => ({}))
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work/shop' })
  await $.command.run(command(''))
  await clock.advance(2000)
  await clock.settle()
  expect(run.linked).toEqual(['shop /work/shop'])

  const asked = await $.classic.PermissionRequest({ tool_name: 'Bash', tool_input: { command: 'npm test' } })
  expect(asked.decision).toBeUndefined()
  expect(run.waiting).toEqual([{ action: 'Bash npm test' }])
  await $.command.run(command('off'))
  await clock.settle()
})

test('Spotlight misses the app but the app answers: prompts are held for it', { options: { port: 7999 } }, async ($, on) => {
  const clock = mock.clock(on)
  const run = setup(on, [], {}, { installed: false, up: true, server: 'app', decision: 'allow' })
  on('classic.PermissionRequest', () => ({}))
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work/shop' })
  await $.command.run(command(''))
  await clock.advance(2000)
  await clock.settle()
  expect(run.started).toEqual([])

  const asked = $.classic.PermissionRequest({ tool_name: 'Bash', tool_input: { command: 'npm test' } })
  await clock.settle()
  expect(run.waiting[0]).toEqual({ action: 'Bash npm test', id: expect.any(String) })
  await clock.advance(5000)
  expect((await asked).decision).toEqual({ behavior: 'allow' })
  await $.command.run(command('off'))
  await clock.settle()
})
