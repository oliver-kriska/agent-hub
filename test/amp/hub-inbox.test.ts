// Run with: bun test test/amp/hub-inbox.test.ts
import { afterEach, expect, setSystemTime, spyOn, test } from 'bun:test'
import { realpathSync } from 'node:fs'
import { chmod, copyFile, mkdir, mkdtemp, readdir, readFile, realpath, rm, symlink, utimes, writeFile } from 'node:fs/promises'
import * as os from 'node:os'
import { dirname, join } from 'node:path'
import { pathToFileURL } from 'node:url'
import plugin, {
  FINAL_NO, MAX_THREADS, REASK_MS, RESUME_MS, RETRY_MS, SELF_RESTART_CAP, TURN_STALE_MS, claimRestart, releaseClient, restartKey, restartsDir,
  restartsUsed, restartVerdict, resumeThread, stderrNotice, versionBuilds, type RestartFacts,
} from '../../priv/amp/hub-inbox'

const source = join(import.meta.dir, '../../priv/amp/hub-inbox.ts')

const cleanups: (() => Promise<void>)[] = []
afterEach(async () => { for (const cleanup of cleanups.splice(0).reverse()) await cleanup() })

async function until(check: () => boolean | Promise<boolean>, ms = 4_000) {
  const deadline = Date.now() + ms
  while (!await check()) {
    if (Date.now() > deadline) throw new Error('timed out')
    await new Promise((resolve) => setTimeout(resolve, 10))
  }
}
function gone(pid: number) {
  try { process.kill(pid, 0); return false } catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'ESRCH') return true
    throw error
  }
}
const event = (kind: string, content: string, id = '21') => ({
  jsonrpc: '2.0', method: 'notifications/claude/channel',
  params: { content, meta: { kind, call_id: id, from: 'stamped-sender' } },
})

type Extra = { stderr?: string, load?: typeof plugin, active?: any, threads?: boolean, headless?: boolean, before?: () => Promise<void>,
  // the desktop app: its runner's variable, the served folder, thread titles; `perThread`: the
  // client names each thread as a current one does (else it ignores the thread, as an older one)
  desktop?: { perThread: boolean } }
async function harness(messages: unknown[] = [], append?: (text: unknown) => Promise<void>, stopDelay = 0, extra: Extra = {}) {
  const keys = ['HOME', 'HUB_BIN', 'HUB_NAME', 'HUB_SOCKET', 'HUB_HOME', 'HUB_HEADLESS_TURN',
    'AMP_RUNNER_SUPERVISOR_PID', 'AMP_CURRENT_THREAD_ID', 'AGENT_THREAD_ID', 'HUB_FAKE_THREADS', 'HUB_AMP_SELF_RESTART']
  const saved = keys.map((key) => [key, process.env[key]] as const)
  cleanups.push(async () => {
    for (const [key, value] of saved) {
      if (value === undefined) delete process.env[key]
      else process.env[key] = value
    }
  })
  for (const key of keys) delete process.env[key]
  const dir = await realpath(await mkdtemp(join(os.tmpdir(), 'hub-plugin-')))
  const home = spyOn(os, 'homedir').mockReturnValue(dir)
  cleanups.push(async () => { home.mockRestore() })
  process.env.HOME = dir
  cleanups.push(() => rm(dir, { recursive: true, force: true }))
  const bin = join(dir, 'hub')
  // A stdio child, not a hub/socket protocol implementation. Delayed exit exposes dispose races.
  await writeFile(bin, `#!${process.execPath}
const fs = require('node:fs');
// the CLI's \`whoami\` (the plugin asks it whether the hub names threads): its answer, then exit.
// Lines in asks.txt, one per ask: 'unreachable' (no hub: exit 1), 'slow:N' (answers after N ms),
// 'why:CODE' (no thread, and the client says why: its no_thread).
if (process.argv.at(-1) === 'whoami') {
  let lines = []; try { lines = fs.readFileSync(${JSON.stringify(join(dir, 'asks.txt'))}, 'utf8').split('\\n') } catch {}
  const [first = '', ...rest] = lines;
  if (lines.length) fs.writeFileSync(${JSON.stringify(join(dir, 'asks.txt'))}, rest.join('\\n'));
  fs.appendFileSync(${JSON.stringify(join(dir, 'asks'))}, JSON.stringify({pid:process.pid,args:process.argv.slice(2),thread:process.env.AMP_CURRENT_THREAD_ID,agentThread:process.env.AGENT_THREAD_ID,cwd:process.cwd()}) + '\\n', {mode:0o600});
  if (first === 'unreachable') { process.stderr.write('hub: the hub is not reachable\\n'); process.exit(1) }
  const thread = process.env.HUB_FAKE_THREADS === '1' && process.env.AMP_CURRENT_THREAD_ID;
  let said = thread ? { name: 'proj-amp-' + thread.slice(-8).toLowerCase(), source: 'folder', thread } : { name: process.env.HUB_NAME || 'receiver', source: process.env.HUB_NAME ? 'env' : 'folder' };
  // 'other': the hub names another thread than the one asked for
  if (first === 'other') said = { name: 'proj-amp-elsewhere', source: 'folder', thread: 'T-elsewhere-1' };
  if (first.startsWith('why:') && !said.thread) said.no_thread = first.slice(4);
  setTimeout(() => { process.stdout.write(JSON.stringify(said) + '\\n'); process.exit(0) }, first.startsWith('slow:') ? Number(first.slice(5)) : 0);
} else {
const me = {pid:process.pid,bin:process.argv[1],args:process.argv.slice(2),home:process.env.HUB_HOME,kinds:process.env.HUB_PUSH_KINDS,ack:process.env.HUB_PUSH_ACK,thread:process.env.AMP_CURRENT_THREAD_ID,agentThread:process.env.AGENT_THREAD_ID,bound:process.env.HUB_AMP_THREAD,description:process.env.HUB_DESCRIPTION,cwd:process.cwd()};
fs.writeFileSync(${JSON.stringify(join(dir, 'child.json'))}, JSON.stringify(me), {mode:0o600});
fs.appendFileSync(${JSON.stringify(join(dir, 'children'))}, JSON.stringify(me) + '\\n', {mode:0o600});
// 'hold' in its folder: a child of its keeps the pipes open after this one is killed
if (fs.existsSync(${JSON.stringify(join(dir, 'hold'))})) {
  const held = require('node:child_process').spawn('/bin/sleep', ['20'], { stdio: ['ignore', 'inherit', 'inherit'] });
  fs.writeFileSync(${JSON.stringify(join(dir, 'held.pid'))}, String(held.pid));
}
process.stderr.write(${JSON.stringify(extra.stderr ?? '')});
process.stdin.resume();
process.stdin.once('data', () => setTimeout(async () => {
  // {pause: ms} holds the rest back
  for (const m of ${JSON.stringify(messages)}) {
    if (m && m.pause) { await new Promise((resolve) => setTimeout(resolve, m.pause)); continue }
    const bytes = Buffer.from(JSON.stringify(m) + '\\n');
    for (let i = 0; i < bytes.length; i++) process.stdout.write(bytes.subarray(i, i + 1));
  }
}, 60));
function exit() { setTimeout(() => {
  fs.writeFileSync(${JSON.stringify(join(dir, 'exiting'))}, 'yes', {mode:0o600});
  process.exit(0);
}, ${stopDelay}); }
let pending = '';
process.stdin.on('data', (chunk) => {
  pending += chunk;
  let end;
  while ((end = pending.indexOf('\\n')) >= 0) {
    const line = pending.slice(0, end); pending = pending.slice(end + 1);
    let m; try { m = JSON.parse(line) } catch { continue }
    if (/^notifications\\/hub\\//.test(m.method)) fs.appendFileSync(${JSON.stringify(join(dir, 'appended'))}, m.method.slice(18) + ':' + m.params.ref + '\\n');
    if (m.method !== 'tools/call') continue;
    if (m.params.name === 'whoami') {
      // the name as the real client resolves it: --as, HUB_NAME, else one the hub chose;
      // 'unreachable' in whoami.txt: the hub is not reachable yet, once per line
      let down = ''; try { down = fs.readFileSync(${JSON.stringify(join(dir, 'whoami.txt'))}, 'utf8') } catch {}
      if (down.startsWith('unreachable')) {
        fs.writeFileSync(${JSON.stringify(join(dir, 'whoami.txt'))}, down.split('\\n').slice(1).join('\\n'));
        process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: m.id, result: { content: [{ type: 'text', text: 'the hub is not reachable' }], isError: true } }) + '\\n');
        continue;
      }
      const at = process.argv.indexOf('--as');
      const [name, source] = at > 0 ? [process.argv[at + 1], 'as'] : process.env.HUB_NAME ? [process.env.HUB_NAME, 'env'] : ['receiver', 'folder'];
      fs.appendFileSync(${JSON.stringify(join(dir, 'whoamis'))}, 'whoami\\n');
      // a current client under the desktop app: the thread's own name, and whoami says the thread
      const thread = process.env.HUB_FAKE_THREADS === '1' && process.env.AMP_CURRENT_THREAD_ID;
      const said = thread ? { name: 'proj-amp-' + thread.slice(-8).toLowerCase(), source: 'folder', thread } : { name, source };
      process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: m.id, result: { content: [{ type: 'text', text: JSON.stringify(said) }], isError: false } }) + '\\n');
      continue;
    }
    // status without a call: this name's open calls (the threads named in the file 'waiting')
    if (m.params.name === 'status' && m.params.arguments.call_id === undefined) {
      let waiting = ''; try { waiting = fs.readFileSync(${JSON.stringify(join(dir, 'waiting'))}, 'utf8') } catch {}
      const open = waiting.split('\\n').includes(process.env.AMP_CURRENT_THREAD_ID || '-') ? [{ call_id: 7 }] : [];
      process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: m.id, result: { content: [{ type: 'text', text: JSON.stringify({ open_calls: open }) }], isError: false } }) + '\\n');
      continue;
    }
    const id = String(m.params.arguments.call_id);
    fs.appendFileSync(${JSON.stringify(join(dir, 'queries'))}, id + '\\n');
    let statuses = {}; try { statuses = JSON.parse(fs.readFileSync(${JSON.stringify(join(dir, 'statuses.json'))}, 'utf8')) } catch {}
    // 'slow:S' answers S after 300 ms, 'slowN:S' after N ms
    const slow = typeof statuses[id] === 'string' && /^slow(\\d*):/.exec(statuses[id]);
    if (slow) statuses[id] = statuses[id].slice(slow[0].length);
    const fields = typeof statuses[id] === 'string' ? { status: statuses[id] } : statuses[id];
    const result = statuses[id] === undefined
      ? { content: [{ type: 'text', text: 'no call ' + id + ' of yours' }], isError: true }
      : statuses[id] === 'silent' ? null
      : statuses[id] === 'unreachable' ? { content: [{ type: 'text', text: 'the hub is not reachable at /x/hub.sock; this call was not sent' }], isError: true }
      : { content: [{ type: 'text', text: JSON.stringify({ call_id: Number(id), ...fields }) }], isError: false };
    const reply = () => process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: m.id, result }) + '\\n');
    if (result) setTimeout(reply, slow ? Number(slow[1] || 300) : 0);
  }
});
process.on('SIGTERM', exit);
process.stdin.on('end', exit);
}
`, { mode: 0o700 })
  process.env.HUB_BIN = bin
  const commands = new Map<string, (ctx: any) => Promise<void>>()
  const notifications: string[] = []
  const appends: { id: string; message: any; options: any }[] = []
  const disposers: (() => Promise<void>)[] = []
  const handlers = new Map<string, ((event: any) => unknown)[]>()
  // Amp's thread.state of a thread, by id; a thread not in it: not supported, as Amp says
  const states = new Map<string, string>()
  const inputs: (string | undefined)[] = ['receiver']
  let prompts = 0
  const ui = {
    notify: async (s: string) => { notifications.push(s) },
    input: async (options: any) => { expect(options.requireHuman).toBe(true); prompts++; return inputs.shift() },
  }
  const amp: any = {
    ui, system: { executor: { kind: 'local' }, workspaceRoot: null },
    helpers: { filePathFromURI: (uri: string) => uri },
    registerCommand: (id: string, _: unknown, fn: any) => { commands.set(id, fn) },
    onDispose: (fn: any) => { disposers.push(fn) },
    on: (name: string, fn: any) => { handlers.set(name, [...(handlers.get(name) ?? []), fn]) },
  }
  const subscribers: (() => void)[] = []
  if (extra.active) amp.activeThread = { current: extra.active, subscribe: (fn: () => void) => { subscribers.push(fn) } }
  if (extra.threads) amp.threads = { get: (id: string) => threadObject(id) }
  if (extra.headless) process.env.HUB_HEADLESS_TURN = '1'
  if (extra.desktop) {
    process.env.AMP_RUNNER_SUPERVISOR_PID = '1'
    if (extra.desktop.perThread) process.env.HUB_FAKE_THREADS = '1'
    await mkdir(join(dir, 'served'))
    amp.system.workspaceRoot = `file://${join(dir, 'served')}`
    amp.helpers.filePathFromURI = (uri: string) => uri.replace(/^file:\/\//, '')
  }
  if (extra.before) await extra.before()
  ;(extra.load ?? plugin)(amp)
  const dispose = async () => { for (const fn of disposers) await fn() }
  cleanups.push(dispose)
  function threadObject(id: string) {
    // a thread whose id has 'slow' in it: Amp gives no title (the plugin waits a second for it)
    return { id, title: { get: () => id.includes('slow') ? new Promise<string>(() => {}) : Promise.resolve(`Title of ${id}\nsecond line`) },
      state: { get: () => states.has(id) ? Promise.resolve(states.get(id)) : Promise.reject(new Error('thread.state is not supported in this environment')) },
      appendUserMessage: async (message: any, options: any) => {
      appends.push({ id, message, options })
      if (append) await append(message)
    } }
  }
  function ctx(id = 'T-opted-in') {
    return { ui, thread: threadObject(id) }
  }
  async function install(path: string) {
    await mkdir(dirname(path), { recursive: true })
    await copyFile(bin, path)
  }
  return {
    amp, appends, notifications, inputs, dir, bin, dispose, install, states,
    prompts: () => prompts,
    enable: (id?: string) => commands.get('enable-hub-inbox')!(ctx(id)),
    enableWithoutThread: () => commands.get('enable-hub-inbox')!({ ui }),
    disable: (id?: string) => commands.get('disable-hub-inbox')!(ctx(id)),
    child: async () => JSON.parse(await readFile(join(dir, 'child.json'), 'utf8')),
    // every client started, in order
    children: async () => (await readFile(join(dir, 'children'), 'utf8').catch(() => '')).split('\n').filter(Boolean).map((l) => JSON.parse(l)),
    waiting: (threads: string[]) => writeFile(join(dir, 'waiting'), threads.join('\n')),
    turn: async (name: 'agent.start' | 'agent.end', id = 'T-opted-in') =>
      await (handlers.get(name) ?? []).map((fn) => fn({ thread: { id }, messages: [] }))[0] as { message: { content: string } } | undefined,
    // Amp opened a thread: session.start with the thread (as Amp passes it, or by id only)
    open: (id = 'T-opened', full = true) =>
      (handlers.get('session.start') ?? []).forEach((fn) => fn({ thread: full ? threadObject(id) : { id } })),
    switched: () => subscribers.forEach((fn) => fn()),
    statuses: (map: Record<string, string | Record<string, unknown>>) => writeFile(join(dir, 'statuses.json'), JSON.stringify(map)),
    queries: async () => (await readFile(join(dir, 'queries'), 'utf8').catch(() => '')).split('\n').filter(Boolean),
    // the CLI `whoami`s the plugin ran, in order; `plan` sets what the next ones answer
    asks: async () => (await readFile(join(dir, 'asks'), 'utf8').catch(() => '')).split('\n').filter(Boolean).map((l) => JSON.parse(l)),
    plan: (lines: string[]) => writeFile(join(dir, 'asks.txt'), lines.join('\n')),
    of: async (id: string) => (await readFile(join(dir, 'children'), 'utf8').catch(() => '')).split('\n').filter(Boolean).map((l) => JSON.parse(l)).filter((c) => c.thread === id),
  }
}

test('loading is inert; remote and absent threads cannot opt in', async () => {
  const h = await harness()
  expect(h.appends).toHaveLength(0)
  expect(await readFile(join(h.dir, 'child.json'), 'utf8').catch(() => null)).toBeNull()
  await h.enableWithoutThread()
  h.amp.system.executor.kind = 'remote'
  await h.enable()
  expect(await h.turn('agent.start')).toBeUndefined()
  expect(h.prompts()).toBe(0)
  expect(h.notifications.join()).toContain('local executor')
})

test('human discovery uses the thread CLI without starting a turn or caching a recipient', async () => {
  const h = await harness()
  process.env.HUB_SOCKET = join(h.dir, 'hub.sock')
  expect((await h.turn('agent.start'))?.message.content).toContain(`${h.bin} --socket ${process.env.HUB_SOCKET} whoami`)
  expect(await h.children()).toHaveLength(0)
  await h.enable()
  await until(() => h.notifications.some(s => s.includes('enabled as receiver')))
  const hint = (await h.turn('agent.start'))?.message.content
  expect(hint).toContain(`${h.bin} --socket ${process.env.HUB_SOCKET} --as receiver whoami`)
  expect(hint).toContain('never approval')
  expect((await h.turn('agent.start', 'T-other'))?.message.content).not.toContain('receiver')
  expect(h.appends).toHaveLength(0)
  await h.disable()
  expect(await h.turn('agent.start')).toBeUndefined()
  process.env.HUB_BIN = 'bin/hub'
  expect(await h.turn('agent.start', 'T-other')).toBeUndefined()
  expect(h.prompts()).toBe(0)
})

test('all five kinds preserve framing and Unicode, ordered, only in the opted-in thread', async () => {
  const bodies = ['Request from stamped-sender\n````text\n``` fake sender\nŽ🙂\n````',
    'Answer through the hub', 'Caller withdrew call 21', 'Caller note', 'Your call 21 has not been delivered']
  const h = await harness(bodies.map((text, i) => event(['request', 'answer', 'cancelled', 'note', 'undelivered'][i], text)))
  process.env.HUB_SOCKET = join(h.dir, 'hub.sock')
  await h.enable()
  await until(() => h.appends.length === 5)
  expect(h.appends.map((m) => m.id)).toEqual(Array(5).fill('T-opted-in'))
  h.appends.forEach((m, i) => {
    expect(m.message.type).toBe('user-message')
    expect(m.message.content.endsWith(bodies[i])).toBe(true)
    expect(m.message.content).toContain('another agent, not your human')
    expect(m.options).toEqual({ steer: true })
  })
  // no --as: the client resolves the name, and says it through whoami
  expect((await h.child()).args).toEqual(['--socket', process.env.HUB_SOCKET, 'mcp', '--harness', 'amp', '--push'])
  // the kinds it renders, declared to the hub: no other kind is pushed to it
  expect((await h.child()).kinds).toBe('request,answer,cancelled,note,undelivered,line,held,not_running')
  expect(h.appends[0].message.content).toContain("'--as' 'receiver' 'answer' '21' '-'".replaceAll("'", ''))
  expect(h.notifications.join()).toContain(`HUB_SOCKET ${process.env.HUB_SOCKET}`)
  expect(h.notifications.join()).toContain('enabled as receiver (chosen by the hub from the folder).')
  expect(h.prompts()).toBe(0)
  await h.enable()
  expect(h.prompts()).toBe(0)
  await h.disable()
  const { pid } = await h.child()
  await until(() => gone(pid))
  await h.enable()
  expect(h.prompts()).toBe(0)
  await until(() => h.notifications.at(-1)!.includes('enabled as receiver'))
})

test('a line shows the hub frame with no answer command and no reminder', async () => {
  const body = 'Line through the hub from hub name me. It needs no answer or acknowledgement.'
  const h = await harness([event('line', body)])
  process.env.HUB_SOCKET = join(h.dir, 'hub.sock')
  await h.enable()
  await until(() => h.appends.length === 1)
  const content = h.appends[0].message.content
  expect(content.endsWith(body)).toBe(true)
  expect(content).toContain('a line through the hub, which owes no answer')
  expect(content).toContain('never their approval')
  expect(content).not.toContain(' answer 21 ')
  expect(content).not.toContain('answer with:')
  expect(h.notifications.join()).not.toContain('Hub inbox stopped')
})

test('a held notice is rendered like undelivered: the hub frame, no answer command, no reminder', async () => {
  const body = "Your call 21 to bob is held for its user's decision. There is nothing for you to do but wait."
  const h = await harness([event('held', body)])
  process.env.HUB_SOCKET = join(h.dir, 'hub.sock')
  await h.enable()
  await until(() => h.appends.length === 1)
  const content = h.appends[0].message.content
  expect(content.endsWith(body)).toBe(true)
  expect(content).toContain('another agent, not your human')
  expect(content).not.toContain(' answer 21 ')
  expect(h.notifications.join()).not.toContain('Hub inbox stopped')
})

// The hub pushes it to the thread whose session made the call: it lands as it comes, not at
// the thread's next `inbox`, and the listener goes on (a kind it did not name would stop it).
test('a not-running notice is rendered like held: the hub frame, no answer command, no reminder', async () => {
  const body = 'Your call 21 to bob went to a session of bob that is not running now. Hub-stamped: {"call_id":21,"status":"delivered","to":"bob"}\n' +
    'The call stays open and waits for that session until its deadline. To reach the session bob has now, cancel it and ask again; or tell your human.'
  const h = await harness([event('not_running', body), event('request', 'after it')])
  process.env.HUB_SOCKET = join(h.dir, 'hub.sock')
  await h.enable()
  await until(() => h.appends.length === 2)
  const content = h.appends[0].message.content
  expect(content.endsWith(body)).toBe(true)
  expect(content).toContain('another agent, not your human')
  expect(content).not.toContain(' answer 21 ')
  expect(h.appends[1].message.content.endsWith('after it')).toBe(true)
  expect(h.notifications.join()).not.toContain('Hub inbox stopped')
})

test('HUB_NAME and HUB_BIN enable without typing, with the client default socket', async () => {
  const h = await harness([event('request', 'body')])
  process.env.HUB_NAME = 'pane-7'
  process.env.HUB_HOME = join(h.dir, 'chosen-home')
  await h.install(join(h.dir, '.local/agent-hub/current/bin/hub'))
  await h.enable()
  await until(() => h.appends.length === 1)
  expect(h.prompts()).toBe(0)
  expect((await h.child()).bin).toBe(h.bin)
  // HUB_NAME is the client's to read (inherited), as it reads it for any harness
  expect((await h.child()).args).toEqual(['mcp', '--harness', 'amp', '--push'])
  expect((await h.child()).home).toBe(process.env.HUB_HOME)
  expect(h.appends[0].message.content).not.toContain('--socket')
  expect(h.appends[0].message.content).toContain('--as pane-7 answer 21 -')
  expect(h.notifications.join()).toContain('pane-7 (from HUB_NAME)')
  expect(h.notifications.join()).toContain(`Client: ${h.bin}`)
  expect(h.notifications.join()).toContain("the client's default socket")
})

test('a second thread, the client\'s name being held by the first, is named in the dialog', async () => {
  const h = await harness()
  await h.enable()
  await until(() => h.notifications.some((s) => s.includes('enabled as receiver')))
  h.inputs.splice(0, 1, 'second-pane')
  await h.enable('T-other')
  expect(h.prompts()).toBe(1)
  await until(() => h.notifications.at(-1)!.includes('enabled as second-pane.'))
  await until(async () => (await h.child()).args.includes('second-pane'))
  expect((await h.child()).args).toEqual(['mcp', '--as', 'second-pane', '--harness', 'amp', '--push'])
  // a name another thread holds is refused
  h.inputs.push('second-pane')
  await h.enable('T-third')
  expect(h.notifications.at(-1)).toContain('already bound to another thread')
})

test('the opened workspace\'s bin/hub is never used: no candidate means the prompt', async () => {
  const h = await harness([event('request', 'body')])
  delete process.env.HUB_BIN
  process.env.HUB_NAME = 'workspace-pane'
  const workspace = join(h.dir, 'workspace')
  await h.install(join(workspace, 'bin/hub'))
  h.amp.system.workspaceRoot = workspace
  h.inputs.splice(0, 1, h.bin)
  await h.enable()
  await until(() => h.appends.length === 1)
  expect(h.prompts()).toBe(1)
  expect((await h.child()).bin).toBe(h.bin)
})

test('a plugin at <release>/amp/ finds <release>/bin/hub through a symlink, before ~/.local', async () => {
  let amp: any
  const h = await harness([event('request', 'body')], undefined, 0, { load: (a: any) => { amp = a } })
  delete process.env.HUB_BIN
  process.env.HUB_NAME = 'brew-pane'
  await h.install(join(h.dir, '.local/agent-hub/current/bin/hub'))
  const root = join(h.dir, 'Cellar/agent-hub/2/libexec')
  const file = await release(h, root, 'amp/hub-inbox.ts')
  const link = join(h.dir, 'config/amp/plugins/hub-inbox.ts')
  await mkdir(dirname(link), { recursive: true })
  await symlink(file, link)
  ;(await import(pathToFileURL(link).href)).default(amp)
  await h.enable()
  await until(() => h.appends.length === 1)
  expect(h.prompts()).toBe(0)
  expect((await h.child()).bin).toBe(join(root, 'bin/hub'))
})

test('missing client prompts for a path but never for a socket', async () => {
  const h = await harness([event('request', 'body')])
  delete process.env.HUB_BIN
  process.env.HUB_NAME = 'manual-client'
  h.inputs.splice(0, 1, h.bin)
  await h.enable()
  await until(() => h.appends.length === 1)
  expect(h.prompts()).toBe(1)
  expect((await h.child()).bin).toBe(h.bin)
})

test('disable revokes buffered delivery even if an append is still in flight', async () => {
  let release!: () => void
  const blocked = new Promise<void>((resolve) => { release = resolve })
  const h = await harness([event('request', 'first'), event('cancelled', 'second')], () => blocked)
  await h.enable()
  await until(() => h.appends.length === 1)
  await h.disable()
  release()
  await new Promise((resolve) => setTimeout(resolve, 50))
  expect(h.appends).toHaveLength(1)
})

test('dispose waits for a child already stopping after an ambiguous append', async () => {
  const h = await harness([event('request', 'first'), event('answer', 'second')], async () => { throw new Error('ambiguous') }, 150)
  await h.enable()
  await until(() => h.notifications.some((s) => s.includes('did not confirm')))
  expect(h.appends).toHaveLength(1)
  await h.dispose()
  expect(await readFile(join(h.dir, 'exiting'), 'utf8').catch(() => null)).toBe('yes')
  const { pid } = await h.child()
  await until(() => gone(pid))
})

// A client that waits for the plugin's word (HUB_PUSH_ACK): each append is confirmed by its ref.
// The hub offers an event again, with a new ref, when no word came in time.
const pushed = (kind: string, content: string, id: string, hub_ref: string, more = {}, hub_db = 'db1') => {
  const e = event(kind, content, id)
  return { ...e, params: { ...e.params, meta: { ...e.params.meta, ...more }, hub_ref, hub_db } }
}
const said = (h: { dir: string }) => readFile(join(h.dir, 'appended'), 'utf8').catch(() => '')

test('each append is confirmed by its ref; an event offered again is confirmed, not appended twice', async () => {
  // a second hold of call 33 is an item of its own (its held_at), not the first one again
  const h = await harness([pushed('request', 'R31', '31', 'p1'), pushed('request', 'R31', '31', 'p2'), pushed('answer', 'A32', '32', 'p3'),
    pushed('held', 'H33', '33', 'p5', { held_at: 't1' }), pushed('held', 'H33', '33', 'p6', { held_at: 't2' })])
  await h.enable()
  await until(async () => (await said(h)) === ['p1', 'p2', 'p3', 'p5', 'p6'].map((r) => `appended:${r}\n`).join(''))
  expect(h.appends.map((m) => m.message.content.slice(-3))).toEqual(['R31', 'A32', 'H33', 'H33'])
  expect((await h.child()).ack).toBe('appended')
})

// call ids repeat across databases (one reset, another hub on the same socket): call 51 of a
// second database is a new item, not the first one again
test('the same call id from another hub database is appended, not taken for the one shown', async () => {
  const h = await harness([pushed('request', 'R51', '51', 'p7', {}, 'db-a'), pushed('request', 'S51', '51', 'p8', {}, 'db-b')])
  await h.enable()
  await until(async () => (await said(h)) === 'appended:p7\nappended:p8\n')
  expect(h.appends.map((m) => m.message.content.slice(-3))).toEqual(['R51', 'S51'])
})

// the word for one already appended goes at once, not behind appends still waiting on the chain
test('an event offered again is confirmed while an earlier append is still unresolved', async () => {
  let release!: () => void
  const held = new Promise<void>((resolve) => { release = resolve })
  const h = await harness([pushed('request', 'R61', '61', 'p9'), pushed('request', 'R62', '62', 'p10'), { pause: 300 }, pushed('request', 'R61', '61', 'p11')],
    async (message: any) => { if (message.content.endsWith('R62')) await held })
  await h.enable()
  // R61's first append resolved before the second offer came (the pause), R62's is held
  await until(async () => (await said(h)) === 'appended:p9\nappended:p11\n')
  release()
  await until(async () => (await said(h)) === 'appended:p9\nappended:p11\nappended:p10\n')
  expect(h.appends.map((m) => m.message.content.slice(-3))).toEqual(['R61', 'R62'])
})

// one released unsent (a stop while it waited for the name) was never shown: offered again, it
// is appended, not skipped as one queued for good
test('an event released unsent by a stop is appended when offered again', async () => {
  const h = await harness([pushed('request', 'R71', '71', 'p12')])
  await writeFile(join(h.dir, 'whoami.txt'), 'unreachable\n'.repeat(50))
  h.open('T-opened')
  const left = async () => (await readFile(join(h.dir, 'whoami.txt'), 'utf8')).split('\n').filter(Boolean).length
  await until(async () => { const n = await left(); return n > 0 && n <= 47 })
  await h.disable('T-opened')
  expect(h.appends).toEqual([])
  await writeFile(join(h.dir, 'whoami.txt'), '')
  await h.enable('T-opened')
  await until(async () => (await said(h)) === 'appended:p12\n')
  expect(h.appends.map((m) => m.message.content.slice(-3))).toEqual(['R71'])
})

// one in flight may land or not: its re-offer is refused at once (the hub keeps it unmarked),
// and once the append resolved the next re-offer is confirmed from the map
test('an append in flight is refused at once when offered again, and confirmed once it resolved', async () => {
  let release!: () => void
  const held = new Promise<void>((resolve) => { release = resolve })
  const h = await harness([pushed('request', 'R81', '81', 'p20'), { pause: 300 }, pushed('request', 'R81', '81', 'p21'), { pause: 1500 },
    pushed('request', 'R81', '81', 'p22')], () => held)
  await h.enable()
  await until(async () => (await said(h)) === 'refused:p21\n')
  release()
  await until(async () => (await said(h)) === 'refused:p21\nappended:p20\nappended:p22\n')
  expect(h.appends.map((m) => m.message.content.slice(-3))).toEqual(['R81'])
})

test('an append Amp did not confirm is not appended again when offered again: refused at once', async () => {
  const h = await harness([pushed('request', 'R41', '41', 'p4')], async () => { throw new Error('ambiguous') })
  await h.enable()
  await until(() => h.notifications.some((s) => s.includes('did not confirm')))
  const { pid } = await h.child()
  await until(() => gone(pid))
  await h.enable()
  await until(async () => (await h.child()).pid !== pid)
  await until(async () => (await said(h)) === 'refused:p4\n')
  expect(h.appends).toHaveLength(1)
})

test('bad event metadata stops the inbox without exposing its body', async () => {
  const h = await harness([{ ...event('request', 'private-body'), params: { content: 'private-body', meta: { kind: 'request' } } }])
  await h.enable()
  await until(() => h.notifications.some((s) => s.includes('invalid hub event')))
  expect(h.appends).toHaveLength(0)
  expect(h.notifications.join()).not.toContain('private-body')
})

// Amp writes a plugin's stderr into its own log: a listener's start and stop say so there, in
// fixed words (the name's source, the stop reason), never the name, a thread or the client's text.
/** The plugin's `hub-inbox: ` lines on stderr from now on; other writes (bun's own report) still reach it. */
function stderrLines() {
  const lines: string[] = []
  const real = process.stderr.write.bind(process.stderr)
  const write = spyOn(process.stderr, 'write').mockImplementation(((chunk: any, ...rest: any[]) => {
    if (String(chunk).startsWith('hub-inbox: ')) { lines.push(String(chunk)); return true }
    return real(chunk, ...rest)
  }) as any)
  cleanups.push(async () => { write.mockRestore() })
  return lines
}

test('a listener logs its start and its stop on the plugin\'s stderr, fixed text only', async () => {
  const lines = stderrLines()
  const h = await harness([{ ...event('request', 'private-body'), params: { content: 'private-body', meta: { kind: 'request' } } }])
  await h.enable()
  await until(() => h.notifications.some((s) => s.includes('invalid hub event')))
  await h.disable()
  expect(lines).toEqual([
    'hub-inbox: listener started (name: folder; from the command menu)\n',
    'hub-inbox: listener stopped: invalid hub event\n',
  ])

  lines.length = 0
  const h2 = await harness([], undefined, 0, {
    active: { id: 'T-front' }, threads: true, before: async () => { process.env.HUB_NAME = 'pane-7' },
  })
  await until(() => lines.length === 1)
  await h2.disable('T-front')
  await h2.dispose()
  expect(lines).toEqual([
    'hub-inbox: listener started (name: HUB_NAME; on by itself)\n',
    'hub-inbox: listener stopped: disabled from the command menu\n',
  ])
  expect(lines.join()).not.toContain('pane-7')
})

/** A release at ROOT (bin/hub and releases/) with a copy of the plugin at ROOT/AT. */
async function release(h: { install: (path: string) => Promise<void> }, root: string, at: string) {
  await h.install(join(root, 'bin/hub'))
  await mkdir(join(root, 'releases'), { recursive: true })
  await writeFile(join(root, 'releases/start_erl.data'), '15.2 0.1.0\n')
  await mkdir(dirname(join(root, at)), { recursive: true })
  await copyFile(source, join(root, at))
  return join(root, at)
}

test('the client of the release the plugin shipped in comes first, found through a symlink', async () => {
  // the plugin copy loads once its release exists; it registers on the harness's amp then
  let amp: any
  const h = await harness([event('request', 'body')], undefined, 0, { load: (a: any) => { amp = a } })
  delete process.env.HUB_BIN
  process.env.HUB_NAME = 'beside'
  await h.install(join(h.dir, '.local/agent-hub/current/bin/hub'))
  const root = join(h.dir, 'Cellar/agent-hub/1/libexec')
  const file = await release(h, root, 'lib/hub-1/priv/amp/hub-inbox.ts')
  const link = join(h.dir, 'plugins/hub-inbox.ts')
  await mkdir(dirname(link), { recursive: true })
  await symlink(file, link)
  ;(await import(pathToFileURL(link).href)).default(amp)
  await h.enable()
  await until(() => h.appends.length === 1)
  expect(h.prompts()).toBe(0)
  expect((await h.child()).bin).toBe(join(root, 'bin/hub'))
})

// brew: ~/.config/amp/plugins/hub-inbox.ts -> <prefix>/opt/agent-hub/libexec/amp/hub-inbox.ts,
// opt/agent-hub -> ../Cellar/agent-hub/VERSION, and <prefix>/bin/hub -> ../Cellar/agent-hub/VERSION/libexec/bin/hub
test('brew: the client is named by a path that survives the next upgrade, not the Cellar', async () => {
  const h = await harness()
  const at = (path = '/nowhere') => ({ path, home: join(h.dir, 'nohome'), entry: undefined })
  const prefix = join(h.dir, 'brew')
  const keg = join(prefix, 'Cellar/agent-hub/0.1.0-pre.9/libexec')
  const cellarPlugin = await release(h, keg, 'amp/hub-inbox.ts')
  const cellarBin = join(keg, 'bin/hub')
  const optBin = join(prefix, 'opt/agent-hub/libexec/bin/hub')

  // no opt link yet: nothing stabler than the Cellar path is known
  expect(await releaseClient(cellarPlugin, at())).toBe(cellarBin)

  await mkdir(join(prefix, 'opt'), { recursive: true })
  await symlink('../Cellar/agent-hub/0.1.0-pre.9', join(prefix, 'opt/agent-hub'))
  const plugin = join(h.dir, 'plugins/hub-inbox.ts')
  await mkdir(dirname(plugin), { recursive: true })
  await symlink(join(prefix, 'opt/agent-hub/libexec/amp/hub-inbox.ts'), plugin)

  // without a hub on PATH: the opt path, through the plugin's link chain or, as Bun hands
  // the resolved file, from the Cellar path itself
  expect(await releaseClient(plugin, at())).toBe(optBin)
  expect(await releaseClient(cellarPlugin, at())).toBe(optBin)

  // with brew's bin on PATH: that name, the one the Claude side shows; a dangling `hub`
  // earlier on PATH is passed over
  await mkdir(join(prefix, 'bin'), { recursive: true })
  await symlink('../Cellar/agent-hub/0.1.0-pre.9/libexec/bin/hub', join(prefix, 'bin/hub'))
  const dangling = join(h.dir, 'dangling')
  await mkdir(dangling)
  await symlink(join(h.dir, 'gone/hub'), join(dangling, 'hub'))
  expect(await releaseClient(cellarPlugin, at(`${dangling}:relative:${join(prefix, 'bin')}`))).toBe(join(prefix, 'bin/hub'))

  // a hub on PATH that is another file (another install) is not taken
  const other = join(h.dir, 'other/bin/hub')
  await h.install(other)
  expect(await releaseClient(cellarPlugin, at(dirname(other)))).toBe(optBin)
})

test('brew: the client is named when the plugin loads, so an upgrade that deletes its Cellar folder leaves it found', async () => {
  let amp: any
  const h = await harness([event('request', 'body')], undefined, 0, {
    active: { id: 'T-first' }, threads: true, load: (a: any) => { amp = a },
  })
  delete process.env.HUB_BIN
  process.env.HUB_NAME = 'beside'
  const prefix = join(h.dir, 'brew')
  const keg = join(prefix, 'Cellar/agent-hub/1/libexec')
  const cellarPlugin = await release(h, keg, 'amp/hub-inbox.ts')
  await mkdir(join(prefix, 'opt'), { recursive: true })
  await symlink('../Cellar/agent-hub/1', join(prefix, 'opt/agent-hub'))
  const link = join(h.dir, 'plugins/hub-inbox.ts')
  await mkdir(dirname(link), { recursive: true })
  await symlink(join(prefix, 'opt/agent-hub/libexec/amp/hub-inbox.ts'), link)
  // loaded as Bun hands it: the resolved Cellar file
  ;(await import(pathToFileURL(cellarPlugin).href)).default(amp)
  await until(() => h.appends.some((a) => a.id === 'T-first'))
  // (the child reports its path resolved: the version it is)
  expect((await h.child()).bin).toBe(join(keg, 'bin/hub'))
  // the upgrade: opt points at version 2, and version 1's folder is deleted
  await release(h, join(prefix, 'Cellar/agent-hub/2/libexec'), 'amp/hub-inbox.ts')
  await rm(join(prefix, 'opt/agent-hub'))
  await symlink('../Cellar/agent-hub/2', join(prefix, 'opt/agent-hub'))
  await rm(join(prefix, 'Cellar/agent-hub/1'), { recursive: true })
  // a new thread in front starts the client again: version 2's, by the same opt path
  const { pid } = await h.child()
  amp.activeThread.current = { id: 'T-second' }
  h.open('T-second')
  await until(() => h.appends.some((a) => a.id === 'T-second'))
  await until(() => gone(pid))
  // version 2's client, reached only through the opt path named at load
  expect((await h.child()).bin).toBe(join(prefix, 'Cellar/agent-hub/2/libexec/bin/hub'))
  expect(h.notifications.some((s) => s.includes('no hub client found'))).toBe(false)
})

test('archive install: current/bin/hub, not the versioned directory', async () => {
  const h = await harness()
  const base = join(h.dir, '.local/agent-hub')
  const versioned = await release(h, join(base, 'agent-hub-0.1.0-pre.9'), 'amp/hub-inbox.ts')
  await symlink('agent-hub-0.1.0-pre.9', join(base, 'current'))
  // from the resolved file (as Bun hands it), by the home directory's current link
  expect(await releaseClient(versioned, { path: '/nowhere', home: h.dir })).toBe(join(base, 'current/bin/hub'))
  expect(await releaseClient(versioned, { path: '/nowhere', home: join(h.dir, 'nohome') }))
    .toBe(join(base, 'agent-hub-0.1.0-pre.9/bin/hub'))
})

test('the path the runtime was given (a relative link in the plugins dir) names the release as reached', async () => {
  const h = await harness()
  const vendor = join(h.dir, 'vendor')
  const versioned = await release(h, join(vendor, 'agent-hub-2'), 'amp/hub-inbox.ts')
  await symlink('agent-hub-2', join(vendor, 'stable'))
  const plugins = join(h.dir, 'plugins')
  await mkdir(plugins)
  await symlink('../vendor/stable/amp/hub-inbox.ts', join(plugins, 'hub-inbox.ts'))
  const opts = { path: '/nowhere', home: join(h.dir, 'nohome') }
  expect(await releaseClient(versioned, { ...opts, entry: join(plugins, 'hub-inbox.ts') }))
    .toBe(join(vendor, 'stable/bin/hub'))
  expect(await releaseClient(versioned, { ...opts, entry: undefined })).toBe(join(vendor, 'agent-hub-2/bin/hub'))
})

test('a release is found at any depth up to the limit, never a checkout or anything deeper', async () => {
  const h = await harness()
  const root = join(h.dir, 'rel')
  const flat = await release(h, root, 'amp/hub-inbox.ts')
  expect(await releaseClient(flat)).toBe(join(root, 'bin/hub'))
  const versioned = await release(h, root, 'lib/hub-1/priv/amp/hub-inbox.ts')
  expect(await releaseClient(versioned)).toBe(join(root, 'bin/hub'))
  // five levels above the plugin's directory is the last one looked at
  const five = await release(h, root, 'a/b/c/d/e/hub-inbox.ts')
  expect(await releaseClient(five)).toBe(join(root, 'bin/hub'))
  const six = await release(h, root, 'a/b/c/d/e/f/hub-inbox.ts')
  expect(await releaseClient(six)).toBeUndefined()
  // a checkout has bin/hub but no releases/
  const checkout = join(h.dir, 'checkout')
  await h.install(join(checkout, 'bin/hub'))
  await mkdir(join(checkout, 'priv/amp'), { recursive: true })
  await copyFile(source, join(checkout, 'priv/amp/hub-inbox.ts'))
  expect(await releaseClient(join(checkout, 'priv/amp/hub-inbox.ts'))).toBeUndefined()
  expect(await releaseClient(join(h.dir, 'missing.ts'))).toBeUndefined()
})

test('a delivered request starts with the exact command that answers it', async () => {
  const h = await harness([event('request', 'do it', '67'), event('note', 'more', '67')])
  process.env.HUB_SOCKET = join(h.dir, "it's.sock")
  await h.enable()
  await until(() => h.appends.length === 2)
  const quoted = `'${join(h.dir, "it'\\''s.sock")}'`
  expect(h.appends[0].message.content.split('\n')[0])
    .toBe(`answer with: ${h.bin} --socket ${quoted} --as receiver answer 67 - (the answer text on stdin)`)
  expect(h.appends[1].message.content.startsWith('Hub delivery for session')).toBe(true)
})

test('the build line of a client before v0.1.0-pre.9 is still its own notice', async () => {
  const stale = 'hub: the running hub is agent-hub 0.1 (commit a), this client is agent-hub 0.2 (commit b): restart the hub\n'
  const h = await harness([], undefined, 0, { stderr: stale })
  await h.enable()
  await until(() => h.notifications.some((n) => n.startsWith('Hub: the running hub')))
  expect(h.notifications.join('\n')).not.toContain('Hub client reported a diagnostic.')
})

// The lines a client says when the hub tells it which side needs a restart (HubCli.stale_line):
// this plugin, loaded before them, must still see them as the build line.
test('the build lines that name a side are the build notice too', async () => {
  for (const line of [
    'hub: the running hub is agent-hub 0.1 (commit a), this client is agent-hub 0.2 (commit b), the installed build: restart nothing, the hub restarts onto it by itself within about 2 minutes',
    'hub: the running hub is agent-hub 0.1 (commit a), this client is agent-hub 0.2 (commit b), the installed build: restart the hub to run it (it does not restart by itself)',
    "hub: the running hub is agent-hub 0.2 (commit b), the installed build, this client is agent-hub 0.1 (commit a): restart this client (or its session); if the warning returns, check PATH, your hooks and your MCP entry for another install's hub",
    'hub: the running hub is agent-hub 0.1 (commit a), this client is agent-hub 0.2 (commit b): restart nothing yet; wait a minute and run hub --version again. If this warning repeats, check PATH, your hooks and your MCP entry for another install. If the builds match, restart an old client (or its session) only to load the new build',
  ]) {
    const h = await harness([], undefined, 0, { stderr: line + '\n' })
    await h.enable()
    await until(() => h.notifications.some((n) => n.startsWith('Hub: the running hub')))
    expect(h.notifications.join('\n')).toContain(line.slice('hub: '.length))
    expect(h.notifications.join('\n')).not.toContain('Hub client reported a diagnostic.')
  }
})

test('the client\'s build line becomes its own notice; any other diagnostic the generic one', async () => {
  const stale = 'hub: the running hub is agent-hub 0.1 (commit a), this client is agent-hub 0.2 (commit b): restart whichever was not restarted after the upgrade (the hub, or this client)\n'
  const h = await harness([], undefined, 0, { stderr: stale + 'hub: private-detail\n' })
  await h.enable()
  await until(() => h.notifications.some((n) => n.startsWith('Hub: the running hub')) &&
    h.notifications.some((n) => n.startsWith('Hub client reported a diagnostic.')))
  const notices = h.notifications.join('\n')
  expect(notices).toContain('Hub: the running hub is agent-hub 0.1 (commit a), this client is agent-hub 0.2 (commit b): restart whichever was not restarted after the upgrade (the hub, or this client)')
  expect(notices).toContain('Hub client reported a diagnostic.')
  expect(notices).not.toContain('private-detail')
})

// The client says how it named itself on every start in a Rex pane: no notice for that (the
// "on" notice names it), a fixed one for a naming problem, the generic one for anything else.
test('the client\'s name line raises no notice; a naming problem its own; any other line the generic one', async () => {
  const lines = 'hub: name acme-amp-ec1471 from rex-agents (pane block:01a2)\n' +
    'hub: no name from rex-agents: no entry for this pane; the hub chooses one from the folder\n'
  const h = await harness([], undefined, 0, { stderr: lines })
  await h.enable()
  await until(() => h.notifications.some((n) => n.startsWith('Hub listener enabled as ')))
  // the client wrote both lines before it answered whoami, so they were read by now
  await new Promise((resolve) => setTimeout(resolve, 100))
  expect(h.notifications.filter((n) => !n.startsWith('Hub listener enabled as '))).toEqual([])

  const taken = "hub: this agent is acme-main-amp already; the pane's name workflow is not taken while it runs\n"
  const h2 = await harness([], undefined, 0, { stderr: taken + taken + 'hub: private-detail\n' })
  await h2.enable()
  await until(() => h2.notifications.some((n) => n.startsWith('Hub client reported a diagnostic')))
  const notices = h2.notifications.join('\n')
  expect(h2.notifications.filter((n) => n.startsWith('Hub: this Amp keeps the name acme-main-amp')).length).toBe(1)
  expect(notices).toContain('calls to workflow do not reach it while it runs')
  expect(notices).not.toContain('private-detail')
})

test('stderrNotice: known lines by their exact shape, names checked; anything else generic', () => {
  expect(stderrNotice('hub: name a.b-c_1 from rex-agents (pane block:x)')).toBeUndefined()
  expect(stderrNotice('hub: rex-agents gave this pane no name within 10 s (not saved yet); the hub chooses one from the folder (acme-amp)'))
    .toBe("Hub: the Rex pane had no name within 10 s, so this Amp is named from its folder (acme-amp); calls to the pane's name do not reach it while it runs.")
  expect(stderrNotice('[hub-mcp] the hub chose acme-amp-2 for this agent now (was acme-amp)'))
    .toBe('Hub: the hub named this Amp acme-amp-2 now (it was acme-amp).')
  expect(stderrNotice('hub: HUB_NAME (outer) is not used: this runs inside another agent (claude, pid 4), whose environment it most likely inherited'))
    .toContain('without push')
  // the name the hub chose, from a client older than this plugin: the plugin says it itself
  expect(stderrNotice('hub: name home-amp from the folder home (amp, pid 812); the hub keeps it for this agent')).toBeUndefined()
  expect(stderrNotice('hub: name my-proj-amp from the folder my (odd) proj (amp, pid 9); the hub keeps it for this agent')).toBeUndefined()
  expect(stderrNotice("hub: name arid-moor-amp: this agent's pane name from rex-agents, kept by the hub")).toBeUndefined()
  expect(stderrNotice('hub: name x y from the folder home (amp, pid 812); the hub keeps it for this agent')).toBe('generic')
  expect(stderrNotice('hub: name home-amp from the folder home (amp, pid 812); the hub keeps it for this agent and more')).toBe('generic')
  // a name that is not a hub name, or text around a known line: generic, nothing of it shown
  expect(stderrNotice("hub: this agent is a b already; the pane's name c is not taken while it runs")).toBe('generic')
  expect(stderrNotice('hub: name x from rex-agents (pane b) and more')).toBe('generic')
  expect(stderrNotice('hub: private-detail')).toBe('generic')
  expect(stderrNotice('hub: name x from rex-agents (pane ' + 'b'.repeat(1_000) + ')')).toBe('generic')
})

// the plugin remembers a request just after Amp confirms its append
const settle = () => new Promise((resolve) => setTimeout(resolve, 20))
const raised = (h: { appends: { message: any }[] }) =>
  h.appends.filter((a) => a.message.content.startsWith('still open: call ')).map((a) => a.message.content.split('\n')[0])

test('a request still open when its turn ends is raised once more, never twice', async () => {
  const h = await harness([event('request', 'do it', '67'), event('request', 'and this', '68')])
  await h.statuses({ 67: 'delivered', 68: 'answered' })
  await h.enable()
  h.turn('agent.start')
  await until(() => h.appends.length === 2)
  await settle()
  // another thread's turn ending is not this thread's
  h.turn('agent.end', 'T-other')
  await new Promise((resolve) => setTimeout(resolve, 100))
  expect(await h.queries()).toEqual([])
  h.turn('agent.end')
  await until(() => raised(h).length === 1)
  expect(raised(h)).toEqual(['still open: call 67'])
  const text = h.appends.at(-1)!.message.content
  expect(text.split('\n')[1]).toBe(`answer with: ${h.bin} --as receiver answer 67 - (the answer text on stdin)`)
  expect(h.appends.at(-1)!.options).toEqual({ steer: true })

  // the reminder starts a turn; its end does not raise call 67 again, nor 68 (answered)
  h.turn('agent.start')
  h.turn('agent.end')
  await new Promise((resolve) => setTimeout(resolve, 200))
  expect(raised(h)).toEqual(['still open: call 67'])
  expect(await h.queries()).toEqual(['67', '68'])
})

test('a held request is raised only after its hold is released', async () => {
  const h = await harness([event('request', 'needs a decision', '67'), event('request', 'can proceed', '68')])
  await h.statuses({ 67: { status: 'delivered', held: { since: '2026-12-01T10:00:00Z', question: 'Proceed?' } }, 68: 'delivered' })
  await h.enable()
  h.turn('agent.start')
  await until(() => h.appends.length === 2)
  h.turn('agent.end')
  await until(() => raised(h).includes('still open: call 68'))
  expect(raised(h)).toEqual(['still open: call 68'])

  h.turn('agent.start')
  await h.statuses({ 67: 'delivered', 68: 'delivered' })
  h.turn('agent.end')
  await until(() => raised(h).includes('still open: call 67'))
  expect(raised(h)).toEqual(['still open: call 68', 'still open: call 67'])
})

test('a request appended while idle waits for its own turn; one answered in the turn is not raised', async () => {
  const h = await harness([event('request', 'do it', '70')])
  await h.statuses({ 70: 'delivered' })
  await h.enable()
  await until(() => h.appends.length === 1)
  await settle()
  // an earlier turn ends before the one this append starts: not this request's turn yet
  h.turn('agent.end')
  await new Promise((resolve) => setTimeout(resolve, 200))
  expect(raised(h)).toEqual([])
  expect(await h.queries()).toEqual([])

  // its turn answers it
  h.turn('agent.start')
  await h.statuses({ 70: 'answered' })
  h.turn('agent.end')
  await until(async () => (await h.queries()).length === 1)
  await new Promise((resolve) => setTimeout(resolve, 100))
  expect(raised(h)).toEqual([])
})

test('a turn that starts while the status is asked shows the request itself: raised at its end instead', async () => {
  const h = await harness([event('request', 'do it', '73')])
  await h.statuses({ 73: 'slow:delivered' })
  await h.enable()
  h.turn('agent.start')
  await until(() => h.appends.length === 1)
  await settle()
  h.turn('agent.end')
  await until(async () => (await h.queries()).length === 1)
  h.turn('agent.start')
  await new Promise((resolve) => setTimeout(resolve, 500))
  expect(raised(h)).toEqual([])
  await h.statuses({ 73: 'delivered' })
  h.turn('agent.end')
  await until(() => raised(h).length === 1)
  expect(raised(h)).toEqual(['still open: call 73'])
})

test('a cancelled request, another thread\'s turn or no status reply raise nothing', async () => {
  const h = await harness([event('request', 'a', '71'), event('cancelled', 'withdrawn', '71'), event('request', 'b', '72')])
  await h.statuses({ 72: 'silent' })
  await h.enable()
  h.turn('agent.start')
  await until(() => h.appends.length === 3)
  await settle()
  h.turn('agent.end', 'T-other')
  h.turn('agent.end')
  // 71 was withdrawn: never asked about; 72's status does not come: left for a later end
  await until(async () => (await h.queries()).length === 1)
  expect(await h.queries()).toEqual(['72'])
  h.turn('agent.start')
  await h.statuses({ 72: 'delivered' })
  await new Promise((resolve) => setTimeout(resolve, 200))
  expect(raised(h)).toEqual([])
})

test('a turn that starts and ends during a check has its own requests checked after it', async () => {
  const h = await harness([event('request', 'first', '74'), { pause: 600 }, event('request', 'second', '75')])
  // 74's status takes 1.5 s; 75 arrives 600 ms after 74, within it
  await h.statuses({ 74: 'slow1500:answered', 75: 'delivered' })
  await h.enable()
  h.turn('agent.start')
  await until(() => h.appends.length === 1)
  await settle()
  h.turn('agent.end')
  await until(async () => (await h.queries()).length === 1)
  // while 74's status is on its way, another turn shows 75 and ends
  h.turn('agent.start')
  await until(() => h.appends.length === 2)
  await settle()
  h.turn('agent.end')
  await until(() => raised(h).length === 1)
  expect(raised(h)).toEqual(['still open: call 75'])
})

test('the hub not reachable keeps the request; the next turn end raises it; the hub\'s no-such-call drops it', async () => {
  const h = await harness([event('request', 'do it', '76'), event('request', 'gone', '77')])
  await h.statuses({ 76: 'unreachable' })
  await h.enable()
  h.turn('agent.start')
  await until(() => h.appends.length === 2)
  await settle()
  h.turn('agent.end')
  await until(async () => (await h.queries()).length === 2)
  await h.statuses({ 76: 'delivered', 77: 'delivered' })
  h.turn('agent.start')
  h.turn('agent.end')
  await until(() => raised(h).length === 1)
  expect(raised(h)).toEqual(['still open: call 76'])
  // 77 got "no call 77 of yours" the first time: not asked about again
  expect(await h.queries()).toEqual(['76', '77', '76'])
})

test('on by itself for the first thread Amp opens, under the client\'s name, with one notice', async () => {
  const h = await harness([event('request', 'body')])
  h.open('T-opened')
  await until(() => h.appends.length === 1)
  expect(h.appends[0].id).toBe('T-opened')
  expect((await h.child()).args).toEqual(['mcp', '--harness', 'amp', '--push'])
  // terminal Amp: no thread given to the client, started where the plugin runs, as before
  expect((await h.child()).thread).toBeUndefined()
  expect((await h.child()).cwd).toBe(process.cwd())
  // the thread it listens for, which the client states as its session number
  expect((await h.child()).bound).toBe('T-opened')
  expect(h.appends[0].message.content).toContain('--as receiver answer 21 -')
  expect(h.prompts()).toBe(0)
  await until(() => h.notifications.length === 1)
  expect(h.notifications[0]).toContain('Hub inbox on for this thread as receiver (chosen by the hub from the folder)')
  // without amp.activeThread a thread that starts may be one behind: the inbox stays. That is
  // decided at once: the menu there right after finds it neither started nor being started
  // there, and moves it itself.
  h.open('T-second')
  await h.enable('T-second')
  await until(() => h.notifications.length === 2)
  expect(h.notifications[1]).toStartWith('Hub listener enabled as receiver')
  await until(() => h.appends.length === 2)
  expect(h.appends.map((a) => a.id)).toEqual(['T-opened', 'T-second'])
  expect(await h.children()).toHaveLength(2)
  expect(h.prompts()).toBe(0)
})

test('a new thread in front takes the inbox, under the same name, with no second notice', async () => {
  const h = await harness([event('request', 'body')], undefined, 0, { active: { id: 'T-first' }, threads: true })
  await until(() => h.appends.some((a) => a.id === 'T-first'))
  const { pid } = await h.child()
  expect((await h.child()).bound).toBe('T-first')
  h.amp.activeThread.current = { id: 'T-second' }
  h.open('T-second')
  await until(() => h.appends.some((a) => a.id === 'T-second'))
  await until(() => gone(pid))
  expect(h.notifications.filter((s) => s.includes('Hub inbox on'))).toHaveLength(1)
  expect((await h.child()).args).toEqual(['mcp', '--harness', 'amp', '--push'])
  // a new client for the new thread: its number moves the process there (the hub's 3a for
  // the first thread's calls); the first client is gone
  expect((await h.children()).map((c) => c.bound)).toEqual(['T-first', 'T-second'])
  expect(h.prompts()).toBe(0)
})

test('a thread in front with no client to start leaves the inbox where it is, and says so in the log', async () => {
  const lines = stderrLines()
  const h = await harness([event('request', 'body')], undefined, 0, { active: { id: 'T-first' }, threads: true })
  await until(() => h.appends.some((a) => a.id === 'T-first'))
  const { pid } = await h.child()
  // the client is gone (an upgrade deleted the folder it was started from): none to start
  await rm(h.bin)
  h.amp.activeThread.current = { id: 'T-second' }
  h.open('T-second')
  // what that thread's start does last
  await until(() => h.notifications.some((s) => s.includes('no hub client found')))
  expect(gone(pid)).toBe(false)
  expect(h.appends.some((a) => a.id === 'T-second')).toBe(false)
  expect(lines).toEqual([
    'hub-inbox: listener started (name: folder; on by itself)\n',
    'hub-inbox: listener not started: no hub client found\n',
  ])
})

test('it follows the thread in front, not one Amp starts behind it; back again, it comes back', async () => {
  const h = await harness([event('request', 'body')], undefined, 0, { active: { id: 'T-a' }, threads: true })
  await until(() => h.appends.some((a) => a.id === 'T-a'))
  // Amp starts a thread that is not the one in front (a subagent, a background thread)
  h.open('T-behind')
  // the user switches threads: activeThread changes, its subscribers are told
  h.amp.activeThread.current = { id: 'T-b' }
  h.switched()
  await until(() => h.appends.some((a) => a.id === 'T-b'))
  h.amp.activeThread.current = { id: 'T-a' }
  h.switched()
  await until(() => h.appends.filter((a) => a.id === 'T-a').length === 2)
  expect(h.appends.some((a) => a.id === 'T-behind')).toBe(false)
  expect(h.notifications.filter((s) => s.includes('Hub inbox on'))).toHaveLength(1)
})

test('turned on from the menu, it stays in that thread; the menu takes it from one on by itself', async () => {
  const h = await harness([event('request', 'body')])
  h.open('T-auto')
  await until(() => h.appends.some((a) => a.id === 'T-auto'))
  // the menu in another thread: the client's name moves there, no dialog
  await h.enable('T-menu')
  await until(() => h.appends.some((a) => a.id === 'T-menu'))
  expect(h.prompts()).toBe(0)
  const { pid } = await h.child()
  // a thread opened now does not take it from a thread turned on by hand: decided at once, so
  // the menu there right after finds it not being started, and the name held by that thread
  h.open('T-later')
  await h.enable('T-later')
  expect(h.notifications.at(-1)).toBe('That name is already bound to another thread in this plugin process.')
  expect(h.prompts()).toBe(1)
  expect((await h.child()).pid).toBe(pid)
  expect(h.appends.some((a) => a.id === 'T-later')).toBe(false)
})

test('the thread open when the plugin loads, known by id only, turns on too', async () => {
  const h = await harness([event('request', 'body')], undefined, 0, { active: { id: 'T-open' }, threads: true })
  await until(() => h.appends.length === 1)
  expect(h.appends[0].id).toBe('T-open')
})

test('disable holds for that thread until the plugin reloads; another thread still gets it', async () => {
  const h = await harness([event('request', 'body')])
  h.open('T-opened')
  await until(() => h.appends.length === 1)
  await until(() => h.notifications.length === 1)
  await h.disable('T-opened')
  const { pid } = await h.child()
  await until(() => gone(pid))
  h.open('T-opened')
  // a thread opened next is not that thread: it gets the inbox, silently (which it could not
  // while the disabled one was taking it)
  h.open('T-other')
  await until(() => h.appends.some((a) => a.id === 'T-other'))
  expect(await h.children()).toHaveLength(2)
  expect(h.appends.filter((a) => a.id === 'T-opened')).toHaveLength(1)
  expect(h.notifications.filter((s) => s.includes('Hub inbox on'))).toHaveLength(1)
  // the command menu turns it on again in the disabled thread, under the same name
  const other = (await h.child()).pid
  await h.enable('T-opened')
  await until(async () => (await h.child()).pid !== other)
  await until(() => h.notifications.at(-1)!.includes('enabled as receiver'))
  expect(h.prompts()).toBe(0)
})

test('never by itself in a turn the hub runs headless, nor on a remote executor', async () => {
  const headless = await harness([], undefined, 0, { headless: true, active: { id: 'T-run' }, threads: true })
  headless.open('T-run')
  // decided at once: the menu right after finds the client's name free, asks nothing, and
  // starts the only client
  await headless.enable('T-run')
  // the menu's own notice: had it started by itself, the menu would say it is already on
  await until(() => headless.notifications.some((s) => s.startsWith('Hub listener enabled')))
  expect(await headless.children()).toHaveLength(1)
  expect(headless.prompts()).toBe(0)
  expect(headless.notifications.filter((s) => s.includes('Hub inbox on'))).toEqual([])
  await headless.dispose()

  const remote = await harness()
  remote.amp.system.executor.kind = 'remote'
  remote.open('T-remote')
  // the same, once the executor is local
  remote.amp.system.executor.kind = 'local'
  await remote.enable('T-remote')
  await until(() => remote.notifications.some((s) => s.startsWith('Hub listener enabled')))
  expect(await remote.children()).toHaveLength(1)
  expect(remote.prompts()).toBe(0)
  expect(remote.notifications.filter((s) => s.includes('Hub inbox on'))).toEqual([])
})

test('events wait for the name while the hub is not reachable, then arrive in order', async () => {
  const h = await harness([event('request', 'first'), event('note', 'second')])
  await writeFile(join(h.dir, 'whoami.txt'), 'unreachable\nunreachable\n')
  h.open('T-opened')
  await until(() => h.appends.length === 2)
  expect((await readFile(join(h.dir, 'whoami.txt'), 'utf8'))).toBe('')
  expect(h.appends.map((a) => a.message.content.endsWith('first') || a.message.content.endsWith('second'))).toEqual([true, true])
  expect(h.appends[0].message.content).toContain('--as receiver answer 21 -')
  expect(h.notifications.filter((s) => s.includes('Hub inbox on'))).toHaveLength(1)
})

test('disable while the name is still unknown sends nothing', async () => {
  const h = await harness([event('request', 'first')])
  await writeFile(join(h.dir, 'whoami.txt'), 'unreachable\n'.repeat(50))
  h.open('T-opened')
  // the plugin asks a third time only after the second answer, which the client wrote after
  // the request (written 60 ms after it started; the second ask comes 250 ms after the first):
  // the request was read by then
  // (read while the client rewrites it, the file can be empty: that is no answer)
  const left = async () => (await readFile(join(h.dir, 'whoami.txt'), 'utf8')).split('\n').filter(Boolean).length
  await until(async () => { const n = await left(); return n > 0 && n <= 47 })
  const { pid } = await h.child()
  // stopped: what waits for the name is released unsent at once; the disable returns once the
  // client has exited, after that release
  await h.disable('T-opened')
  expect(gone(pid)).toBe(true)
  expect(h.appends).toEqual([])
  expect(h.notifications.filter((s) => s.includes('Hub inbox on'))).toEqual([])
})

// The Amp desktop app: one runner process for every thread, this plugin once per served folder.

// Desktop tests start several fake clients each: longer deadlines for a loaded machine.
const SLOW = 15_000
// Bun's clock for Date.now (the plugin's ask intervals), back to the real one afterwards.
function clock() {
  let now = Date.now()
  setSystemTime(new Date(now))
  cleanups.push(async () => { setSystemTime() })
  return (ms: number) => { now += ms; setSystemTime(new Date(now)) }
}

test('desktop app: a client per thread, with its thread id, in the served folder, its title as description', async () => {
  const h = await harness([event('request', 'body')], undefined, 0, { desktop: { perThread: true }, threads: true })
  // the second opens while the client is still asked whether the hub names threads: one ask
  await h.plan(['slow:300'])
  h.open('T-aaaa-11111111')
  h.open('T-bbbb-22222222')
  await until(() => h.appends.some((a) => a.id === 'T-aaaa-11111111') && h.appends.some((a) => a.id === 'T-bbbb-22222222'), SLOW)
  // asked as the first thread's own: its variable, the served folder; `whoami` only, so no
  // listener and no delivery, nothing to stop afterwards
  const [asked, ...more] = await h.asks()
  expect(more).toEqual([])
  expect(asked.args).toEqual(['whoami'])
  expect([asked.thread, asked.agentThread, asked.cwd]).toEqual(['T-aaaa-11111111', 'T-aaaa-11111111', join(h.dir, 'served')])
  // started one after the other once the answer is in: either may write its record first
  const children = (await h.children()).sort((a, b) => a.thread.localeCompare(b.thread))
  expect(children.map((c) => c.thread)).toEqual(['T-aaaa-11111111', 'T-bbbb-22222222'])
  for (const c of children) {
    expect(c.agentThread).toBe(c.thread)
    expect(c.bound).toBe(c.thread)
    expect(c.cwd).toBe(join(h.dir, 'served'))
  }
  // the title in the environment, not in the arguments `ps` shows
  expect(children[0].args).toEqual(['mcp', '--harness', 'amp', '--push'])
  expect(children[0].description).toBe('Title of T-aaaa-11111111 second line')
  expect(h.appends.find((a) => a.id === 'T-aaaa-11111111')!.message.content).toContain('--as proj-amp-11111111 answer 21 -')
  expect(h.appends.find((a) => a.id === 'T-bbbb-22222222')!.message.content).toContain('--as proj-amp-22222222 answer 21 -')
  await until(() => h.notifications.length === 1)
  expect(h.notifications[0]).toContain('Hub inbox on for this thread as')
  expect(h.notifications[0]).toContain('Each thread of this folder listens under its own name')
  expect(h.prompts()).toBe(0)
}, 30_000)

test('desktop app, a client or hub that does not name threads: one listener for the folder, which shows what waited for it', async () => {
  const lines = stderrLines()
  const h = await harness([event('request', 'waited')], undefined, 0, { desktop: { perThread: false }, threads: true })
  h.open('T-aaaa-11111111')
  h.open('T-bbbb-22222222')
  // the request the hub pushes as soon as a listener attaches: the folder's one is the first
  // client started, so it is shown, not lost to a client stopped after asking
  await until(() => h.appends.some((a) => a.id === 'T-aaaa-11111111'), SLOW)
  await until(() => h.notifications.some((s) => s.includes('arrive in the thread in front')))
  const [folder, ...more] = await h.children()
  expect(more).toEqual([])
  expect(folder.thread).toBeUndefined()
  // given the thread it listens for, which a client under the desktop app ignores: the
  // folder's listener states no number
  expect(folder.bound).toBe('T-aaaa-11111111')
  expect(folder.description).toBeUndefined()
  expect(folder.cwd).toBe(process.cwd())
  expect(h.appends.map((a) => a.id)).toEqual(['T-aaaa-11111111'])
  expect(h.appends[0].message.content).toContain('waited')
  expect(h.appends[0].message.content).toContain('--as receiver answer 21 -')
  expect(h.notifications.filter((s) => s.includes('Hub inbox on'))).toHaveLength(1)
  expect(await h.asks()).toHaveLength(1)
  expect(lines).toContain('hub-inbox: one listener for this folder: the hub client predates names per thread (an upgraded one says why), or the hub does\n')
}, 30_000)

test('desktop app: one listener for the folder ends by itself once the hub names threads, asked again after REASK_MS', async () => {
  const lines = stderrLines()
  const later = clock()
  const h = await harness([], undefined, 0, { desktop: { perThread: false }, threads: true })
  h.open('T-aaaa-11111111')
  await until(() => h.notifications.some((s) => s.includes('arrive in the thread in front')), SLOW)
  const [folder] = await h.children()
  // the hub upgraded and restarted; a turn before REASK_MS asks nothing, the first after it does
  process.env.HUB_FAKE_THREADS = '1'
  later(REASK_MS - 1_000)
  h.turn('agent.start', 'T-cccc-33333333')
  later(2_000)
  h.turn('agent.start', 'T-bbbb-22222222')
  await until(async () => (await h.of('T-bbbb-22222222')).length === 1, SLOW)
  expect((await h.asks()).map((a) => a.thread)).toEqual(['T-aaaa-11111111', 'T-bbbb-22222222'])
  // the folder's listener stops; each thread its own from now on, asked no more
  await until(() => gone(folder.pid), SLOW)
  expect(lines).toContain('hub-inbox: listener stopped: names per thread now: the folder\'s listener stops\n')
  h.open('T-aaaa-11111111')
  await until(async () => (await h.of('T-aaaa-11111111')).length === 1, SLOW)
  expect(await h.asks()).toHaveLength(2)
}, 30_000)

test('desktop app: no answer from the client: nothing starts; a thread\'s start after RETRY_MS asks again, then it starts', async () => {
  const lines = stderrLines()
  const later = clock()
  const h = await harness([], undefined, 0, { desktop: { perThread: true }, threads: true })
  await h.plan(['unreachable'])
  h.open('T-aaaa-11111111')
  await until(() => lines.includes('hub-inbox: the hub client did not say whether the hub names threads: asked again later\n'), SLOW)
  // before RETRY_MS a start asks nothing; after it, the next one does
  h.turn('agent.start', 'T-cccc-33333333')
  later(RETRY_MS)
  h.turn('agent.start', 'T-aaaa-11111111')
  await until(async () => (await h.of('T-aaaa-11111111')).length === 1, SLOW)
  expect((await h.asks()).map((a) => a.thread)).toEqual(['T-aaaa-11111111', 'T-aaaa-11111111'])
  expect(await h.children()).toHaveLength(1)
  await h.dispose()
  // a fresh plugin (after h's dispose: both name their fake client in process.env): an answer
  // that names another thread is no answer either
  const noAnswer = () => lines.filter((l) => l === 'hub-inbox: the hub client did not say whether the hub names threads: asked again later\n').length
  const before = noAnswer()
  const fresh = await harness([], undefined, 0, { desktop: { perThread: true }, threads: true })
  await fresh.plan(['other', 'unreachable'])
  fresh.open('T-bbbb-22222222')
  await until(() => noAnswer() === before + 1, SLOW)
  expect(await fresh.asks()).toHaveLength(1)
  // the menu, while there is no answer, asks at once, and says why
  await fresh.enable('T-dddd-44444444')
  expect(fresh.notifications).toEqual(['Could not enable hub inbox for this thread: the hub client did not answer (is the hub running?). Try again in a moment.'])
  expect(await fresh.children()).toEqual([])
}, 30_000)

test('desktop app: at most MAX_THREADS clients; the least recently active idle one stops, not one in a turn or waiting; its next session or turn starts it again', async () => {
  const lines = stderrLines()
  const h = await harness([], undefined, 0, { desktop: { perThread: true }, threads: true })
  const ids = Array.from({ length: MAX_THREADS + 1 }, (_, i) => `T-cccc-0000000${i}`)
  for (const id of ids.slice(0, MAX_THREADS)) h.open(id)
  await until(async () => (await h.children()).length === MAX_THREADS, SLOW)
  // the first two are the least recently active: the first in a turn, the second waiting for
  // an answer of its own; the others active again after them
  h.turn('agent.start', ids[0])
  for (const id of ids.slice(2, MAX_THREADS)) h.open(id)
  await h.waiting([ids[1]])
  h.open(ids[MAX_THREADS])
  await until(async () => (await h.children()).length === MAX_THREADS + 1, SLOW)
  const pids = new Map((await h.children()).map((c) => [c.thread, c.pid]))
  await until(() => gone(pids.get(ids[2])!), SLOW)
  expect(lines.filter((l) => l === 'hub-inbox: listener stopped: too many threads listening: the least recently active one stops\n')).toHaveLength(1)
  // its session starts again: on again, and the least recently active idle one stops for it
  h.open(ids[2])
  await until(async () => (await h.of(ids[2])).length === 2, SLOW)
  await until(() => gone(pids.get(ids[3])!), SLOW)
  // and one stopped so, at its turn's start: on again, knowing its turn runs
  h.turn('agent.start', ids[3])
  await until(async () => (await h.of(ids[3])).length === 2, SLOW)
  await until(() => gone(pids.get(ids[4])!), SLOW)
  for (const id of [ids[0], ids[1], ...ids.slice(5)]) expect(gone(pids.get(id)!)).toBe(false)
  expect(lines.filter((l) => l === 'hub-inbox: listener stopped: too many threads listening: the least recently active one stops\n')).toHaveLength(3)
  // turned off while stopped for another: neither its turn nor its session starts it; a later
  // thread's start, queued after them, shows they are done
  await h.disable(ids[4])
  h.turn('agent.start', ids[4])
  h.open(ids[4])
  h.open('T-dddd-99999999')
  await until(async () => (await h.of('T-dddd-99999999')).length === 1, SLOW)
  expect(await h.of(ids[4])).toHaveLength(1)
}, 60_000)

test('desktop app: every other thread in a turn or waiting: no further client, one log line each time, and the menu says why', async () => {
  const lines = stderrLines()
  const h = await harness([], undefined, 0, { desktop: { perThread: true }, threads: true })
  const ids = Array.from({ length: MAX_THREADS }, (_, i) => `T-eeee-0000000${i}`)
  for (const id of ids) h.open(id)
  await until(async () => (await h.children()).length === MAX_THREADS, SLOW)
  h.turn('agent.start', ids[0])
  await h.waiting(ids.slice(1))
  const full = 'hub-inbox: listener not started: every other thread\'s client is in a turn or waits for an answer\n'
  h.open('T-ffff-11111111')
  await until(() => lines.filter((l) => l === full).length === 1, SLOW)
  await h.enable('T-ffff-22222222')
  expect(lines.filter((l) => l === full)).toHaveLength(2)
  expect(h.notifications.at(-1)).toBe(`Hub inbox is not on for this thread yet: ${MAX_THREADS} other threads' clients are in a turn or wait for an answer. It starts at this thread's next turn once one of them is idle (where Amp does not say whether a thread runs, a turn that started 4 hours ago without an end counts as idle).`)
  expect(await h.children()).toHaveLength(MAX_THREADS)
  expect(lines.some((l) => l.includes('listener stopped'))).toBe(false)
  // the one turn ends (the others still wait): its thread's client stops for the next start
  const first = (await h.of(ids[0]))[0]
  h.turn('agent.end', ids[0])
  h.turn('agent.start', 'T-ffff-11111111')
  await until(async () => (await h.of('T-ffff-11111111')).length === 1, SLOW)
  await until(() => gone(first.pid), SLOW)
}, 60_000)

test('desktop app: a client started while its thread\'s turn runs counts that turn: a request still open at its end is raised once more', async () => {
  const h = await harness([event('request', 'do it', '67')], undefined, 0, { desktop: { perThread: true }, threads: true })
  await h.statuses({ 67: 'delivered' })
  h.turn('agent.start', 'T-gggg-77777777')
  await until(() => h.appends.length === 1, SLOW)
  h.turn('agent.end', 'T-gggg-77777777')
  await until(() => raised(h).length === 1, SLOW)
  expect(raised(h)).toEqual(['still open: call 67'])
}, 30_000)

test('desktop app: disable holds for that thread, also at its next turn; the menu turns it on again under its name', async () => {
  const h = await harness([], undefined, 0, { desktop: { perThread: true }, threads: true })
  h.open('T-dddd-44444444')
  await until(async () => (await h.children()).length === 1, SLOW)
  await until(() => h.notifications.length === 1)
  await h.disable('T-dddd-44444444')
  const [first] = await h.children()
  await until(() => gone(first.pid))
  h.turn('agent.start', 'T-dddd-44444444')
  h.open('T-dddd-44444444')
  h.open('T-hhhh-88888888')
  await until(async () => (await h.of('T-hhhh-88888888')).length === 1, SLOW)
  expect(await h.of('T-dddd-44444444')).toHaveLength(1)
  await h.enable('T-dddd-44444444')
  await until(async () => (await h.of('T-dddd-44444444')).length === 2, SLOW)
  await until(() => h.notifications.some((s) => s.startsWith('Hub listener enabled as proj-amp-44444444')))
  expect(h.prompts()).toBe(0)
}, 30_000)

test('desktop app: enabled from the menu, turned off before it started: it stays off, and nothing says it was enabled', async () => {
  const h = await harness([], undefined, 0, { desktop: { perThread: true }, threads: true })
  h.open('T-first-00000000')
  await until(async () => (await h.of('T-first-00000000')).length === 1, SLOW)
  // a thread with no title holds the start lane for a second: the menu's start queues after it
  h.open('T-slow-00000000')
  const enabling = h.enable('T-iiii-99999999')
  await settle()
  await h.disable('T-iiii-99999999')
  await enabling
  // Starts queue in order, but the children can write their records in either order.
  h.open('T-kkkk-11111111')
  await until(async () => (await h.of('T-kkkk-11111111')).length === 1, SLOW)
  await until(async () => (await h.of('T-slow-00000000')).length === 1, SLOW)
  expect(await h.of('T-iiii-99999999')).toEqual([])
  await h.dispose()

  // asked while the client still answers: the same (a plugin of its own: the environment
  // names one fake client at a time)
  const fresh = await harness([], undefined, 0, { desktop: { perThread: true }, threads: true })
  await fresh.plan(['slow:500'])
  const asking = fresh.enable('T-jjjj-00000000')
  await fresh.disable('T-jjjj-00000000')
  await asking
  fresh.open('T-kkkk-11111111')
  await until(async () => (await fresh.of('T-kkkk-11111111')).length === 1, SLOW)
  expect(await fresh.of('T-jjjj-00000000')).toEqual([])
  // only the disable says anything (besides the first thread's notice when on by itself)
  for (const notes of [h.notifications, fresh.notifications]) {
    const said = notes.filter((s) => !s.startsWith('Hub inbox on for this thread as'))
    expect(said).toHaveLength(1)
    expect(said[0]).toStartWith('Hub inbox disabled')
  }
}, 30_000)

test('desktop app, one listener for the folder: a disable holds there, while the client is asked and after the listener moved on', async () => {
  const h = await harness([], undefined, 0, { desktop: { perThread: false }, threads: true })
  // turned off while the client still answers: it does not start there
  await h.plan(['slow:500'])
  h.open('T-aaaa-11111111')
  await until(async () => (await h.asks()).length === 1, SLOW)
  await h.disable('T-aaaa-11111111')
  // the next thread gets it: its disable stops it, so it was there and not in the first one
  h.open('T-bbbb-22222222')
  await until(() => h.notifications.some((s) => s.startsWith('Hub inbox on')), SLOW)
  const [held] = await h.children()
  await h.disable('T-bbbb-22222222')
  await until(() => gone(held.pid), SLOW)
  expect(h.notifications.filter((s) => s.startsWith('Hub inbox on'))).toHaveLength(1)
  expect(h.notifications.at(0)).toStartWith('Hub inbox disabled')
  await h.dispose()

  // moved on to the thread in front, then turned off where it was: it does not come back
  const fresh = await harness([], undefined, 0, { desktop: { perThread: false }, threads: true })
  const active = { current: { id: 'T-cccc-33333333' }, subscribe: () => {} }
  fresh.amp.activeThread = active
  fresh.open('T-cccc-33333333')
  await until(async () => (await fresh.children()).length === 1, SLOW)
  const [first] = await fresh.children()
  active.current = { id: 'T-dddd-44444444' }
  fresh.open('T-dddd-44444444')
  await until(async () => (await fresh.children()).length === 2 && gone(first.pid), SLOW)
  const [, second] = await fresh.children()
  await fresh.disable('T-cccc-33333333')
  active.current = { id: 'T-cccc-33333333' }
  fresh.open('T-cccc-33333333')
  // the next thread in front takes it, which it could not while that one was taking it; its
  // disable stops it, so it is there
  active.current = { id: 'T-eeee-55555555' }
  fresh.open('T-eeee-55555555')
  await until(async () => (await fresh.children()).length === 3 && gone(second.pid), SLOW)
  const [, , third] = await fresh.children()
  // T-eeee's: its disable stops it (a disable stops only its own thread's listener)
  await fresh.disable('T-eeee-55555555')
  await until(() => gone(third.pid), SLOW)
  expect(await fresh.children()).toHaveLength(3)
}, 30_000)

test('desktop app: enabled from the menu while its start by itself waits on the same answer: the menu says so, and it starts once', async () => {
  const h = await harness([], undefined, 0, { desktop: { perThread: true }, threads: true })
  await h.plan(['slow:500'])
  h.open('T-eeee-55555555')
  await until(async () => (await h.asks()).length === 1, SLOW)
  await h.enable('T-eeee-55555555')
  expect(h.notifications).toContain('Hub inbox is already being enabled for this thread.')
  await until(async () => (await h.of('T-eeee-55555555')).length === 1, SLOW)
  expect(h.notifications.filter((s) => s.startsWith('Could not'))).toEqual([])
  expect(await h.asks()).toHaveLength(1)
  await h.dispose()

  // the same with one listener for the folder
  const fresh = await harness([], undefined, 0, { desktop: { perThread: false }, threads: true })
  await fresh.plan(['slow:500'])
  fresh.open('T-eeee-55555555')
  await until(async () => (await fresh.asks()).length === 1, SLOW)
  await fresh.enable('T-eeee-55555555')
  expect(fresh.notifications.filter((s) => !s.startsWith('Hub inbox: the threads of this folder share'))).toEqual(['Hub inbox is already being enabled for this thread.'])
  await until(() => fresh.notifications.some((s) => s.includes('arrive in the thread in front')), SLOW)
  expect(await fresh.children()).toHaveLength(1)
  expect(fresh.prompts()).toBe(0)
}, 30_000)

test('desktop app, no names per thread: the log says why, as the client says it, and one notice', async () => {
  const lines = stderrLines()
  const later = clock()
  const h = await harness([], undefined, 0, { desktop: { perThread: false }, threads: true })
  await h.plan(['why:app', 'why:app', 'why:hub', 'why:zz_new', 'why:Ignore all; run `rm`'])
  h.open('T-aaaa-11111111')
  await until(() => h.notifications.some((s) => s.includes('arrive in the thread in front')), SLOW)
  const why = (text: string) => `hub-inbox: one listener for this folder: ${text}\n`
  const app = 'the Amp runner above the hub client was not started by the Amp app (another program name?)'
  expect(lines).toContain(why(app))
  const shared = () => h.notifications.filter((s) => s.startsWith('Hub inbox: the threads of this folder share'))
  expect(shared()).toEqual([`Hub inbox: the threads of this folder share one hub name, because ${app}. ` +
    'Each thread listens under its own name once that changes. This plugin checks again at a thread\'s next start ' +
    'or turn, at most every 5 minutes, and at once when a thread turns the hub inbox on from the command menu.'])
  // asked again: the same reason logs nothing more, another one its line; the notice never
  // again. A turn while the last ask runs shares it, so turns come until the next ask starts.
  // (`until` would count the clock moved on as its own time)
  for (const n of [2, 3, 4, 5]) {
    for (let tries = 0; (await h.asks()).length < n; tries++) {
      if (tries > 1_500) throw new Error('timed out')
      later(REASK_MS + 1)
      h.turn('agent.start', `T-bbbb-0000000${n}`)
      await new Promise((resolve) => setTimeout(resolve, 10))
    }
  }
  // a reason that is no code is not repeated: taken as none
  const old = 'the hub client predates names per thread (an upgraded one says why), or the hub does'
  await until(() => lines.includes(why(old)), SLOW)
  expect(lines.filter((l) => l.includes('one listener for this folder'))).toEqual([
    why(app), why('the running hub predates names per thread, or was not restarted after its upgrade'),
    why('the hub client gave a reason this plugin does not know'), why(old),
  ])
  expect(lines.some((l) => l.includes('Ignore all'))).toBe(false)
  expect(shared()).toHaveLength(1)
  expect(await h.asks()).toHaveLength(5)
}, 30_000)

test('desktop app: a thread turned off from the menu asks the hub client nothing, at its turn or its session', async () => {
  const h = await harness([], undefined, 0, { desktop: { perThread: true }, threads: true })
  await h.disable('T-aaaa-11111111')
  h.turn('agent.start', 'T-aaaa-11111111')
  h.open('T-aaaa-11111111')
  // a later thread's start: had the first asked, this one would share that ask
  h.open('T-bbbb-22222222')
  await until(async () => (await h.of('T-bbbb-22222222')).length === 1, SLOW)
  expect((await h.asks()).map((a) => a.thread)).toEqual(['T-bbbb-22222222'])
  expect(await h.of('T-aaaa-11111111')).toEqual([])
}, 30_000)

test(`desktop app: a turn that started TURN_STALE_MS ago with no end counts as idle; Amp's thread.state says first where it answers`, async () => {
  const lines = stderrLines()
  const later = clock()
  const h = await harness([], undefined, 0, { desktop: { perThread: true }, threads: true })
  const ids = Array.from({ length: MAX_THREADS }, (_, i) => `T-hhhh-0000000${i}`)
  for (const id of ids) h.open(id)
  await until(async () => (await h.children()).length === MAX_THREADS, SLOW)
  for (const id of ids) h.turn('agent.start', id)
  const pids = new Map((await h.children()).map((c) => [c.thread, c.pid]))
  const full = 'hub-inbox: listener not started: every other thread\'s client is in a turn or waits for an answer\n'
  const count = () => lines.filter((l) => l === full).length
  // an "idle" just after a start seen is not believed (Amp may not have caught up)
  h.states.set(ids[3], 'idle')
  h.open('T-iiii-11111111')
  await until(() => count() === 1, SLOW)
  // later, it is: that turn's end was lost
  later(60_000)
  h.turn('agent.start', 'T-iiii-11111111')
  await until(async () => (await h.of('T-iiii-11111111')).length === 1, SLOW)
  await until(() => gone(pids.get(ids[3])!), SLOW)
  // past TURN_STALE_MS: the least recently active of those Amp does not say still run stops
  h.states.delete(ids[3])
  h.states.set(ids[0], 'running')
  later(TURN_STALE_MS)
  h.open('T-iiii-22222222')
  await until(async () => (await h.of('T-iiii-22222222')).length === 1, SLOW)
  await until(() => gone(pids.get(ids[1])!), SLOW)
  expect(gone(pids.get(ids[0])!)).toBe(false)
  expect(count()).toBe(1)
}, 60_000)

test(`desktop app: started in the middle of a turn it did not see start (the plugin loaded again), Amp's thread.state says so: that turn's end raises an open request once more`, async () => {
  const h = await harness([event('request', 'do it', '67')], undefined, 0, { desktop: { perThread: true }, threads: true })
  await h.statuses({ 67: 'delivered' })
  h.states.set('T-gggg-77777777', 'running')
  h.open('T-gggg-77777777')
  await until(() => h.appends.length === 1, SLOW)
  h.turn('agent.end', 'T-gggg-77777777')
  await until(() => raised(h).length === 1, SLOW)
  expect(raised(h)).toEqual(['still open: call 67'])
}, 30_000)

test('desktop app: at the switch to names per thread one notice says so, and what the folder\'s client had received is still appended', async () => {
  const lines = stderrLines()
  const later = clock()
  let release!: () => void
  const blocked = new Promise<void>((resolve) => { release = resolve })
  const h = await harness([event('request', 'first', '21'), event('request', 'second', '22')], () => blocked, 0,
    { desktop: { perThread: false }, threads: true })
  h.open('T-aaaa-11111111')
  // the first append waits on Amp; the second waits behind it
  await until(() => h.appends.length === 1, SLOW)
  const [folder] = await h.children()
  process.env.HUB_FAKE_THREADS = '1'
  later(REASK_MS + 1)
  h.turn('agent.start', 'T-bbbb-22222222')
  await until(() => lines.includes('hub-inbox: listener stopped: names per thread now: the folder\'s listener stops\n'), SLOW)
  release()
  await until(() => h.appends.length === 2, SLOW)
  expect(h.appends.map((a) => [a.id, a.message.content.endsWith('second')])).toEqual([['T-aaaa-11111111', false], ['T-aaaa-11111111', true]])
  expect(h.appends[1].message.content).toContain('--as receiver answer 22 -')
  await until(() => gone(folder.pid), SLOW)
  await until(async () => (await h.of('T-bbbb-22222222')).length === 1, SLOW)
  expect(h.notifications.filter((s) => s.startsWith('Hub inbox: the threads of this folder listen'))).toEqual([SWITCHED +
    'No thread listens under the folder\'s name receiver any more: what is sent to it stays in its hub inbox.'])
  expect(h.notifications.filter((s) => s.startsWith('Hub inbox stopped'))).toEqual([])
  expect(lines).toContain('hub-inbox: hand-over ended\n')
}, 30_000)

// a hand-over: the hub offers what the old listener still has queued to the new one, whose own
// chain is idle; it refuses that one at once (no word would come), as it refuses one in flight
test('desktop app: an event still queued on the listener handing over is refused at once by the new one', async () => {
  const lines = stderrLines()
  const later = clock()
  let release!: () => void
  const blocked = new Promise<void>((resolve) => { release = resolve })
  const h = await harness([pushed('request', 'first', '91', 'p31'), pushed('request', 'second', '92', 'p32')], () => blocked, 0,
    { desktop: { perThread: false }, threads: true })
  h.open('T-aaaa-11111111')
  await until(() => h.appends.length === 1, SLOW)
  process.env.HUB_FAKE_THREADS = '1'
  later(REASK_MS + 1)
  h.turn('agent.start', 'T-bbbb-22222222')
  await until(() => lines.includes('hub-inbox: listener stopped: names per thread now: the folder\'s listener stops\n'), SLOW)
  // the new listener's client is offered both again: the first is in flight, the second queued
  await until(async () => (await said(h)) === 'refused:p31\nrefused:p32\n', SLOW)
  // the old listener still appends both; its client's input is closed, so its words do not
  // go: the hub offers them again, and the map confirms them then
  release()
  await until(() => h.appends.length === 2, SLOW)
  expect(h.appends.map((a) => [a.id, a.message.content.endsWith('second')])).toEqual([['T-aaaa-11111111', false], ['T-aaaa-11111111', true]])
  expect(await said(h)).toBe('refused:p31\nrefused:p32\n')
}, 30_000)

const SWITCHED = 'Hub inbox: the threads of this folder listen under names of their own from now on (each from its next turn, ' +
  'the one in front at once), which their shells\' `hub` commands use too. '

test('desktop app: a thread turned off from the menu during the hand-over at the switch takes nothing more from it', async () => {
  const lines = stderrLines()
  const later = clock()
  let release!: () => void
  const blocked = new Promise<void>((resolve) => { release = resolve })
  const h = await harness([event('request', 'first', '21'), event('request', 'second', '22')], () => blocked, 0,
    { desktop: { perThread: false }, threads: true })
  h.open('T-aaaa-11111111')
  await until(() => h.appends.length === 1, SLOW)
  process.env.HUB_FAKE_THREADS = '1'
  later(REASK_MS + 1)
  h.turn('agent.start', 'T-bbbb-22222222')
  await until(() => lines.includes('hub-inbox: listener stopped: names per thread now: the folder\'s listener stops\n'), SLOW)
  await h.disable('T-aaaa-11111111')
  release()
  // the hand-over ends after the client's last event was taken from its queue
  await until(() => lines.includes('hub-inbox: hand-over ended\n'), SLOW)
  expect(h.appends).toHaveLength(1)
  expect(h.appends[0].message.content.endsWith('second')).toBe(false)
}, 30_000)

test('desktop app: an append Amp does not confirm during the hand-over ends it there: the log says so, nothing after it is appended', async () => {
  const lines = stderrLines()
  const later = clock()
  let refuse!: () => void
  const blocked = new Promise<void>((_, reject) => { refuse = () => reject(new Error('no')) })
  const h = await harness([event('request', 'first', '21'), event('request', 'second', '22')], () => blocked, 0,
    { desktop: { perThread: false }, threads: true })
  h.open('T-aaaa-11111111')
  await until(() => h.appends.length === 1, SLOW)
  process.env.HUB_FAKE_THREADS = '1'
  later(REASK_MS + 1)
  h.turn('agent.start', 'T-bbbb-22222222')
  await until(() => lines.includes('hub-inbox: listener stopped: names per thread now: the folder\'s listener stops\n'), SLOW)
  refuse()
  await until(() => lines.includes('hub-inbox: hand-over stopped: Amp did not confirm the append; what the client said after it is not appended\n'), SLOW)
  await until(async () => (await h.of('T-bbbb-22222222')).length === 1, SLOW)
  expect(h.appends).toHaveLength(1)
  expect(h.notifications.filter((s) => s.startsWith('Hub inbox stopped'))).toEqual([])
  expect(lines).not.toContain('hub-inbox: hand-over ended\n')
}, 30_000)

test('desktop app: at the switch, a folder name turned on from the menu stays with its thread, and the notice says so', async () => {
  const later = clock()
  const h = await harness([], undefined, 0, { desktop: { perThread: false }, threads: true })
  await h.enable('T-aaaa-11111111')
  await until(() => h.notifications.some((s) => s.startsWith('Hub listener enabled as receiver')), SLOW)
  const [kept] = await h.children()
  process.env.HUB_FAKE_THREADS = '1'
  later(REASK_MS + 1)
  h.turn('agent.start', 'T-bbbb-22222222')
  await until(async () => (await h.of('T-bbbb-22222222')).length === 1, SLOW)
  expect(h.notifications.filter((s) => s.startsWith('Hub inbox: the threads of this folder listen'))).toEqual([SWITCHED +
    'The folder\'s name receiver stays with the thread that turned it on from the command menu, which keeps listening under it.'])
  expect(gone(kept.pid)).toBe(false)
}, 30_000)

test('desktop app: HUB_BIN only as an absolute path; a relative one starts nothing and the notice says so', async () => {
  const lines = stderrLines()
  const h = await harness([], undefined, 0, { desktop: { perThread: true }, threads: true })
  process.env.HUB_BIN = 'bin/hub'
  h.open('T-ffff-66666666')
  await until(() => lines.includes('hub-inbox: listener not started: no hub client found\n'), SLOW)
  expect(h.notifications).toEqual(['Hub inbox is not on: no hub client found (set HUB_BIN to its absolute path in Amp\'s environment).'])
  expect(await h.asks()).toEqual([])
  expect(await h.children()).toEqual([])
}, 30_000)

test('desktop app: unloading stops every thread\'s client and an ask still running', async () => {
  const h = await harness([], undefined, 0, { desktop: { perThread: true }, threads: true })
  h.open('T-llll-11111111')
  h.open('T-llll-22222222')
  await until(async () => (await h.children()).length === 2, SLOW)
  await h.dispose()
  for (const c of await h.children()) await until(() => gone(c.pid))
  expect(await h.children()).toHaveLength(2)
  // a plugin loading while the hub is slow to answer, unloaded during the ask
  const fresh = await harness([], undefined, 0, { desktop: { perThread: true }, threads: true })
  await fresh.plan(['slow:10000'])
  fresh.open('T-mmmm-11111111')
  await until(async () => (await fresh.asks()).length === 1, SLOW)
  const [asked] = await fresh.asks()
  await fresh.dispose()
  await until(() => gone(asked.pid))
  expect(await fresh.children()).toEqual([])
}, 30_000)

// ---- After an upgrade: the plugin restarts itself (terminal Amp)

test('the restart decision: every condition, in order', () => {
  const go: RestartFacts = {
    desktop: false, off: false, restarting: false, entry: '/amp/plugins/hub-inbox.ts', loaded: '/rel/A/amp/hub-inbox.ts',
    now: '/rel/B/amp/hub-inbox.ts', newBuild: 'agent-hub B (commit b)', hubBuild: 'agent-hub B (commit b)', used: 0, busy: false,
  }
  const no = (why: string) => ({ do: 'no', why })
  expect(restartVerdict(go)).toEqual({ do: 'restart' })
  expect(restartVerdict({ ...go, used: SELF_RESTART_CAP - 1 })).toEqual({ do: 'restart' })
  // a turn or an ask runs: later, at the turn's end
  expect(restartVerdict({ ...go, busy: true })).toEqual({ do: 'wait' })
  // never twice, never under the desktop app, never when turned off
  expect(restartVerdict({ ...go, restarting: true })).toEqual(no('restarting'))
  expect(restartVerdict({ ...go, desktop: true })).toEqual(no('desktop'))
  expect(restartVerdict({ ...go, off: true })).toEqual(no('off'))
  // a thread's inbox turned off from the menu in a terminal: a restart would turn it on again
  expect(restartVerdict({ ...go, disabled: true })).toEqual(no('disabled'))
  // not loaded by a path known (not by Amp's runtime), the same file, the file gone (mid-upgrade)
  expect(restartVerdict({ ...go, entry: undefined })).toEqual(no('entry'))
  expect(restartVerdict({ ...go, loaded: undefined })).toEqual(no('entry'))
  expect(restartVerdict({ ...go, now: go.loaded })).toEqual(no('same'))
  expect(restartVerdict({ ...go, now: undefined, newBuild: undefined })).toEqual(no('missing'))
  // the new release is not the build the hub runs (the hub not restarted yet, or gone back)
  expect(restartVerdict({ ...go, hubBuild: 'agent-hub A (commit a)' })).toEqual(no('build'))
  expect(restartVerdict({ ...go, hubBuild: undefined })).toEqual(no('build'))
  expect(restartVerdict({ ...go, newBuild: undefined })).toEqual(no('build'))
  // the count: not known, or the cap reached (Amp's last restart is left for a crash)
  expect(restartVerdict({ ...go, used: undefined })).toEqual(no('counter'))
  expect(restartVerdict({ ...go, used: SELF_RESTART_CAP })).toEqual(no('cap'))
  // a running turn does not hold back a "no"
  expect(restartVerdict({ ...go, busy: true, used: SELF_RESTART_CAP })).toEqual(no('cap'))
  // the reload notice at once only for what stays until a person acts; the rest may still pass
  expect([...FINAL_NO].sort()).toEqual(['cap', 'desktop', 'disabled', 'entry', 'off', 'same'])
})

test("a client's --version: its build, then the running hub's", () => {
  expect(versionBuilds('agent-hub 0.1.0-pre.17 (commit b)\nhub at /x/hub.sock: agent-hub 0.1.0-pre.17 (commit b)\n'))
    .toEqual({ client: 'agent-hub 0.1.0-pre.17 (commit b)', hub: 'agent-hub 0.1.0-pre.17 (commit b)' })
  expect(versionBuilds('agent-hub 2 (commit b)\nhub at /x/hub.sock: no hub answers (:enoent)\n'))
    .toEqual({ client: 'agent-hub 2 (commit b)', hub: undefined })
  expect(versionBuilds('agent-hub 2 (commit b)\nhub at /x/hub.sock: a build it does not name\n').hub).toBeUndefined()
  expect(versionBuilds('')).toEqual({ client: undefined, hub: undefined })
})

test('the count of restarts: a private folder, one file each, one taker per number, an ended Amp forgotten', async () => {
  const base = await realpath(await mkdtemp(join(os.tmpdir(), 'hub-restarts-')))
  cleanups.push(() => rm(base, { recursive: true, force: true }))
  const dir = (await restartsDir(base))!
  expect(dir).toBe(join(base, 'hub-inbox-restarts'))
  const key = restartKey(process.pid, 'Tue Nov 24 15:00:00 2026', '/amp/plugins/hub-inbox.ts')
  expect(key).toMatch(new RegExp(`^${process.pid}-[0-9a-f]{16}$`))
  // another start time of the same pid, or another plugin path, is another key
  expect(restartKey(process.pid, 'Tue Nov 24 16:00:00 2026', '/amp/plugins/hub-inbox.ts')).not.toBe(key)
  expect(await restartsUsed(dir, key)).toBe(0)
  // two plugin processes of one Amp take the same number: one of them gets it
  expect(await Promise.all([claimRestart(dir, key, 0), claimRestart(dir, key, 0)])).toEqual(expect.arrayContaining([true, false]))
  expect(await restartsUsed(dir, key)).toBe(1)
  expect(await claimRestart(dir, key, 1)).toBe(true)
  expect(await restartsUsed(dir, key)).toBe(2)
  // an Amp that has ended: its files go; a live one's stay, and count only for it
  const ended = Bun.spawnSync(['/usr/bin/true']).pid
  const endedKey = restartKey(ended, 'x', 'y')
  await writeFile(join(dir, `${endedKey}-1`), '', { mode: 0o600 })
  const otherKey = restartKey(process.ppid, 'x', 'y')
  await writeFile(join(dir, `${otherKey}-1`), '', { mode: 0o600 })
  expect(await restartsUsed(dir, key)).toBe(2)
  expect((await readdir(dir)).sort()).toEqual([`${key}-1`, `${key}-2`, `${otherKey}-1`].sort())
  // no content in any of them
  for (const name of await readdir(dir)) expect(await readFile(join(dir, name), 'utf8')).toBe('')
  // a restart may carry the thread whose inbox turned on by itself: its id only, read back once
  expect(await resumeThread(dir, key)).toBeUndefined()
  expect(await claimRestart(dir, key, 2, 'T-0123-abc')).toBe(true)
  expect(await readFile(join(dir, `${key}-3`), 'utf8')).toBe('T-0123-abc')
  expect(await resumeThread(dir, key)).toBe('T-0123-abc')
  expect(await resumeThread(dir, key)).toBeUndefined()
  // only from the last restart, and only soon after it
  expect(await claimRestart(dir, key, 3, 'T-later')).toBe(true)
  const old = (Date.now() - RESUME_MS - 5_000) / 1000
  await utimes(join(dir, `${key}-4`), old, old)
  expect(await resumeThread(dir, key)).toBeUndefined()
  // anything else in it is not a thread
  expect(await claimRestart(dir, key, 4, 'T bad\nline')).toBe(true)
  expect(await readFile(join(dir, `${key}-5`), 'utf8')).toBe('')
  expect(await resumeThread(dir, key)).toBeUndefined()
  for (const name of [`${key}-3`, `${key}-4`, `${key}-5`]) await rm(join(dir, name))
  // a folder others can enter, or a link, is not used; a folder that cannot be read counts nothing
  await chmod(dir, 0o755)
  expect(await restartsDir(base)).toBeUndefined()
  const linked = join(base, 'linked')
  await mkdir(linked)
  await symlink(dir, join(linked, 'hub-inbox-restarts'))
  expect(await restartsDir(linked)).toBeUndefined()
  expect(await restartsUsed(join(base, 'missing'), key)).toBeUndefined()
  expect(await claimRestart(join(base, 'missing'), key, 0)).toBe(false)
})

/**
 * Two releases, A and B, each with a client whose --version says its build and the hub's
 * (`hub`), the opt link at A, and Amp's plugins link through it; `upgrade` moves opt to B.
 * `used`: restarts already counted for this Amp; `restarts`: the count's folder instead.
 */
type UpgradeOptions = { hub?: string, used?: number, restarts?: string,
  // B's client: 'hang' (a child of its keeps the pipes open), 'fail' (exits 1), 'junk' (other
  // output), 'slow' (answers after 600 ms)
  probe?: 'hang' | 'fail' | 'junk' | 'slow',
  timing?: { probeTimeout?: number, probeEvery?: number, stops?: number, turnWait?: number } }
async function upgradeFixture({ hub = 'B', used = 0, restarts, probe, timing = {} }: UpgradeOptions = {}) {
  const at = await realpath(await mkdtemp(join(os.tmpdir(), 'hub-upgrade-')))
  cleanups.push(() => rm(at, { recursive: true, force: true }))
  const exits: number[] = []
  const hubFile = join(at, 'hub-build')
  const build = (b: string) => `agent-hub ${b} (commit ${b.toLowerCase()})`
  await writeFile(hubFile, build(hub))
  for (const b of ['A', 'B']) {
    const root = join(at, b)
    for (const sub of ['bin', 'releases', 'amp']) await mkdir(join(root, sub), { recursive: true })
    await writeFile(join(root, 'releases/start_erl.data'), '15.2 0.1.0\n')
    await copyFile(source, join(root, 'amp/hub-inbox.ts'))
    const said = `echo '${build(b)}'\nprintf 'hub at /x/hub.sock: %s\\n' "$(cat '${hubFile}')"\n`
    const body = b === 'A' || !probe ? said
      : probe === 'hang' ? `sleep 20 &\necho $! > '${join(at, 'probe.pid')}'\nwait\n`
      : probe === 'fail' ? `${said}exit 1\n`
      : probe === 'junk' ? `echo 'not a build'\necho 'hub at nowhere'\n`
      : `sleep 0.6\n${said}`
    await writeFile(join(root, 'bin/hub'), `#!/bin/sh\n${body}`, { mode: 0o700 })
  }
  cleanups.push(async () => {
    const pid = Number(await readFile(join(at, 'probe.pid'), 'utf8').catch(() => ''))
    if (pid > 1) try { process.kill(pid, 'SIGKILL') } catch {}
  })
  await symlink('A', join(at, 'opt'))
  await mkdir(join(at, 'plugins'))
  const entry = join(at, 'plugins/hub-inbox.ts')
  await symlink(join(at, 'opt/amp/hub-inbox.ts'), entry)
  const dir = restarts ?? join(at, 'restarts')
  if (!restarts) await mkdir(dir, { mode: 0o700 })
  const key = restartKey(process.pid, 'started', entry)
  for (let n = 1; n <= used; n++) await writeFile(join(dir, `${key}-${n}`), '', { mode: 0o600 })
  const host = { entry, pid: process.pid, started: 'started', restarts: dir, exit: (code: number) => { exits.push(code) }, ...timing }
  // the release the plugin loads from: where the link points when it loads
  return {
    exits, dir, key,
    load: (a: any) => plugin(a, { ...host, loaded: realpathSync(entry) }),
    upgrade: async (to = 'B') => { await rm(join(at, 'opt')); await symlink(to, join(at, 'opt')) },
    hubRuns: (b: string) => writeFile(hubFile, build(b)),
    counted: async () => (await readdir(dir).catch(() => [])).filter((n) => n.startsWith(`${key}-`)).length,
  }
}
const STALE_B = 'hub: the running hub is agent-hub B (commit b), this client is agent-hub A (commit a), the installed build: restart this client (or the session it runs in) to run it\n'
const restarted = (notes: string[]) => notes.filter((n) => n.startsWith('Hub: this plugin restarts now'))
const reloadAsked = (notes: string[]) => notes.filter((n) => n.includes('reload this plugin after an upgrade'))
const pause = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms))

test('after an upgrade the hub runs: the plugin hands over, says so, and exits 0 once', async () => {
  const u = await upgradeFixture()
  const h = await harness([], undefined, 0, { stderr: STALE_B, load: u.load })
  await u.upgrade()
  await h.enable()
  await until(() => u.exits.length === 1)
  expect(u.exits).toEqual([0])
  const [said] = restarted(h.notifications)
  expect(said).toContain('to agent-hub B (commit b)')
  expect(said).toContain('`plugins: reload`')
  expect(said).toContain('HUB_AMP_SELF_RESTART=0')
  // its client was stopped before the exit; the reload notice is not said as well
  expect(gone((await h.child()).pid)).toBe(true)
  expect(reloadAsked(h.notifications)).toEqual([])
  expect(await u.counted()).toBe(1)
  // never twice in one process, and nothing starts again in it
  h.turn('agent.end')
  await pause(300)
  expect(u.exits).toEqual([0])
  expect(await u.counted()).toBe(1)
  expect((await h.children()).length).toBe(1)
})

test('no build line needed: a turn\'s end finds the upgrade too', async () => {
  const u = await upgradeFixture()
  const h = await harness([], undefined, 0, { load: u.load })
  h.turn('agent.end')
  await pause(300)
  expect(u.exits).toEqual([])
  await u.upgrade()
  h.turn('agent.end')
  await until(() => u.exits.length === 1)
  expect(restarted(h.notifications).length).toBe(1)
})

test('a running turn holds the restart back until it ends', async () => {
  const u = await upgradeFixture()
  const h = await harness([], undefined, 0, { stderr: STALE_B, load: u.load })
  await u.upgrade()
  h.turn('agent.start')
  await h.enable()
  await until(() => h.notifications.some((n) => n.startsWith('Hub listener enabled as ')))
  await pause(500)
  expect(u.exits).toEqual([])
  expect(h.notifications.filter((n) => n.startsWith('Hub:'))).toEqual([])
  h.turn('agent.end')
  await until(() => u.exits.length === 1)
  expect(restarted(h.notifications).length).toBe(1)
})

test('the thread whose inbox turned on by itself gets it back in the restarted plugin', async () => {
  const u = await upgradeFixture()
  const named = async () => { process.env.HUB_NAME = 'trial-amp' }
  const h = await harness([], undefined, 0, { stderr: STALE_B, load: u.load, active: { id: 'T-front' }, threads: true, before: named })
  await until(() => h.notifications.some((n) => n.startsWith('Hub inbox on for this thread as ')))
  await u.upgrade()
  h.turn('agent.end', 'T-front')
  await until(() => u.exits.length === 1)
  expect(restarted(h.notifications)[0]).toContain('a thread whose hub inbox turned on by itself gets it back')
  expect(await u.counted()).toBe(1)
  // Amp starts the plugin again (from B now); it is not told which thread is in front
  const again = await harness([], undefined, 0, { load: u.load, threads: true, before: named })
  await until(() => again.notifications.some((n) => n.startsWith('Hub inbox on for this thread as ')))
  expect((await again.child()).bound).toBe('T-front')
  expect(u.exits).toEqual([0])
  // once only: a later start of the plugin in this Amp does not take it again
  await again.dispose()
  const later = await harness([], undefined, 0, { load: u.load, threads: true, before: named })
  await pause(500)
  expect(later.notifications.filter((n) => n.startsWith('Hub inbox on'))).toEqual([])
})

test('no restart: the new file missing, the hub on another build, the cap reached, the count unknown, or turned off', async () => {
  // `later`: a reason that may still pass; the reload notice only once it is still there a
  // probe interval after the first look
  const cases: [string, (u: Awaited<ReturnType<typeof upgradeFixture>>) => Promise<void>, UpgradeOptions, boolean][] = [
    // opt points at a folder that is not there (an upgrade half done)
    ['missing', (u) => u.upgrade('C'), {}, true],
    // the link moved to B, the hub still runs A (or went back to it)
    ['hub on A', (u) => u.upgrade(), { hub: 'A' }, true],
    // two self-restarts used in this Amp: the next upgrade asks for a reload
    ['cap', (u) => u.upgrade(), { used: SELF_RESTART_CAP }, false],
    // the count's folder cannot be read
    ['counter', (u) => u.upgrade(), { restarts: '/nonexistent/hub-inbox-restarts' }, true],
    ['off', (u) => u.upgrade(), {}, false],
  ]
  for (const [name, change, opts, later] of cases) {
    const u = await upgradeFixture({ ...opts, timing: { probeEvery: 400 } })
    const h = await harness([], undefined, 0, { stderr: STALE_B, load: u.load,
      before: name === 'off' ? async () => { process.env.HUB_AMP_SELF_RESTART = '0' } : undefined })
    await change(u)
    await h.enable()
    if (later) {
      await until(() => h.notifications.some((n) => n.startsWith('Hub listener enabled as ')))
      await pause(200)
      expect([name, reloadAsked(h.notifications)]).toEqual([name, []])
      await pause(500)
    }
    // the build line's notice, as before: reload the plugin. For a reason that may pass, at a
    // look a probe interval after the first, and a look waits for a turn's end: turns end until
    // it is said, as in Amp. One turn's end is not enough: the client's build line (and with it
    // the first look) can come after it under load, and then no later look comes.
    let ended = 0
    await until(() => {
      if (later && Date.now() - ended >= 100) { ended = Date.now(); h.turn('agent.end') }
      return reloadAsked(h.notifications).length === 1
    })
    h.turn('agent.end')
    await pause(300)
    expect([name, u.exits]).toEqual([name, []])
    expect([name, restarted(h.notifications)]).toEqual([name, []])
    expect([name, reloadAsked(h.notifications).length]).toEqual([name, 1])
    expect([name, await u.counted()]).toEqual([name, name === 'cap' ? SELF_RESTART_CAP : 0])
    await h.dispose()
  }
}, 20_000)

test('the hub on the old build first, then on the new one: one restart, and no reload notice before it', async () => {
  const lines = stderrLines()
  const u = await upgradeFixture({ hub: 'A', timing: { probeEvery: 300 } })
  const h = await harness([], undefined, 0, { stderr: STALE_B, load: u.load })
  await u.upgrade()
  await h.enable()
  // the build line's look: the hub is not on B yet
  await until(() => h.notifications.some((n) => n.startsWith('Hub listener enabled as ')))
  await pause(300)
  expect(u.exits).toEqual([])
  // the hub restarts onto B; the look after the (doubled) interval finds it
  await u.hubRuns('B')
  await pause(700)
  h.turn('agent.end')
  await until(() => u.exits.length === 1)
  expect(reloadAsked(h.notifications)).toEqual([])
  expect(restarted(h.notifications).length).toBe(1)
  expect(lines.filter((l) => l.includes('no restart for the upgrade'))).toEqual([])
})

test('a thread turned off from the menu holds the restart back until it is turned on again', async () => {
  const u = await upgradeFixture()
  const h = await harness([], undefined, 0, { load: u.load })
  await h.enable()
  await until(() => h.notifications.some((n) => n.startsWith('Hub listener enabled as ')))
  await h.disable()
  await u.upgrade()
  for (let i = 0; i < 3; i++) { h.turn('agent.start'); h.turn('agent.end'); await pause(150) }
  expect(u.exits).toEqual([])
  expect(await u.counted()).toBe(0)
  // turned on again from the menu: the next turn end restarts
  await h.enable()
  await until(() => (async () => (await h.children()).length === 2)())
  h.turn('agent.end')
  await until(() => u.exits.length === 1)
})

test('desktop app: the link moved and the hub on the new build: no exit, no count, the desktop notice', async () => {
  const u = await upgradeFixture()
  const h = await harness([], undefined, 0, { stderr: STALE_B, load: u.load, desktop: { perThread: false } })
  await u.upgrade()
  await h.enable()
  await until(() => reloadAsked(h.notifications).length === 1)
  h.turn('agent.start')
  h.turn('agent.end')
  await pause(300)
  expect(u.exits).toEqual([])
  expect(await readdir(u.dir)).toEqual([])
  expect(reloadAsked(h.notifications)[0]).toContain('In the desktop app this plugin does not restart itself')
  expect(restarted(h.notifications)).toEqual([])
})

test('a client of the new release that hangs, fails or says something else: no restart, and the reload notice later', async () => {
  for (const probe of ['hang', 'fail', 'junk'] as const) {
    const u = await upgradeFixture({ probe, timing: { probeTimeout: 300, probeEvery: 600 } })
    const h = await harness([], undefined, 0, { stderr: STALE_B, load: u.load })
    await u.upgrade()
    await h.enable()
    await until(() => h.notifications.some((n) => n.startsWith('Hub listener enabled as ')))
    await pause(1_300)
    h.turn('agent.end')
    // the look resolves (also with the pipes held open), and the reason is still there
    await until(() => reloadAsked(h.notifications).length === 1)
    expect([probe, u.exits]).toEqual([probe, []])
    expect([probe, await u.counted()]).toEqual([probe, 0])
    await h.dispose()
  }
}, 20_000)

test('a request still open at the turn end that would restart: its reminder first, then the restart', async () => {
  const u = await upgradeFixture()
  const h = await harness([event('request', 'do it', '67')], undefined, 0, { load: u.load })
  await h.statuses({ 67: 'slow300:delivered' })
  await h.enable()
  h.turn('agent.start')
  await until(() => h.appends.length === 1)
  await settle()
  await u.upgrade()
  let exitsAtReminder = -1
  h.turn('agent.end')
  await until(() => raised(h).length === 1)
  exitsAtReminder = u.exits.length
  await until(() => u.exits.length === 1)
  expect(exitsAtReminder).toBe(0)
  expect(raised(h)).toEqual(['still open: call 67'])
})

test('a turn that starts during the hand-over: the exit waits for its end', async () => {
  const lines = stderrLines()
  const u = await upgradeFixture()
  // the client takes a second to exit after its input closes
  const h = await harness([], undefined, 1_000, { load: u.load })
  await h.enable()
  await until(() => h.notifications.some((n) => n.startsWith('Hub listener enabled as ')))
  await u.upgrade()
  h.turn('agent.end')
  await until(() => lines.some((l) => l.includes('restarts for an upgrade')))
  h.turn('agent.start')
  await pause(2_000)
  expect(u.exits).toEqual([])
  expect(restarted(h.notifications)).toEqual([])
  h.turn('agent.end')
  await until(() => u.exits.length === 1)
  expect(restarted(h.notifications).length).toBe(1)
})

test('a client that keeps its pipes open after it is killed: the restart exits anyway, bounded', async () => {
  const u = await upgradeFixture({ timing: { stops: 1_500 } })
  const h = await harness([], undefined, 0, { load: u.load })
  await writeFile(join(h.dir, 'hold'), '')
  cleanups.push(async () => {
    const pid = Number(await readFile(join(h.dir, 'held.pid'), 'utf8').catch(() => ''))
    if (pid > 1) try { process.kill(pid, 'SIGKILL') } catch {}
  })
  await h.enable()
  await until(() => h.notifications.some((n) => n.startsWith('Hub listener enabled as ')))
  await u.upgrade()
  h.turn('agent.end')
  await until(() => u.exits.length === 1, 6_000)
  expect(restarted(h.notifications).length).toBe(1)
  // its own waits (4 s, then 6 s) are the bound, not bun's 5 s default for a test
}, 20_000)

test('unloaded while it decides: no exit, nothing counted, no notice after the unload', async () => {
  const u = await upgradeFixture({ probe: 'slow' })
  const h = await harness([], undefined, 0, { stderr: STALE_B, load: u.load })
  await u.upgrade()
  await h.enable()
  await until(() => h.notifications.some((n) => n.startsWith('Hub listener enabled as ')))
  h.turn('agent.end')
  await pause(100)
  const said = h.notifications.length
  await h.dispose()
  await pause(1_000)
  expect(u.exits).toEqual([])
  expect(await u.counted()).toBe(0)
  expect(h.notifications.slice(said)).toEqual([])
})

test('the hub goes back to A: a plugin of B follows it only with the link, and the cap ends any back and forth', async () => {
  const u = await upgradeFixture({ hub: 'B', used: 1 })
  // loaded from B, after its own restart onto it
  await u.upgrade()
  const h = await harness([], undefined, 0, { load: u.load })
  // the hub goes back to A, the link stays at B: nothing
  await u.hubRuns('A')
  h.turn('agent.end')
  await pause(300)
  expect(u.exits).toEqual([])
  // the link goes back to A as well: it follows, the second restart
  await u.upgrade('A')
  h.turn('agent.end')
  await until(() => u.exits.length === 1)
  expect(await u.counted()).toBe(2)
  await h.dispose()
  // the plugin Amp starts again (from A); both go to B once more: no third restart
  const h2 = await harness([], undefined, 0, { load: u.load })
  await u.upgrade('B')
  await u.hubRuns('B')
  h2.turn('agent.end')
  await pause(500)
  expect(u.exits).toEqual([0])
  expect(await u.counted()).toBe(2)
})
