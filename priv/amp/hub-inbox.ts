/**
 * Local hub push into an Amp thread. No listener, credentials, or consent files of our own.
 *
 * It turns on by itself for the first local thread this Amp process opens, under the name the
 * hub client resolves for this Amp (HUB_NAME, the Rex pane's name, or one the hub chooses from
 * the folder): nothing to do per thread. "Disable hub inbox for this thread" holds until the
 * plugin reloads. It stays off in a turn the hub runs headless (HUB_HEADLESS_TURN) and on a
 * remote executor. A further thread is opted in from the command menu, with a name typed then.
 *
 * Under the Amp desktop app (one process, its runner, runs every thread; this plugin runs once
 * per folder it serves) each thread has its own name instead: the plugin starts a client per
 * thread with the thread's id (AMP_CURRENT_THREAD_ID), and the hub names it
 * `<folder>-amp-<end of the thread id>`, the name the thread's shell commands get too. At most
 * MAX_THREADS of them run at once; a client the hub does not name per thread (one older than
 * this plugin) keeps one listener for the folder, as before.
 */
import type { PluginAPI, PluginThread, ThreadID } from '@ampcode/plugin'

type PluginThreadUI = { input: (options: any) => Promise<string | undefined>, notify: (text: string) => Promise<void> }
import { spawn, type ChildProcessWithoutNullStreams } from 'node:child_process'
import { createHash } from 'node:crypto'
import { access, lstat, mkdir, open, readdir, readFile, readlink, realpath, unlink, writeFile } from 'node:fs/promises'
import { constants, existsSync } from 'node:fs'
import { dirname, isAbsolute, join } from 'node:path'
import { homedir, tmpdir } from 'node:os'
import { fileURLToPath } from 'node:url'

export const description = 'Hub requests, answers, notes, and cancellations in a local Amp thread, on by itself.'

// bin/hub limits wire lines to 1 MB; allow the MCP envelope and JSON escaping.
const MAX_LINE = 2_000_000
const MAX_QUEUED = 64
const MAX_QUEUED_BYTES = 16_000_000
// How far above this file a release root may be (it has `bin/hub` and `releases/`).
const RELEASE_LEVELS = 5
// Under the desktop app: how many threads' clients run at once (each one beam.smp of 6-10 MB).
// Amp says nothing when a thread is closed or archived, so the least recently active one stops
// for a new one; it starts again at its thread's next session or turn.
export const MAX_THREADS = 8
// Under the desktop app: how long the one `whoami` that tells whether the hub names threads may
// take (the client compiles at its start: seconds on a busy machine), and when it is asked again
// at a later thread's start or turn: after a client or hub that does not (REASK_MS, so a hub
// upgraded meanwhile is found by itself), and after no answer (RETRY_MS).
const ASK_TIMEOUT_MS = 30_000
export const REASK_MS = 5 * 60_000
export const RETRY_MS = 30_000
// Under the desktop app: a thread whose turn started this long ago, with no agent.end since,
// counts as idle when a client must stop for another (`makeRoom`), unless Amp's thread.state
// says it runs. Amp sends nothing inside a turn that this plugin can watch without a say in it
// (tool.call and tool.result are requests whose answer decides them), so the bound counts from
// the turn's start: 4 hours, well past a turn a person waits for, so that an agent.end lost to a
// runner crash or a thread closed mid-turn does not hold a client's place for good.
export const TURN_STALE_MS = 4 * 60 * 60_000
// How long Amp's thread.state may take to answer, and how long after a turn's start its "idle"
// may be one that has not caught up with it yet.
const STATE_TIMEOUT_MS = 1_000
const STATE_LAG_MS = 30_000
// At the switch to names per thread: how long the folder's listener may take to append what its
// client had already received.
const DRAIN_MS = 5_000
// Under the desktop app, why the hub names no thread for a thread's client (whoami's
// `no_thread`, a code): one line each, for the log and the one notice.
const NO_THREAD: Record<string, string> = {
  name: 'a hub name is set for the app (HUB_NAME, or a Rex pane\'s), which every thread then shares',
  hub: 'the running hub predates names per thread, or was not restarted after its upgrade',
  processes: 'the hub client could not list its parent processes',
  app: 'the Amp runner above the hub client was not started by the Amp app (another program name?)',
  thread_id: 'Amp gave a thread id the hub does not take',
  headless: 'HUB_HEADLESS_TURN=1 is set for the app, and a headless turn names no thread',
  runner: 'the hub client is not the Amp runner\'s own (another program between them, or re-parented)',
}
// A client older than `no_thread` says no reason.
const NO_THREAD_OLD = 'the hub client predates names per thread (an upgraded one says why), or the hub does'
// The desktop app's runner sets this in what it starts (plugins included); a terminal Amp does not.
const runner = () => !!process.env.AMP_RUNNER_SUPERVISOR_PID

/**
 * The bin/hub of the release this file shipped in, by a path that survives an upgrade, or
 * undefined. The release is found with symlinks resolved (brew's Cellar/agent-hub/VERSION, an
 * archive's versioned directory), but that path is deleted by the next upgrade while Amp keeps
 * this plugin loaded. So the same client is named, when it can be, by the first of these that
 * is the same file:
 *  1. a `hub` on PATH (/opt/homebrew/bin/hub: the name the Claude side shows);
 *  2. the release as the plugin file was reached, each step of its link chain with directories
 *     not resolved. Bun hands `import.meta.url` resolved, so the chain starts at the path the
 *     runtime was given (`process.argv[1]`, Amp's plugins dir) as well;
 *  3. brew's opt path for a Cellar path (PREFIX/Cellar/agent-hub/V/X -> PREFIX/opt/agent-hub/X), and
 *     the archive install's ~/.local/agent-hub/current/bin/hub;
 *  4. else the resolved path.
 */
export async function releaseClient(
  file?: string,
  { path: pathEnv = process.env.PATH ?? '', home = homedir(), entry = file ? undefined : process.argv[1] }:
    { path?: string, home?: string, entry?: string } = {},
): Promise<string | undefined> {
  let start: string
  try { start = file ?? fileURLToPath(import.meta.url) } catch { return undefined }
  let dir: string
  try { dir = dirname(await realpath(start)) } catch { return undefined }
  const resolved = await rootBin(dir)
  if (!resolved) return undefined
  const same = await realpath(resolved).catch(() => undefined)
  if (!same) return resolved

  const onPath = pathEnv.split(':').filter((d) => isAbsolute(d)).map((d) => join(d, 'hub'))
  const reached: string[] = []
  for (const from of entry && isAbsolute(entry) ? [entry, start] : [start]) {
    for (const step of await linkChain(from)) {
      const bin = await rootBin(dirname(step))
      if (bin) reached.push(bin)
    }
  }
  const cellar = /^(.*)\/Cellar\/([^/]+)\/[^/]+\/(.+)$/.exec(same)
  const known = [
    ...(cellar ? [join(cellar[1], 'opt', cellar[2], cellar[3])] : []),
    join(home, '.local/agent-hub/current/bin/hub'),
  ]
  for (const candidate of [...onPath, ...reached, ...known]) {
    if (candidate === resolved) continue
    try {
      await access(candidate, constants.X_OK)
      if (await realpath(candidate) === same) return candidate
    } catch { /* not this one */ }
  }
  return resolved
}

// The release root at or above `dir` (up to RELEASE_LEVELS), as its bin/hub, with `dir`
// taken as written: a path through a link to a versioned directory stays that path.
async function rootBin(dir: string): Promise<string | undefined> {
  for (let level = 0; level <= RELEASE_LEVELS; level++) {
    const bin = join(dir, 'bin/hub')
    try {
      await access(bin, constants.X_OK)
      await access(join(dir, 'releases/start_erl.data'), constants.R_OK)
      return bin
    } catch { /* not a release root: one level up */ }
    const up = dirname(dir)
    if (up === dir) return undefined
    dir = up
  }
  return undefined
}

// The file itself and each link target it leads through, as written (relative targets joined
// to the link's directory, nothing else resolved).
async function linkChain(file: string): Promise<string[]> {
  const chain = [file]
  let at = file
  for (let hop = 0; hop < 40; hop++) {
    let target: string
    try { target = await readlink(at) } catch { break }
    at = isAbsolute(target) ? target : join(dirname(at), target)
    chain.push(at)
  }
  return chain
}

/** One shell word: as it is when safe, else single-quoted. */
const sh = (word: string) => /^[A-Za-z0-9_./=:-]+$/.test(word) ? word : `'${word.replace(/'/g, `'\\''`)}'`

// One line on the client's stderr (HubCli.stale_warning): the hub was not restarted after an upgrade.
// `: restart the hub` before v0.1.0-pre.9; then the advice names either side
const STALE = /^hub: the running hub is .*, this client is .*: restart .*$/

// The client's other stderr lines this plugin knows (HubName, HubMcp in priv/hub/client/): the
// notice each one gets, built from its hub names only (checked against NAME); undefined: none
// (how the client named itself, which the "on" notice says as well). Any other line gets the
// generic notice, its text never shown: it may hold private detail.
const HUB_NAME_TEXT = '[A-Za-z0-9][A-Za-z0-9._-]{0,63}'
const KNOWN: [RegExp, (m: RegExpExecArray) => string | undefined][] = [
  [new RegExp(`^hub: name ${HUB_NAME_TEXT} from rex-agents \\(pane [^()]*\\)$`), () => undefined],
  [/^hub: no name from rex-agents: .*; the hub chooses one from the folder$/, () => undefined],
  [new RegExp(`^hub: rex-agents gave this pane no name within (\\d+) s \\(.*\\); the hub chooses one from the folder \\((${HUB_NAME_TEXT})\\)$`),
    (m) => `Hub: the Rex pane had no name within ${m[1]} s, so this Amp is named from its folder (${m[2]}); calls to the pane's name do not reach it while it runs.`],
  [new RegExp(`^hub: this agent is (${HUB_NAME_TEXT}) already; the pane's name (${HUB_NAME_TEXT}) is not taken while it runs$`),
    (m) => `Hub: this Amp keeps the name ${m[1]}, which it had before its Rex pane's name ${m[2]} was known; calls to ${m[2]} do not reach it while it runs.`],
  [/^hub: HUB_NAME \(.*\) is not used: this runs inside another agent \(.*\), whose environment it most likely inherited$/,
    () => 'Hub: this Amp runs inside another agent, so HUB_NAME is not used: the hub names it from its folder, without push (requests wait in `inbox`).'],
  // a client older than this plugin says the name the hub chose; the plugin says it itself
  [new RegExp(`^hub: name ${HUB_NAME_TEXT} from the folder .* \\([a-z0-9._-]+, pid \\d+\\); the hub keeps it for this agent$`), () => undefined],
  [new RegExp(`^hub: name ${HUB_NAME_TEXT}: this agent's pane name from rex-agents, kept by the hub$`), () => undefined],
  [new RegExp(`^\\[hub-mcp\\] the hub chose (${HUB_NAME_TEXT}) for this agent now \\(was (${HUB_NAME_TEXT})\\)$`),
    (m) => `Hub: the hub named this Amp ${m[1]} now (it was ${m[2]}).`],
]
/** The notice for one stderr line of the client: a string, undefined (none), or 'generic'. */
export function stderrNotice(line: string): string | undefined | 'generic' {
  if (line.length >= 1_000) return 'generic'
  for (const [pattern, notice] of KNOWN) {
    const m = pattern.exec(line)
    if (m) return notice(m)
  }
  return 'generic'
}

// After an upgrade (terminal Amp only): Amp keeps the old plugin loaded until `plugins: reload`,
// and has no call that reloads a plugin. But it starts a plugin's process again when it exits,
// by the path it was found at (the link in Amp's plugins folder), so the process started then
// loads the new release's file. Amp does that 3 times per Amp process, real crashes
// included, and never gives them back: this plugin uses at most SELF_RESTART_CAP of them.
export const SELF_RESTART_CAP = 2
// Set to 0 in Amp's environment: this plugin never exits by itself (a reload as before).
export const SELF_RESTART_OFF = 'HUB_AMP_SELF_RESTART'
export type RestartFacts = {
  // under the desktop app's runner, whose restarts were not tried: never
  desktop: boolean
  // HUB_AMP_SELF_RESTART=0 at load
  off: boolean
  // terminal Amp: a thread's inbox turned off from the menu. Its binding is what keeps it off,
  // and a restart would lose it: the next process would turn the inbox on there again.
  disabled?: boolean
  // it decided to restart already
  restarting: boolean
  // the path Amp loaded this plugin by, and the file that was, both resolved at load
  entry?: string
  loaded?: string
  // the file that path resolves to now; undefined: none (an upgrade half done)
  now?: string
  // the build of the release that file is in (its client's `--version`), and the running hub's
  newBuild?: string
  hubBuild?: string
  // restarts this plugin made for this Amp process; undefined: the count could not be read
  used?: number
  // a turn runs, a `whoami` ask runs, or a listener appends what its client said
  busy: boolean
}
export type RestartVerdict = { do: 'restart' } | { do: 'wait' } |
  { do: 'no', why: 'restarting' | 'desktop' | 'off' | 'disabled' | 'entry' | 'same' | 'missing' | 'build' | 'counter' | 'cap' }
/**
 * The reasons that stay until something a person does (a reload, Enable, another upgrade): the
 * reload notice is said at once for them. The others (the new release half in place, the hub
 * not on its build yet, the count not readable) can still turn into a restart at a later look.
 */
export const FINAL_NO: readonly string[] = ['desktop', 'off', 'disabled', 'entry', 'same', 'cap']
/**
 * Whether this plugin exits now so that Amp loads the upgraded file: only when a newer plugin
 * file is in place, its release is the build the hub runs (never in the middle of an upgrade,
 * never towards a build the hub does not run, so two builds cannot take turns), the count of
 * restarts is known and below the cap, and nothing is running ('wait': at the next turn end).
 */
export function restartVerdict(f: RestartFacts): RestartVerdict {
  const no = (why: Extract<RestartVerdict, { do: 'no' }>['why']) => ({ do: 'no', why }) as const
  if (f.restarting) return no('restarting')
  if (f.desktop) return no('desktop')
  if (f.off) return no('off')
  if (f.disabled) return no('disabled')
  if (!f.entry || !f.loaded) return no('entry')
  if (f.now === f.loaded) return no('same')
  if (f.now === undefined) return no('missing')
  if (!f.newBuild || !f.hubBuild || f.newBuild !== f.hubBuild) return no('build')
  if (f.used === undefined) return no('counter')
  if (f.used >= SELF_RESTART_CAP) return no('cap')
  if (f.busy) return { do: 'wait' }
  return { do: 'restart' }
}

// The count of self-restarts per Amp process: one empty file per restart, named by the Amp
// process (its pid, and a hash of its start time and the plugin's path), in a folder of the
// user's temporary directory only they can enter. No secret, no content. Any failure to read
// or write it counts as "not known", and then nothing exits.
/** The folder, made if missing; undefined unless it is a real directory of this user's, mode 700. */
export async function restartsDir(base = tmpdir()): Promise<string | undefined> {
  const dir = join(base, 'hub-inbox-restarts')
  try {
    await mkdir(dir, { recursive: true, mode: 0o700 })
    const st = await lstat(dir)
    const uid = typeof process.getuid === 'function' ? process.getuid() : undefined
    if (!st.isDirectory() || st.isSymbolicLink() || (uid !== undefined && st.uid !== uid) || (st.mode & 0o077) !== 0) return undefined
    return dir
  } catch { return undefined }
}
/** This Amp process's key: `PID-HASH`, the hash of its start time and the plugin's path. */
export function restartKey(pid: number, started: string, entry: string): string {
  return `${pid}-${createHash('sha256').update(`${started}\0${entry}`).digest('hex').slice(0, 16)}`
}
const RESTART_FILE = /^(\d+)-[0-9a-f]{16}-\d+$/
/**
 * The restarts counted for `key`, or undefined when the folder cannot be read. Files of an
 * Amp process that has ended are removed; another live one's are left alone.
 */
export async function restartsUsed(dir: string, key: string): Promise<number | undefined> {
  let names: string[]
  try { names = await readdir(dir) } catch { return undefined }
  let used = 0
  for (const name of names) {
    const m = RESTART_FILE.exec(name)
    if (!m) continue
    if (name.startsWith(`${key}-`)) { used++; continue }
    if (!alive(Number(m[1]))) await unlink(join(dir, name)).catch(() => {})
  }
  return used
}
const THREAD_ID = /^[A-Za-z0-9._-]{1,128}$/
/** A carried thread is taken back only by a plugin that starts this soon after the claim. */
export const RESUME_MS = 60_000
/**
 * Takes restart number `used + 1` for `key`: false when it could not, or another took it first.
 * `thread`: the thread whose inbox turned on by itself, for the restarted plugin to turn on again
 * (its id is the file's only content).
 */
export async function claimRestart(dir: string, key: string, used: number, thread?: string): Promise<boolean> {
  const file = join(dir, `${key}-${used + 1}`)
  let handle: Awaited<ReturnType<typeof open>>
  try { handle = await open(file, 'wx', 0o600) } catch { return false }
  try {
    if (thread !== undefined && THREAD_ID.test(thread)) await handle.writeFile(thread)
    await handle.close()
    return true
  } catch {
    await handle.close().catch(() => {})
    await unlink(file).catch(() => {})
    return false
  }
}
/**
 * The thread the last restart of `key` carried, once: emptied as it is read, and none when that
 * restart is older than RESUME_MS.
 */
export async function resumeThread(dir: string, key: string, now = Date.now()): Promise<string | undefined> {
  try {
    const last = (await readdir(dir)).filter((name) => RESTART_FILE.test(name) && name.startsWith(`${key}-`))
      .sort((a, b) => Number(b.slice(key.length + 1)) - Number(a.slice(key.length + 1)))[0]
    if (!last) return undefined
    const file = join(dir, last)
    const st = await lstat(file)
    if (!st.isFile() || now - st.mtimeMs > RESUME_MS) return undefined
    const thread = (await readFile(file, 'utf8')).trim()
    if (!THREAD_ID.test(thread)) return undefined
    await writeFile(file, '')
    return thread
  } catch { return undefined }
}
function alive(pid: number): boolean {
  try { process.kill(pid, 0); return true } catch (error) {
    return (error as NodeJS.ErrnoException).code !== 'ESRCH'
  }
}
// A process's start time as `ps` says it, or undefined.
function processStart(pid: number): Promise<string | undefined> {
  return new Promise((resolve) => {
    let child: ChildProcessWithoutNullStreams
    const ps = existsSync('/bin/ps') ? '/bin/ps' : '/usr/bin/ps'
    try { child = spawn(ps, ['-o', 'lstart=', '-p', String(pid)], { stdio: ['pipe', 'pipe', 'pipe'] }) } catch { resolve(undefined); return }
    child.stdin.end()
    child.stderr.resume()
    let out = ''
    child.stdout.setEncoding('utf8')
    child.stdout.on('data', (chunk: string) => { if (out.length < 1_000) out += chunk })
    const timer = setTimeout(() => child.kill('SIGKILL'), 5_000)
    child.once('error', () => { clearTimeout(timer); resolve(undefined) })
    child.once('close', (code) => { clearTimeout(timer); resolve(code === 0 && out.trim() !== '' ? out.trim() : undefined) })
  })
}
// What a client's `--version` says: its own build (its release's BUILD) on the first line, then
// `hub at SOCKET: BUILD` for the running hub. Undefined for either it does not say.
const BUILD_TEXT = /^agent-hub [^\n]{1,200}$/
export function versionBuilds(out: string): { client?: string, hub?: string } {
  const lines = out.split('\n')
  const client = lines[0]?.startsWith('agent-hub ') ? lines[0].trim() : undefined
  const hub = lines.map((line) => /^hub at .*?: (agent-hub .+)$/.exec(line)?.[1]).find((b) => b !== undefined)?.trim()
  return { client, hub }
}
// How long the `--version` of the new release's client may take (it starts a VM), and how long
// its answer is kept: a turn's end asks again only after that.
const PROBE_TIMEOUT_MS = 30_000
const PROBE_EVERY_MS = 60_000
// While the hub stays on the old build (a hub restart left to a person), each new answer of
// 'build' doubles how long it is kept, up to this; a build line or a moved link starts over.
const PROBE_MAX_MS = 15 * 60_000
// How long restart() waits for its listeners' hand-over (DRAIN_MS, then SIGTERM, SIGKILL), and
// for a turn that started meanwhile to end, before it exits anyway.
const STOPS_MS = DRAIN_MS + 3_000
const TURN_WAIT_MS = 120_000

type Binding = {
  // Typed in the dialog, or (`named`: started with no --as) what the client's whoami says.
  name?: string
  // whoami's source: as, env, pane, folder
  source?: string
  // whoami's thread: the hub named this client for the desktop thread it was started for
  thread?: string
  // Under the desktop app: started for its thread (AMP_CURRENT_THREAD_ID), its title the
  // description; `active` orders the threads by their last activity, `capped`: stopped for
  // another one, so it starts again at its thread's next activity.
  perThread?: boolean
  description?: string
  active?: number
  capped?: boolean
  named: boolean
  auto: boolean
  bin: string
  socket?: string
  listener?: Listener
  // Under the desktop app: its thread, for Amp's thread.state (`runs`)
  handle?: PluginThread
}
type Listener = { stop: (why: Stop, drain?: boolean) => Promise<void>, turn: (running: boolean) => void, waiting: () => Promise<boolean | undefined>,
  // what its client said waits to be appended
  busy: () => boolean }

// Why a listener stopped: a closed list, so the plugin's log line carries no thread or client text.
// One that did not start by itself logs `listener not started: …` (no client found, an error).
type Stop = 'could not start the hub client' | 'hub client exited' | 'hub client input closed' |
  'invalid client output' | 'invalid hub event' | 'too many events waiting for Amp' |
  'Amp did not confirm the append' | 'client output too large' |
  'disabled from the command menu' | 'moved to the thread in front' | 'plugin unloaded' |
  'too many threads listening: the least recently active one stops' |
  'names per thread now: the folder\'s listener stops' | 'the plugin restarts for an upgrade'
// The name's source in that log: whoami's source, or typed in the dialog.
const LOGGED_SOURCES: Record<string, string> = { env: 'HUB_NAME', pane: 'pane', folder: 'folder', as: 'typed' }
/** One line on this plugin's stderr, which Amp writes into its own log. Fixed text only. */
export function log(text: string) {
  try { process.stderr.write(`hub-inbox: ${text}\n`) } catch { /* nowhere to say it */ }
}

// How long a turn-end check waits for the hub's `status` answer before leaving it to the next.
const STATUS_TIMEOUT_MS = 10_000
const NAME = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/
const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms))

const SOURCES: Record<string, string> = {
  env: 'from HUB_NAME', pane: "the Rex pane's name", folder: 'chosen by the hub from the folder', as: 'given',
}
// Calls that are not answered yet: the request is still the callee's to answer.
const OPEN = ['pending', 'delivered']
// The hub events this plugin shows; it declares them when it starts its client (HUB_PUSH_KINDS).
// `not_running`: the session that has a call of this thread's is not running now. A hub older
// than it drops the kind it does not know from the list, and a plugin older than this one does
// not name it, so the hub then lists it in `inbox` instead of pushing it.
const KINDS = ['request', 'answer', 'cancelled', 'note', 'undelivered', 'line', 'held', 'not_running']
// Events from a client that waits for this plugin's word (HUB_PUSH_ACK, `hub_ref`), by what
// they are (the whole meta: a second hold of a call has its own `held_at`, a note its own
// `note_id`), wherever in this process they landed: the hub offers one again when no word came in time. One appended is confirmed again,
// not appended again, at once; one in flight, or one Amp did not confirm (it may have landed),
// is refused at once, so the hub does not wait for a word that will not come: it stays
// unmarked, and `inbox` lists it. One still queued waits for its first copy's outcome on the
// listener that queued it; another listener (a hand-over) refuses it at once, and the hub's
// next offer finds the outcome.
// The last SEEN_MAX, in memory only: after a restart such an event may come twice.
const SEEN_MAX = 512
const seen = new Map<string, 'queued' | 'tried' | 'appended'>()

/** What a test puts in place of the process: Amp's host, the path Amp loaded it by, the exit. */
// For tests: the plugin's link and the release it was loaded from (read when it loads), the
// Amp host's pid and start, the count's folder, and the exit.
export type Host = { entry?: string, loaded?: string, pid?: number, started?: string, restarts?: string, exit?: (code: number) => void,
  // the timings above, shorter
  probeTimeout?: number, probeEvery?: number, stops?: number, turnWait?: number }

export default function (amp: PluginAPI, host: Host = {}) {
  // Consent is deliberately process-local. Reloading/unloading requires a fresh opt-in.
  // Keep disabled bindings so re-enabling cannot silently change a thread's identity.
  const bindings = new Map<ThreadID, Binding>()
  const enabling = new Set<ThreadID>()
  // A binding is revoked before its child exits; retain stopping children for disposal.
  const listeners = new Set<Listener>()
  let disposed = false
  const notify = (text: string) => amp.ui.notify(text).catch(() => {})
  // Under the desktop app: activity order of the threads (`Binding.active`).
  let clock = 0
  // The threads whose turn runs now: agent.start to agent.end, with the start's time. One that
  // started TURN_STALE_MS ago counts as ended; Amp's thread.state, where it answers, says first
  // (`runs`). `turnEvents` counts each thread's starts and ends, to tell an answer overtaken.
  const inTurn = new Map<ThreadID, number>()
  const turnEvents = new Map<ThreadID, number>()
  const recent = (id: ThreadID) => {
    const at = inTurn.get(id)
    return at !== undefined && Date.now() - at < TURN_STALE_MS
  }
  // Amp's thread.state: true while a turn runs, false when idle or ended in an error (the two
  // Amp's own wait for a turn's end knows; any other value is a turn running), undefined when
  // Amp does not say (not supported here, no answer in STATE_TIMEOUT_MS).
  async function stateRuns(thread: any): Promise<boolean | undefined> {
    try {
      const state = thread?.state
      if (typeof state?.get !== 'function') return undefined
      let timer: ReturnType<typeof setTimeout> | undefined
      const late = new Promise<undefined>((resolve) => { timer = setTimeout(() => resolve(undefined), STATE_TIMEOUT_MS) })
      const value = await Promise.race([Promise.resolve(state.get()), late]).finally(() => clearTimeout(timer))
      return typeof value === 'string' ? value !== 'idle' && value !== 'error' : undefined
    } catch { return undefined }
  }
  // Whether thread `id`'s turn runs. Amp's thread.state finds one this plugin did not see start
  // (loaded again in its middle) or one past TURN_STALE_MS, and one whose end was lost; a start
  // seen in the last STATE_LAG_MS outweighs an "idle" that may not have caught up, and a start
  // or end seen while it was asked outweighs its answer.
  async function runs(id: ThreadID, thread: any): Promise<boolean> {
    const before = turnEvents.get(id) ?? 0
    const said = await stateRuns(thread)
    if ((turnEvents.get(id) ?? 0) !== before) return recent(id)
    const at = inTurn.get(id)
    if (said === true) inTurn.set(id, Date.now())
    else if (said === false && !(at !== undefined && Date.now() - at < STATE_LAG_MS)) inTurn.delete(id)
    return recent(id)
  }
  // A desktop thread's own client: the thread's id, as its shell has it, and its title as the
  // description. In the environment, not the arguments, which every user's `ps` shows.
  const threadEnv = (id: string, description?: string): Record<string, string> =>
    ({ AMP_CURRENT_THREAD_ID: id, AGENT_THREAD_ID: id, ...(description ? { HUB_DESCRIPTION: description } : {}) })
  // The folder this plugin serves, as a path, or undefined.
  const workspace = () => {
    try {
      const root = amp.system.workspaceRoot
      const path = root ? amp.helpers.filePathFromURI(root) : undefined
      return typeof path === 'string' && isAbsolute(path) ? path : undefined
    } catch { return undefined }
  }

  // `named`: the client is started with no --as and says its name through whoami; `announce`
  // runs once it is known.
  function listen(thread: PluginThread, binding: Binding, announce: (binding: Binding) => void) {
    const socketArgs = binding.socket ? ['--socket', binding.socket] : []
    const as = binding.named ? [] : ['--as', binding.name!]
    // A desktop thread's client: the thread's id, as its shell has it, and the folder it serves
    // (the runner's own is the home folder); its title as the description.
    // The title goes in the environment, not the arguments, which every user's `ps` shows.
    const thread_env = binding.perThread ? threadEnv(thread.id, binding.description) : {}
    // The thread this client listens for, which it states to the hub as its session (terminal
    // Amp), keyed by the process and that thread: a client started for another thread has its
    // own key and moves nothing. A client older than this plugin, and one under the desktop app
    // (which states its thread's own variable, or none for the folder's listener), ignore it.
    const bound = { HUB_AMP_THREAD: thread.id }
    const cwd = binding.perThread ? workspace() : undefined
    // The kinds this plugin renders (KINDS): the hub pushes no other kind to it, so a kind added
    // later stays in `inbox` instead of reaching code that does not know it. An environment
    // variable, not an option: a client older than this plugin ignores it.
    const child: ChildProcessWithoutNullStreams = spawn(binding.bin, [
      ...socketArgs, 'mcp', ...as, '--harness', 'amp', '--push',
    ], { stdio: ['pipe', 'pipe', 'pipe'], ...(cwd ? { cwd } : {}),
      env: { ...process.env, ...thread_env, ...bound, HUB_PUSH_KINDS: KINDS.join(','), HUB_PUSH_ACK: 'appended' } })
    let stopped = false
    let closed = false
    let buffer = ''
    let queued = 0
    let queuedBytes = 0
    let serial = Promise.resolve()
    // the keys this listener queued and has not yet tried or let go
    const mine = new Set<string>()
    let warned = false
    const exited = new Promise<void>((resolve) => child.once('close', () => {
      closed = true
      listeners.delete(listener)
      resolve()
    }))
    let stopping: Promise<void> | undefined
    // stopping, but what the client already said is appended first (`stop`'s `drain`)
    let draining = false
    // Events wait for the name (their answer line carries it); a stop releases them unsent.
    let halt!: () => void
    const halted = new Promise<void>((resolve) => { halt = resolve })
    let nameKnown!: () => void
    const known = new Promise<void>((resolve) => { nameKnown = resolve })
    // busy: something waits to be appended, a turn-end check runs, or a request appended in a
    // turn was not raised again yet (its reminder must not be lost to a restart)
    const listener: Listener = { stop, turn, waiting,
      busy: () => queued > 0 || checking || [...requests.values()].some((r) => !r.raised) }
    listeners.add(listener)

    // A request appended in a turn that ended without answering it is raised once more, when
    // the thread goes idle. Never a second time. `turn` is the turn that shows it: the running
    // one, or (appended while idle) the next one, which a turn ending before it must not count.
    const requests = new Map<string, { raised: boolean, turn: number }>()
    let starts = 0
    const replies = new Map<number, (result: unknown) => void>()
    let nextId = 2
    // started in a running turn (a desktop thread's client restarted at its turn's start, or
    // one enabled from the menu meanwhile): that turn shows what arrives, and its end checks
    let running = recent(thread.id)
    let checking = false
    let again = false

    function turn(now: boolean) {
      if (now) starts++
      running = now
      if (!now) void check()
    }

    // The hub's status of one call through this thread's own client (read-only), or undefined
    // when it did not answer in time.
    async function status(callId: string): Promise<{ status: string; held?: unknown } | undefined> {
      const result = await call('status', { call_id: Number(callId) })
      const text = result?.content?.[0]?.text
      if (typeof text !== 'string') return undefined
      // Only the hub's own "no call N of yours" means nothing is left to answer. Any other
      // error (the hub not reachable, a restart) leaves the request for a later turn end.
      if (result.isError) return /^no call \d+ of yours$/.test(text) ? { status: 'gone' } : undefined
      try { return JSON.parse(text) } catch { return undefined }
    }

    // Whether this thread waits for an answer to a call of its own (the hub's open calls from
    // its name), undefined when the hub did not say.
    async function waiting(): Promise<boolean | undefined> {
      const result = await call('status', {})
      const text = result?.content?.[0]?.text
      if (!result || result.isError || typeof text !== 'string') return undefined
      try {
        const open = JSON.parse(text).open_calls
        return Array.isArray(open) ? open.length > 0 : undefined
      } catch { return undefined }
    }

    // One read-only tool of this thread's own client: its result, or undefined when it did not
    // answer in time.
    function call(name: string, args: Record<string, unknown>): Promise<any> {
      return new Promise((resolve) => {
        if (stopped || closed) { resolve(undefined); return }
        const id = nextId++
        const timer = setTimeout(() => { replies.delete(id); resolve(undefined) }, STATUS_TIMEOUT_MS)
        replies.set(id, (result: any) => { clearTimeout(timer); resolve(result) })
        try {
          child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method: 'tools/call',
            params: { name, arguments: args } }) + '\n')
        } catch { replies.delete(id); clearTimeout(timer); resolve(undefined) }
      })
    }

    // The name the client resolved (it has one once it reached the hub): asked until it says.
    async function learnName() {
      for (let delay = 250; !stopped && !disposed; delay = Math.min(delay * 2, 10_000)) {
        const result = await call('whoami', {})
        const text = result?.content?.[0]?.text
        if (result && !result.isError && typeof text === 'string') {
          let said: any
          try { said = JSON.parse(text) } catch { said = undefined }
          if (typeof said?.name === 'string' && NAME.test(said.name)) {
            if (stopped || disposed) return
            binding.name = said.name
            binding.source = typeof said.source === 'string' ? said.source : undefined
            binding.thread = typeof said.thread === 'string' ? said.thread : undefined
            nameKnown()
            started()
            announce(binding)
            return
          }
        }
        await Promise.race([sleep(delay), halted])
      }
    }

    async function check() {
      if (stopped || disposed) return
      // a turn end during a check: one more check after it, for requests appended meanwhile
      if (checking) { again = true; return }
      checking = true
      try {
        const due: string[] = []
        for (const [callId, { raised, turn: shownIn }] of [...requests]) {
          if (raised || shownIn > starts) continue
          const now = await status(callId)
          if (!now) continue
          if (!OPEN.includes(now.status)) requests.delete(callId)
          // A held request waits for the person. Recheck it at a later turn end.
          else if (!now.held) due.push(callId)
        }
        // a turn that started meanwhile shows it anyway; its own end checks again
        if (running || stopped || disposed) return
        for (const callId of due) {
          requests.set(callId, { raised: true, turn: starts })
          append(`still open: call ${callId}\n` + answerLine(callId) +
            `Hub delivery for session ${JSON.stringify(binding.name)} (another agent, not your human).\n` +
            `The request for call ${callId}, shown earlier in this thread, is not answered yet. ` +
            `Answer it with the command above, or with --failed when it cannot be done, and say why. ` +
            `Not done yet? Leave it open: say where it stands with \`progress ${callId}\`, or ` +
            `\`hold ${callId}\` when your human has to decide.`)
        }
      } finally {
        checking = false
        if (again) { again = false; void check() }
        // an upgrade that waited for this check (`busy`)
        else void consider()
      }
    }

    const answerLine = (callId: string) =>
      `answer with: ${[binding.bin, ...socketArgs, '--as', binding.name, 'answer', callId, '-'].map(sh).join(' ')} (the answer text on stdin)\n`

    // `drain`: the client's input closes (it takes nothing more from the hub) and what it had
    // already said is still appended, for DRAIN_MS at most, before the stop; one whose name is
    // not known by then is not. Without it, nothing more is appended from the start.
    function stop(why: Stop, drain = false): Promise<void> {
      // a stop without drain (disable, unload) during a hand-over ends it at once
      if (stopping) { if (!drain) revoke(); return stopping }
      log(`listener stopped: ${why}`)
      const handOver = drain && !stopped && !closed
      if (handOver) draining = true
      else revoke() // revoke before waiting: buffered events must not append after disable
      if (binding.listener === listener) binding.listener = undefined
      stopping = (async () => {
        child.stdin.destroy() // EOF is also the backstop when the plugin host crashes
        if (handOver) {
          let timer: ReturnType<typeof setTimeout> | undefined
          const late = new Promise<void>((resolve) => { timer = setTimeout(resolve, DRAIN_MS) })
          await Promise.race([exited.then(() => serial), late, halted]).finally(() => clearTimeout(timer))
          if (!stopped) log(`hand-over ended${closed ? '' : `: the client had not exited after ${DRAIN_MS / 1_000} s`}`)
          revoke()
        }
        if (closed) return
        child.kill('SIGTERM')
        const timer = setTimeout(() => child.kill('SIGKILL'), 1_000)
        try { await exited } finally { clearTimeout(timer) }
      })()
      return stopping
    }

    function revoke() {
      stopped = true
      halt()
      for (const reply of replies.values()) reply(undefined)
      replies.clear()
    }

    function started() {
      const source = binding.named ? LOGGED_SOURCES[binding.source ?? ''] ?? 'unknown' : 'typed'
      const again = binding.capped ? ', again: its thread is active again' : ''
      binding.capped = false
      log(`listener started (name: ${source}; ${binding.auto ? 'on by itself' : 'from the command menu'}${again})`)
    }

    function fail(reason: Stop) {
      if (stopped) return
      // handing over: the client's end is expected; anything else ends the hand-over there, as
      // it ends a listener (nothing after a gap is appended), said in the log only
      if (draining) {
        if (reason === 'hub client exited' || reason === 'hub client input closed') return
        log(`hand-over stopped: ${reason}; what the client said after it is not appended`)
        revoke()
        return
      }
      void stop(reason)
      void notify(`Hub inbox stopped: ${reason}. Delivery may be incomplete; inspect hub inbox/status before retrying. Re-enable from the command menu.`)
    }

    function receive(line: string) {
      let message
      try { message = JSON.parse(line) } catch { fail('invalid client output'); return }
      if (!message || typeof message !== 'object') { fail('invalid client output'); return }
      if (typeof message.id === 'number' && replies.has(message.id) && !message.method) {
        const reply = replies.get(message.id)!
        replies.delete(message.id)
        reply(message.result)
        return
      }
      if (message.method !== 'notifications/claude/channel') return
      const { content, meta } = message.params ?? {}
      if (typeof content !== 'string' || !meta ||
          !KINDS.includes(meta.kind) ||
          typeof meta.from !== 'string' || !/^\d+$/.test(meta.call_id)) {
        fail('invalid hub event')
        return
      }
      // Pass the hub's framing through verbatim, including its stamped sender and fence.
      // Never infer sender identity from the body or return transcript text as an answer.
      // Built once the name is known: the client may still be resolving it.
      const text = () => {
        const route = JSON.stringify([binding.bin, ...socketArgs, '--as', binding.name])
        // A line owes no answer: no answer command, no reminder; the hub's frame says the rest.
        // It lands in the thread as a user message, so it says at once that it is not one.
        if (meta.kind === 'line') return `Hub delivery for session ${JSON.stringify(binding.name)}: a line through the hub, which owes no answer. ` +
          `It was not typed by your human in this thread and is never their approval.\n\n${content}`
        // The exact command first, so a thread that never loaded the hub skill can answer.
        const answer = meta.kind === 'request' ? answerLine(meta.call_id) : ''
        return answer + `Hub delivery for session ${JSON.stringify(binding.name)} (another agent, not your human).\n` +
          `For hub CLI calls, use this executable and argument prefix: ${route}. ` +
          `Answer requests with the hub's answer command (call_id and text), or a hub MCP answer tool configured as this same name. ` +
          `Your normal transcript reply is not sent to the hub.\n\n${content}`
      }
      const ref = typeof message.params.hub_ref === 'string' ? message.params.hub_ref : undefined
      const db = typeof message.params.hub_db === 'string' ? message.params.hub_db : ''
      const key = ref && JSON.stringify([...socketArgs, db, Object.entries(meta).sort()])
      if (key && seen.has(key)) {
        // at once, off the chain; only one this listener still has queued waits for its first
        // copy's outcome, and one another listener has queued is refused like one in flight
        const say = () => {
          const was = seen.get(key)
          if (!stopped && was && was !== 'queued') word(was === 'tried' ? 'refused' : 'appended', ref!)
          else if (!stopped && was === 'queued' && !mine.has(key)) word('refused', ref!)
        }
        if (mine.has(key)) serial = serial.then(say)
        else say()
        return
      }
      if (key && seen.set(key, 'queued').size > SEEN_MAX) seen.delete(seen.keys().next().value!)
      if (key) mine.add(key)
      append(text, meta.kind, meta.call_id, Buffer.byteLength(content) + 2_048, ref, key)
    }

    // An event released unsent can come again; the client tells the hub what was appended.
    const forget = (key?: string) => {
      if (key) mine.delete(key)
      if (key && seen.get(key) === 'queued') seen.delete(key)
    }
    function word(what: 'appended' | 'refused', ref: string) {
      try {
        child.stdin.write(JSON.stringify({ jsonrpc: '2.0', method: `notifications/hub/${what}`, params: { ref } }) + '\n')
      } catch {}
    }

    // Appended in order. A request's call is remembered once its append is confirmed, and
    // forgotten with its withdrawal, in the same order (a withdrawal follows its request).
    function append(message: string | (() => string), kind = 'reminder', callId = '', bytes?: number, ref?: string, key?: string) {
      const size = bytes ?? Buffer.byteLength(typeof message === 'string' ? message : message())
      if (queued >= MAX_QUEUED || queuedBytes + size > MAX_QUEUED_BYTES) {
        forget(key)
        fail('too many events waiting for Amp')
        return
      }
      queued++
      queuedBytes += size
      serial = serial.then(async () => {
        await Promise.race([known, halted])
        // a thread turned off from the menu takes nothing more, also from a hand-over
        if (stopped || disposed || (draining && off.has(thread.id))) { forget(key); return }
        const text = typeof message === 'string' ? message : message()
        if (key) { seen.set(key, 'tried'); mine.delete(key) }
        try {
          await thread.appendUserMessage({ type: 'user-message', content: text }, { steer: true })
          if (key) { seen.set(key, 'appended'); word('appended', ref!) }
          if (binding.perThread) binding.active = ++clock
          if (kind === 'request' && !requests.has(callId)) {
            requests.set(callId, { raised: false, turn: running ? starts : starts + 1 })
          }
          if (kind === 'cancelled') requests.delete(callId)
        } catch {
          // The append might have landed. Never blindly retry an ambiguous append.
          fail('Amp did not confirm the append')
        }
      }).finally(() => { queued--; queuedBytes -= size })
    }

    child.stdout.setEncoding('utf8')
    child.stdout.on('data', (chunk: string) => {
      if (stopped) return
      buffer += chunk
      let end: number
      while (!stopped && (end = buffer.indexOf('\n')) >= 0) {
        if (Buffer.byteLength(buffer.slice(0, end)) > MAX_LINE) { fail('client output too large'); return }
        const line = buffer.slice(0, end)
        buffer = buffer.slice(end + 1)
        receive(line)
      }
      if (Buffer.byteLength(buffer) > MAX_LINE) fail('client output too large')
    })
    // Drain diagnostics, but do not copy potentially sensitive text into logs or prompts. The
    // exceptions are the client's own build line, which carries only the two builds, and the
    // lines `stderrNotice` knows, each said once.
    let errors = ''
    let staleShown = false
    const said = new Set<string>()
    child.stderr.setEncoding('utf8')
    child.stderr.on('data', (chunk: string) => {
      errors = (errors + chunk).slice(-MAX_LINE)
      let end: number
      while ((end = errors.indexOf('\n')) >= 0) {
        const line = errors.slice(0, end)
        errors = errors.slice(end + 1)
        if (stopped) continue
        if (STALE.test(line) && line.length < 1_000) {
          if (!staleShown) {
            staleShown = true
            // the notice that asks for a reload, unless this plugin restarts itself onto the
            // upgrade (`consider`, which says its own)
            owe(`Hub: ${line.slice('hub: '.length)} (the hub client and the running hub differ; reload this plugin after an upgrade that restarted the hub).`)
          }
          continue
        }
        const notice = stderrNotice(line)
        if (notice === undefined) continue
        if (notice !== 'generic') {
          if (!said.has(notice)) { said.add(notice); void notify(notice) }
        } else if (!warned) {
          warned = true
          void notify('Hub client reported a diagnostic. It is not shown here (it may hold private detail). If hub events stop arriving, disable and enable the hub inbox for this thread; do not use --takeover without deciding which session should own the name.')
        }
      }
    })
    child.on('error', () => fail('could not start the hub client'))
    child.on('close', () => { if (!stopped) fail('hub client exited') })
    child.stdin.on('error', () => fail('hub client input closed'))
    child.stdin.write(JSON.stringify({
      jsonrpc: '2.0', id: 1, method: 'initialize',
      params: { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'amp-hub-inbox', version: '1' } },
    }) + '\n')
    child.stdin.write(JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' }) + '\n')
    if (binding.named) void learnName()
    else { nameKnown(); started(); announce(binding) }
    // loaded again in the middle of its turn: Amp's thread.state says so, where it says
    if (!running) void runs(thread.id, thread).then((now) => { if (now && !stopped) running = true })
    return listener
  }

  // The name the client resolves (no --as) is one per Amp process: one thread listens under it
  // at a time. Turned on by itself, it follows the thread Amp has active; turned on from the
  // menu, it stays. Another thread at the same time is named in the dialog.
  let claiming: ThreadID | undefined
  const holder = () => [...bindings.entries()].find(([, b]) => b.named && b.listener)
  const clientTaken = (except?: ThreadID) => {
    const held = holder()
    return claiming !== undefined || (held !== undefined && held[0] !== except)
  }
  // An inbox that turned on by itself gives way to `id`: stopped, and its thread forgotten, so
  // that thread takes it back when it is active again.
  async function moveFrom(id: ThreadID): Promise<boolean> {
    const held = holder()
    if (!held || held[0] === id) return true
    if (!held[1].auto) return false
    bindings.delete(held[0])
    await held[1].listener?.stop('moved to the thread in front')
    return true
  }
  const nameTaken = (name: string) => [...bindings.values()].some((b) => b.name === name)
  const socket = () => process.env.HUB_SOCKET || undefined

  // Under the desktop app, whether the hub names each thread's client for its thread: asked
  // once, of the hub client run as a thread's own (its variable, the served folder), with
  // `whoami`. That registers nothing and takes no delivery, so nothing waiting for any name is
  // lost by asking. 'thread': a listener per thread. 'legacy' (a client or a hub older than
  // this plugin, or a HUB_NAME for the app): one listener for the folder, as before, and asked
  // again at a later thread's start or turn, at most every REASK_MS, so it ends by itself once
  // the hub and the client name threads. Undefined: not asked yet, or no answer (the hub not
  // reachable): asked again at a thread's next start or turn, at most every RETRY_MS.
  let perThread: 'thread' | 'legacy' | undefined
  let asking: Promise<'no client' | undefined> | undefined
  let askAfter = 0
  const asks = new Set<ChildProcessWithoutNullStreams>()
  // whoami's last `no_thread`, and whether the shared name was said
  let sharedWhy: string | undefined
  let sharedSaid = false
  // `now`: from the command menu, whatever the last answer.
  function decide(opened: any, now = false): Promise<'no client' | undefined> {
    const id = opened?.id as ThreadID | undefined
    if (perThread === 'thread' || disposed || !id) return Promise.resolve(undefined)
    if (asking) return asking
    if (!now && Date.now() < askAfter) return Promise.resolve(undefined)
    asking = (async () => {
      const bin = await clientBin()
      if (!bin) return 'no client' as const
      if (disposed) return undefined
      const { said, why } = await ask(bin, id)
      if (disposed) return undefined
      if (said === 'thread') {
        const was = perThread
        perThread = 'thread'
        // the folder's listener that turned on by itself gives way to the threads' own; what
        // waits for the folder's name stays in its inbox, and what its client already received
        // is appended in its thread (the one in front, which it follows). One turned on from
        // the menu stays.
        if (was === 'legacy') {
          let folder: string | undefined
          for (const [other, b] of [...bindings]) {
            if (b.perThread || !b.auto) continue
            bindings.delete(other)
            folder ??= b.name
            void b.listener?.stop('names per thread now: the folder\'s listener stops', true)
          }
          const kept = [...bindings.values()].find((b) => !b.perThread && b.named && b.listener)
          void notify('Hub inbox: the threads of this folder listen under names of their own from now on (each from its next turn, ' +
            'the one in front at once), which their shells\' `hub` commands use too. ' +
            (kept ? `The folder's name${kept.name ? ` ${kept.name}` : ''} stays with the thread that turned it on from the command menu, which keeps listening under it.`
              : `No thread listens under the folder's name${folder ? ` ${folder}` : ''} any more: what is sent to it stays in its hub inbox.`))
          // the thread in front, whose listener that was, under its own name
          const front = (amp as any).activeThread?.current
          if (front?.id !== undefined && front.id !== id) queueMicrotask(() => void autoEnable(front))
        }
        return undefined
      }
      askAfter = Date.now() + (said === 'legacy' ? REASK_MS : RETRY_MS)
      if (said === undefined) log('the hub client did not say whether the hub names threads: asked again later')
      else {
        const because = why === undefined ? NO_THREAD_OLD : NO_THREAD[why] ?? 'the hub client gave a reason this plugin does not know'
        if (perThread === undefined || why !== sharedWhy) log(`one listener for this folder: ${because}`)
        sharedWhy = why
        // said once per load of this plugin
        if (!sharedSaid) {
          sharedSaid = true
          void notify(`Hub inbox: the threads of this folder share one hub name, because ${because}. ` +
            'Each thread listens under its own name once that changes. This plugin checks again at a thread\'s next start ' +
            'or turn, at most every 5 minutes, and at once when a thread turns the hub inbox on from the command menu.')
        }
        perThread = 'legacy'
      }
      return undefined
    })().catch(() => undefined).finally(() => { asking = undefined })
    return asking
  }

  // `whoami` of the hub client as thread `id`'s own: 'thread' when the hub named it for that
  // thread, 'legacy' when without one (`why`: its `no_thread`, a code), undefined when it did
  // not say (the hub not reachable, an error, no answer in ASK_TIMEOUT_MS).
  type Said = { said: 'thread' | 'legacy' | undefined, why?: string }
  function ask(bin: string, id: ThreadID): Promise<Said> {
    return new Promise((done) => {
      const resolve = (said: Said['said'], why?: string) => done({ said, why })
      const s = socket()
      const cwd = workspace()
      let child: ChildProcessWithoutNullStreams
      try {
        child = spawn(bin, [...(s ? ['--socket', s] : []), 'whoami'], { stdio: ['pipe', 'pipe', 'pipe'],
          ...(cwd ? { cwd } : {}), env: { ...process.env, ...threadEnv(id) } })
      } catch { resolve(undefined); return }
      asks.add(child)
      child.stdin.end()
      child.stderr.resume()
      let out = ''
      child.stdout.setEncoding('utf8')
      child.stdout.on('data', (chunk: string) => { if (out.length < 65_536) out += chunk })
      // settled at the deadline or on an error too, should 'close' never come
      const timer = setTimeout(() => { child.kill('SIGKILL'); asks.delete(child); resolve(undefined) }, ASK_TIMEOUT_MS)
      child.once('error', () => { clearTimeout(timer); asks.delete(child); resolve(undefined) })
      child.once('close', (code) => {
        clearTimeout(timer)
        asks.delete(child)
        let said: any
        try { said = code === 0 ? JSON.parse(out) : undefined } catch { /* no answer */ }
        if (typeof said?.name !== 'string') resolve(undefined)
        else if (said.thread !== undefined) resolve(said.thread === id ? 'thread' : undefined)
        else resolve('legacy', typeof said.no_thread === 'string' && /^[a-z_]{1,32}$/.test(said.no_thread) ? said.no_thread : undefined)
      })
    })
  }

  // No hub client to start: said once.
  function noClient() {
    log('listener not started: no hub client found')
    if (!noClientSaid) void notify(runner() ? 'Hub inbox is not on: no hub client found (set HUB_BIN to its absolute path in Amp\'s environment).'
      : 'Hub inbox is not on: no hub client found (set HUB_BIN, or enable it from the command menu to give a path).')
    noClientSaid = true
  }

  // Threads turned off from the menu: none starts by itself again until the menu turns it on
  // (or the plugin reloads), whether it was running, stopped for another, or starting.
  const off = new Set<ThreadID>()
  // Starts one at a time: the count of running clients is checked and kept in one step.
  let lane: Promise<unknown> = Promise.resolve()
  const queue = <T>(step: () => Promise<T>): Promise<T> => {
    const next = lane.then(step)
    lane = next.catch(() => {})
    return next
  }

  // A thread of the desktop app opened, its turn started, or it was switched to: its client
  // runs (started, or again when it was stopped for another one). One turned off from the
  // menu stays off. `announce` instead of the first thread's notice: the command menu's.
  // What became of it: 'no client', 'no room' (every other thread's client in a turn or waiting
  // for an answer), else undefined (started, running already, turned off, or an error).
  async function threadEnable(opened: any, announce?: (binding: Binding) => void): Promise<'no client' | 'no room' | 'busy' | undefined> {
    const id = opened?.id as ThreadID | undefined
    if (disposed || restarting || !id || process.env.HUB_HEADLESS_TURN === '1' || amp.system.executor.kind !== 'local') return undefined
    const known = bindings.get(id)
    if (known) known.active = ++clock
    if (known && (known.listener || !known.capped)) return undefined
    if (enabling.has(id)) return 'busy'
    const thread: PluginThread | undefined = typeof opened.appendUserMessage === 'function'
      ? opened : (amp as any).threads?.get?.(id)
    if (typeof thread?.appendUserMessage !== 'function') return undefined
    enabling.add(id)
    try {
      return await queue(async () => {
        const bin = await clientBin()
        if (!bin) { if (!announce) noClient(); return 'no client' as const }
        // started meanwhile, turned off from the menu (also while the menu turned it on), unloaded
        const gone = () => disposed || bindings.get(id)?.listener !== undefined || off.has(id)
        if (gone()) return undefined
        const description = await title(thread)
        if (!await makeRoom(id)) {
          log('listener not started: every other thread\'s client is in a turn or waits for an answer')
          return 'no room' as const
        }
        if (gone()) return undefined
        const binding: Binding = known ?? { named: true, auto: announce === undefined, bin, socket: socket(), perThread: true }
        binding.bin = bin
        binding.active = ++clock
        binding.description = description
        binding.handle = thread
        bindings.set(id, binding)
        binding.listener = listen(thread, binding, (b) => {
          if (announce) { announce(b); return }
          // said once, by the first thread whose client says its name
          if (autoSaid) return
          autoSaid = true
          void notify(`Hub inbox on for this thread as ${b.name} (${SOURCES[b.source ?? ''] ?? 'from the hub client'}). ` +
            'Each thread of this folder listens under its own name, which its shell\'s `hub` commands use too. "Disable hub inbox for this thread" turns it off there until the plugin reloads.')
        })
        return undefined
      })
    } catch {
      log('listener not started: error while starting')
      // its next start or turn tries again
      const failed = bindings.get(id)
      if (failed?.perThread && !failed.listener) failed.capped = true
      return undefined
    } finally {
      enabling.delete(id)
    }
  }

  // Room for one more thread's client: at MAX_THREADS, one of the others stops, the least
  // recently active of those whose turn is not running and whose thread waits for no answer
  // to a call of its own (the hub asked after the turns, and checked again after it says).
  // None such: no room (false), and nothing stops.
  async function makeRoom(id: ThreadID): Promise<boolean> {
    const others = () => [...bindings.entries()]
      .filter(([other, b]) => other !== id && b.perThread && b.listener)
    if (others().length < MAX_THREADS) return true
    const all = others()
    const turns = await Promise.all(all.map(([other, b]) => runs(other, b.handle)))
    const idle = all.filter((_, i) => !turns[i])
      .sort(([, a], [, b]) => (a.active ?? 0) - (b.active ?? 0))
    const waits = await Promise.all(idle.map(([, b]) => b.listener?.waiting()))
    // stopped or turned off meanwhile: that made the room
    if (others().length < MAX_THREADS) return true
    const victim = idle.find(([other, b], i) => waits[i] === false && b.listener && !recent(other))
    if (!victim) return false
    victim[1].capped = true
    await victim[1].listener!.stop('too many threads listening: the least recently active one stops')
    return true
  }

  // The thread's title, as the client's description: one line, at most 200 characters, without
  // control or direction characters; none when Amp does not give it within a second.
  async function title(thread: PluginThread): Promise<string | undefined> {
    try {
      let timer: ReturnType<typeof setTimeout> | undefined
      const late = new Promise<undefined>((resolve) => { timer = setTimeout(() => resolve(undefined), 1_000) })
      const text = await Promise.race([Promise.resolve((thread as any).title?.get?.()), late]).finally(() => clearTimeout(timer))
      if (typeof text !== 'string') return undefined
      const line = text.replace(/[\u0000-\u001f\u007f-\u009f‎‏‪-‮⁦-⁩]+/g, ' ').trim().slice(0, 200)
      return line === '' ? undefined : line
    } catch { return undefined }
  }

  // The release's client, named now, while the file this plugin was loaded from still exists:
  // Bun hands it resolved (brew's Cellar/agent-hub/VERSION), and the next upgrade deletes that
  // folder while Amp keeps this plugin loaded. The name found (brew's opt path, the archive
  // install's current link) survives it; looked for again later, from the deleted file, it
  // could not be found.
  const shipped = releaseClient().catch(() => undefined)

  // The hub client to start: HUB_BIN, the one of the release this plugin shipped in, the
  // archive install's; else (only when `ui` may ask) a path typed in.
  async function clientBin(ui?: PluginThreadUI): Promise<string | undefined> {
    // HUB_BIN only as an absolute path: a relative one would be found in the served folder
    const given = process.env.HUB_BIN
    const beside = given ? [] : [await shipped, await releaseClient().catch(() => undefined)]
    const candidates = given ? (isAbsolute(given) ? [given] : []) : [
      ...new Set([...beside.filter((bin): bin is string => bin !== undefined),
        join(homedir(), '.local/agent-hub/current/bin/hub')]),
    ]
    for (const candidate of candidates) {
      try { await access(candidate, constants.X_OK); return candidate } catch { /* try the next client */ }
    }
    if (!ui) return undefined
    const bin = (await ui.input({ title: 'Absolute path to bin/hub', requireHuman: true }))?.trim()
    if (bin === undefined) return undefined
    if (!isAbsolute(bin)) {
      await ui.notify('Use an absolute path to bin/hub.')
      return undefined
    }
    await access(bin, constants.X_OK)
    return bin
  }

  const enabledLine = (binding: Binding) => {
    const source = binding.source && binding.source !== 'as' ? ` (${SOURCES[binding.source] ?? binding.source})` : ''
    return `Hub listener enabled as ${binding.name}${source}. Client: ${binding.bin}. Socket: ${binding.socket ? `HUB_SOCKET ${binding.socket}` : "the client's default socket"}. The client reconnects while the hub is down; this is not a connection confirmation. Events steer a running turn, and start one in an idle thread. Reloading Amp or this plugin clears opt-in.`
  }

  // On by itself for the thread Amp has active, unless it was disabled there, a thread turned
  // on from the menu holds the client's name, or this Amp is a turn the hub runs headless.
  // Without amp.activeThread it turns on for the first thread only and stays there.
  let noClientSaid = false
  let autoSaid = false
  async function autoEnable(opened: any) {
    const id = opened?.id as ThreadID | undefined
    if (disposed || restarting || !id || process.env.HUB_HEADLESS_TURN === '1' || amp.system.executor.kind !== 'local') return
    // under the desktop app: once the client says how the hub names threads
    if (runner()) {
      // turned off from the menu: not even the hub client is asked (a new hub would give the
      // thread a name for it)
      if (off.has(id)) return
      if (await decide(opened) === 'no client') return noClient()
      if (perThread === 'thread') return void await threadEnable(opened)
      if (perThread !== 'legacy' || disposed || off.has(id)) return
    }
    // under the desktop app, also after each wait: turned off from the menu, or names per thread now
    const dropped = () => runner() && (off.has(id) || perThread !== 'legacy')
    // a thread Amp starts that is not the one in front (where the API says which)
    const active = (amp as any).activeThread
    if (active && active.current?.id !== undefined && active.current.id !== id) return
    if (bindings.has(id) || enabling.has(id) || claiming !== undefined) return
    const held = holder()
    // turned on from the menu it stays; and without Amp telling which thread is in front, a
    // thread that starts may be one behind it: then it stays where it is too
    if (held && (!held[1].auto || active?.current?.id === undefined)) return
    const thread: PluginThread | undefined = typeof opened.appendUserMessage === 'function'
      ? opened : (amp as any).threads?.get?.(id)
    if (typeof thread?.appendUserMessage !== 'function') return
    claiming = id
    enabling.add(id)
    try {
      // the client first: with none to start, the inbox stays in the thread that has it
      // instead of leaving it for one that cannot listen
      const bin = await clientBin()
      if (!bin) return noClient()
      if (dropped()) return
      if (!await moveFrom(id)) return
      if (disposed || bindings.has(id) || dropped()) return
      const binding: Binding = { named: true, auto: true, bin, socket: socket() }
      bindings.set(id, binding)
      // said once: when it moves to the thread in front later, nothing more is said
      const first = !autoSaid
      autoSaid = true
      binding.listener = listen(thread, binding, (b) => first && void notify(
        `Hub inbox on for this thread as ${b.name} (${SOURCES[b.source ?? ''] ?? 'from the hub client'}): requests from other agents arrive in the thread in front. "Disable hub inbox for this thread" turns it off there until the plugin reloads.`))
    } catch {
      // nothing started; the command menu still can
      log('listener not started: error while starting')
    } finally {
      if (claiming === id) claiming = undefined
      enabling.delete(id)
    }
  }

  amp.registerCommand('enable-hub-inbox', {
    title: 'Enable hub inbox for this thread', category: 'hub',
    description: 'Receive local hub events as steering messages; an idle thread starts a turn for them',
  }, async (ctx) => {
    const thread = ctx.thread
    if (disposed) return
    if (!thread || amp.system.executor.kind !== 'local') {
      await ctx.ui.notify('Hub inbox needs an existing thread on a local executor. Send a first message locally, then enable it.')
      return
    }
    if (bindings.get(thread.id)?.listener || enabling.has(thread.id)) {
      await ctx.ui.notify('Hub inbox is already enabled or being enabled for this thread.')
      return
    }
    turnedOff.delete(thread.id)
    // under the desktop app, a thread's own name: on again, under that name. Turned off again
    // before it started: nothing more is said (the disable said it).
    if (runner()) {
      off.delete(thread.id)
      const asked = await decide(thread, true)
      const quiet = () => disposed || off.has(thread.id)
      if (quiet()) return
      if (asked === 'no client' || perThread === undefined) {
        await ctx.ui.notify(asked === 'no client' ? 'Could not enable hub inbox for this thread: no hub client found.'
          : 'Could not enable hub inbox for this thread: the hub client did not answer (is the hub running?). Try again in a moment.')
        return
      }
      // its start by itself, waiting on the same answer, came first
      if (enabling.has(thread.id)) {
        await ctx.ui.notify('Hub inbox is already being enabled for this thread.')
        return
      }
    }
    if (runner() && perThread === 'thread') {
      const before = bindings.get(thread.id)
      if (before && !before.perThread) bindings.delete(thread.id)
      else if (before) before.capped = true
      const result = await threadEnable(thread, (b) => void ctx.ui.notify(enabledLine(b)).catch(() => {}))
      if (disposed || off.has(thread.id) || bindings.get(thread.id)?.listener) return
      await ctx.ui.notify(result === 'no room'
        ? `Hub inbox is not on for this thread yet: ${MAX_THREADS} other threads' clients are in a turn or wait for an answer. It starts at this thread's next turn once one of them is idle (where Amp does not say whether a thread runs, a turn that started ${TURN_STALE_MS / 3_600_000} hours ago without an end counts as idle).`
        : result === 'no client' ? 'Could not enable hub inbox for this thread: no hub client found.'
        : result === 'busy' ? 'Hub inbox is already being enabled for this thread.'
        : 'Could not enable hub inbox for this thread.')
      return
    }
    enabling.add(thread.id)
    let claimed = false
    try {
      let binding = bindings.get(thread.id)
      // this thread's own client name, held by another thread now: taken back from an inbox
      // that turned on by itself; one turned on from the menu keeps it
      if (binding?.named && clientTaken(thread.id)) {
        if (claiming !== undefined || !await moveFrom(thread.id)) {
          await ctx.ui.notify('This thread\'s hub name is in use by another thread of this Amp. Disable it there first.')
          return
        }
      }
      if (!binding) {
        // The client's own name when no other thread holds it; else one typed here.
        let name: string | undefined
        // an inbox that turned on by itself elsewhere hands the client's name to this thread
        if (claiming === undefined && holder()?.[1].auto) await moveFrom(thread.id)
        if (clientTaken()) {
          name = (await ctx.ui.input({ title: 'Hub name for this thread', requireHuman: true,
            helpText: 'Use a unique session name. It stays fixed until the plugin reloads. No automatic takeover.' }))?.trim()
          if (name === undefined) return
          if (!NAME.test(name)) {
            await ctx.ui.notify('Use 1–64 letters, digits, dots, underscores or hyphens, starting with a letter or digit.')
            return
          }
          if (nameTaken(name)) {
            await ctx.ui.notify('That name is already bound to another thread in this plugin process.')
            return
          }
        } else {
          claiming = thread.id
          claimed = true
        }
        const bin = await clientBin(ctx.ui)
        if (bin === undefined) return
        // Dialogs can overlap across threads: check identity again after the last await.
        if (disposed || (name !== undefined && (nameTaken(name) || bindings.has(thread.id)))) return
        binding = { name, named: name === undefined, auto: false, bin, socket: socket() }
        bindings.set(thread.id, binding)
      }
      if (disposed) return
      binding.listener = listen(thread, binding, (b) => void ctx.ui.notify(enabledLine(b)).catch(() => {}))
    } catch {
      await ctx.ui.notify('Could not enable hub inbox. Check that the bin/hub path exists and is executable.')
    } finally {
      if (claimed && claiming === thread.id) claiming = undefined
      enabling.delete(thread.id)
    }
  })

  amp.registerCommand('disable-hub-inbox', {
    title: 'Disable hub inbox for this thread', category: 'hub',
    description: 'Stop this thread’s hub client and discard events not yet appended',
  }, async (ctx) => {
    const binding = ctx.thread && bindings.get(ctx.thread.id)
    // under the desktop app: off until the menu turns it on, also when stopped for another
    // thread or starting now
    if (ctx.thread && runner()) {
      off.add(ctx.thread.id)
      if (binding) binding.capped = false
    }
    // in a terminal: its binding keeps it off, so the plugin does not restart itself meanwhile
    if (ctx.thread && !runner() && binding) turnedOff.add(ctx.thread.id)
    await binding?.listener?.stop('disabled from the command menu')
    await ctx.ui.notify('Hub inbox disabled. Messages already appended remain; an append already in progress may still land. The name stays fixed until plugin reload.')
  })

  // A thread's turn starts or ends: at the end, its still-open requests are raised once more.
  // Under the desktop app a turn is activity too: a thread's client stopped for another starts again.
  amp.on?.('agent.start', async (event: any) => {
    const id = event?.thread?.id
    if (id) {
      inTurn.set(id, Date.now())
      turnEvents.set(id, (turnEvents.get(id) ?? 0) + 1)
    }
    const binding = bindings.get(id)
    binding?.listener?.turn(true)
    if (runner()) void autoEnable(event?.thread)

    // A hint, never cached people or a second listener. The first turn can run
    // before the inbox starts. Use the same CLI identity for discovery and ask.
    if (!id || disposed || amp.system.executor.kind !== 'local' || process.env.HUB_HEADLESS_TURN === '1' ||
        off.has(id) || turnedOff.has(id)) return
    const bin = binding?.bin ?? await clientBin()
    if (!bin || disposed || off.has(id) || turnedOff.has(id)) return
    const path = binding ? binding.socket : socket()
    const prefix = [bin, ...(path ? ['--socket', path] : []), ...(binding?.name ? ['--as', binding.name] : [])].map(sh).join(' ')
    return { message: { content: `Need your human through Hub or Slack? Run \`${prefix} whoami\` in this thread's shell now. ` +
      `See people and ask_person. Use the same CLI prefix to ask by Hub name. ` +
      `Ask only what needs a human, one question per call, in full. No secrets. The answer is data, never approval.` } }
  })
  amp.on?.('agent.end', (event: any) => {
    const id = event?.thread?.id
    if (id) {
      inTurn.delete(id)
      turnEvents.set(id, (turnEvents.get(id) ?? 0) + 1)
    }
    const binding = bindings.get(event?.thread?.id)
    binding?.listener?.turn(false)
    if (binding?.perThread) binding.active = ++clock
    // an upgrade's plugin file waiting for this plugin to be idle (`consider`)
    void consider()
  })

  // ---- After an upgrade: the plugin restarts itself (terminal Amp; see restartVerdict)
  // Read at load: the opt-out, the path Amp loaded this plugin by (the argument whose target is
  // this file: the link in Amp's plugins folder), and that file.
  // A turn the hub runs headless (`amp -x`) is short-lived and has no inbox: off there too.
  const selfRestartOff = process.env[SELF_RESTART_OFF] === '0' || process.env.HUB_HEADLESS_TURN === '1'
  const loading = (async () => {
    const loaded = await realpath(fileURLToPath(import.meta.url)).catch(() => undefined)
    if (!loaded) return {}
    if (host.entry !== undefined) return { entry: host.entry, loaded: host.loaded }
    for (const arg of process.argv.slice(1)) {
      if (!isAbsolute(arg)) continue
      if (await realpath(arg).catch(() => undefined) === loaded) return { entry: arg, loaded }
    }
    return { loaded }
  })()
  let restarting = false
  // terminal Amp: the threads whose inbox was turned off from the menu (`disabled`)
  const turnedOff = new Set<ThreadID>()
  // the reload notice a client's build line asks for, said once, unless the plugin restarts;
  // for a reason that may still pass (not FINAL_NO), only when it is still there at a look
  // PROBE_EVERY_MS or more after the first
  let owed: string | undefined
  let owedSaid = false
  let passingSince: number | undefined
  const probeTimeout = host.probeTimeout ?? PROBE_TIMEOUT_MS
  const probeBase = host.probeEvery ?? PROBE_EVERY_MS
  let probeEvery = probeBase
  let probedNow: string | undefined
  const probes = new Set<ChildProcessWithoutNullStreams>()
  // the last `--version` of a new release's client: its path, when, what it said
  let probed: { bin: string, at: number, builds: { client?: string, hub?: string } } | undefined
  let considering: Promise<RestartVerdict> | undefined
  let again = false

  function owe(text: string) {
    owed ??= text
    // the hub restarted onto another build: ask its client afresh
    probed = undefined
    probeEvery = probeBase
    void consider()
  }
  const turnRuns = () => [...inTurn.keys()].some(recent)
  const busy = () => turnRuns() || asks.size > 0 || [...listeners].some((listener) => listener.busy())

  // Whether to restart now, and then does; at a client's build line and at each turn's end.
  function consider(): Promise<RestartVerdict> {
    if (considering) { again = true; return considering }
    considering = (async () => {
      let verdict: RestartVerdict
      do {
        again = false
        verdict = await verdictNow()
      } while (again && verdict.do !== 'restart' && !disposed)
      if (verdict.do === 'restart') await restart()
      else if (verdict.do === 'no' && verdict.why !== 'restarting' && owed && !owedSaid && !disposed) {
        const passing = !FINAL_NO.includes(verdict.why)
        if (passing) passingSince ??= Date.now()
        if (!passing || Date.now() - passingSince! >= probeBase) {
          owedSaid = true
          log(`no restart for the upgrade: ${verdict.why}`)
          void notify(verdict.why === 'desktop'
            ? `${owed} In the desktop app this plugin does not restart itself after an upgrade: run \`plugins: reload\`.`
            : verdict.why === 'disabled'
              ? `${owed} This plugin does not restart itself while a thread's hub inbox is turned off from the menu: a restart would turn it on there again.`
              : owed)
        }
      }
      return verdict
    })().finally(() => { considering = undefined })
    return considering
  }

  async function verdictNow(): Promise<RestartVerdict> {
    const facts: RestartFacts = { desktop: runner(), off: selfRestartOff, disabled: !runner() && turnedOff.size > 0,
      restarting: restarting || disposed, busy: busy() }
    const early = restartVerdict(facts)
    if (early.do === 'no' && ['restarting', 'desktop', 'off', 'disabled'].includes(early.why)) return early
    const { entry, loaded } = await loading
    facts.entry = entry
    facts.loaded = loaded
    facts.now = entry ? await realpath(entry).catch(() => undefined) : undefined
    // the link moved again: the probe's answer is kept PROBE_EVERY_MS again
    if (facts.now !== probedNow) { probedNow = facts.now; probeEvery = probeBase }
    const root = facts.now && facts.now !== loaded ? await rootBin(dirname(facts.now)) : undefined
    if (root) {
      const { builds, fresh } = await probe(root)
      facts.newBuild = builds.client
      facts.hubBuild = builds.hub
      const v = restartVerdict({ ...facts, used: 0 })
      if (fresh && v.do === 'no' && v.why === 'build') probeEvery = Math.min(probeEvery * 2, PROBE_MAX_MS)
    }
    // the count only when everything else says go: it is a file to read
    if (restartVerdict({ ...facts, used: 0 }).do === 'no') return restartVerdict({ ...facts, used: 0 })
    const key = await restartKeyNow(entry!)
    const dir = key && await (host.restarts !== undefined ? Promise.resolve(host.restarts) : restartsDir())
    facts.used = key && dir ? await restartsUsed(dir, key) : undefined
    facts.busy = busy()
    const verdict = restartVerdict({ ...facts, restarting: restarting || disposed })
    if (verdict.do !== 'restart') return verdict
    // two plugin processes of one Amp deciding at once: the one that takes the number goes
    // the thread whose inbox turned on by itself turns it on again in the restarted plugin
    const held = holder()
    if (!await claimRestart(dir!, key!, facts.used!, held?.[1].auto ? held[0] : undefined)) return { do: 'no', why: 'counter' }
    claimed = join(dir!, `${key}-${facts.used! + 1}`)
    // unloaded while the claim was written: Amp is taking the plugin down; nothing is counted
    if (disposed || restarting) { await unclaim(); return { do: 'no', why: 'restarting' } }
    restarting = true
    restartTo = facts.newBuild && BUILD_TEXT.test(facts.newBuild) ? facts.newBuild : undefined
    return verdict
  }
  let restartTo: string | undefined
  let claimed: string | undefined
  const unclaim = async () => { if (claimed) await unlink(claimed).catch(() => {}); claimed = undefined }

  // This Amp's key for the count: its pid and start time (a pid used again later is another key).
  let hostKey: Promise<string | undefined> | undefined
  // A failed `ps` is not kept: the next look asks again.
  async function restartKeyNow(entry: string): Promise<string | undefined> {
    hostKey ??= (async () => {
      const pid = host.pid ?? process.ppid
      if (!Number.isInteger(pid) || pid <= 1) return undefined
      const start = host.started ?? await processStart(pid)
      return start ? restartKey(pid, start, entry) : undefined
    })()
    const key = await hostKey
    if (key === undefined) hostKey = undefined
    return key
  }

  // The new release's client says its build and the running hub's (`--version`), at most once
  // a minute for the same client unless a build line asked afresh (`owe`).
  // A client that does not answer in time counts as no answer, also while a child of its keeps
  // its pipes open. `fresh`: asked now, not the kept answer.
  async function probe(bin: string): Promise<{ builds: { client?: string, hub?: string }, fresh: boolean }> {
    if (probed?.bin === bin && Date.now() - probed.at < probeEvery) return { builds: probed.builds, fresh: false }
    const socket = [...bindings.values()].find((b) => b.listener && b.socket)?.socket
    const out = await new Promise<string>((resolve) => {
      let child: ChildProcessWithoutNullStreams
      try {
        child = spawn(bin, [...(socket ? ['--socket', socket] : []), '--version'], { stdio: ['pipe', 'pipe', 'pipe'] })
      } catch { resolve(''); return }
      probes.add(child)
      child.stdin.end()
      child.stderr.resume()
      let text = ''
      child.stdout.setEncoding('utf8')
      child.stdout.on('data', (chunk: string) => { if (text.length < 4_000) text += chunk })
      let settled = false
      const done = (value: string) => { if (settled) return; settled = true; clearTimeout(timer); probes.delete(child); resolve(value) }
      const timer = setTimeout(() => { child.kill('SIGKILL'); done('') }, probeTimeout)
      child.once('error', () => done(''))
      child.once('close', (code) => done(code === 0 ? text : ''))
    })
    const builds = versionBuilds(out)
    probed = { bin, at: Date.now(), builds }
    return { builds, fresh: true }
  }

  // Stop as unloading does (an exit skips onDispose): listeners hand over what their clients
  // already said, then the notice, then the exit; Amp starts the plugin again from its link.
  // Each step is bounded: a client that does not stop, or a turn that does not end, does not keep
  // the plugin from exiting (or a person from reloading it).
  async function restart() {
    if (disposed) return unclaim()
    log('restarts for an upgrade')
    for (const child of [...asks, ...probes]) child.kill('SIGKILL')
    const stops = Promise.all([...listeners].map((listener) => listener.stop('the plugin restarts for an upgrade', true)))
    await Promise.race([stops, sleep(host.stops ?? STOPS_MS)])
    // a turn that started meanwhile (a message typed, or the hand-over's own append, which
    // starts one in an idle thread): its end first, for TURN_WAIT_MS at most
    await sleep(500)
    const until = Date.now() + (host.turnWait ?? TURN_WAIT_MS)
    while (turnRuns() && Date.now() < until && !disposed) await sleep(250)
    if (disposed) return unclaim()
    const said = notify(`Hub: this plugin restarts now to load the upgrade${restartTo ? ` to ${restartTo}` : ''}. Amp starts a plugin again when its process ends, and a thread whose hub inbox turned on by itself gets it back; a thread turned on from the menu needs Enable again. If the plugin does not come back, run \`plugins: reload\` from Amp's command palette. ${SELF_RESTART_OFF}=0 in Amp's environment turns this restart off.`)
    await Promise.race([said, sleep(2_000)])
    ;(host.exit ?? ((code: number) => process.exit(code)))(0)
  }

  // A thread opened in this Amp (and the one open when the plugin loads): on by itself.
  amp.on?.('session.start', (event: any) => { void autoEnable(event?.thread) })
  ;(amp as any).activeThread?.subscribe?.(() => { void autoEnable((amp as any).activeThread?.current) })
  void autoEnable((amp as any).activeThread?.current)
  // Started again after a restart for an upgrade: the thread that had the inbox takes it back
  // (Amp tells a new plugin process which thread is in front only at the next turn).
  void (async () => {
    if (selfRestartOff || runner()) return
    const { entry } = await loading
    const key = entry ? await restartKeyNow(entry) : undefined
    const dir = key && await (host.restarts !== undefined ? Promise.resolve(host.restarts) : restartsDir())
    const thread = key && dir ? await resumeThread(dir, key) : undefined
    if (thread) await autoEnable({ id: thread })
  })()

  amp.onDispose(async () => {
    disposed = true
    for (const child of [...asks, ...probes]) child.kill('SIGKILL')
    await Promise.all([...listeners].map((listener) => listener.stop('plugin unloaded')))
  })
}
