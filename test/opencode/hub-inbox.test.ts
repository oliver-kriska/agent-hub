import { expect, spyOn, test } from "bun:test"
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"

async function until(check: () => boolean) {
  const deadline = Date.now() + 4000
  while (!check()) {
    if (Date.now() > deadline) throw new Error(`Timed out waiting for ${check}`)
    await Bun.sleep(10)
  }
}

function plugin(dir: string, script: string) {
  mkdirSync(join(dir, "bin"))
  mkdirSync(join(dir, "opencode"))
  const path = join(dir, "opencode/hub-inbox.ts")
  copyFileSync(join(import.meta.dir, "../../priv/opencode/hub-inbox.ts"), path)
  writeFileSync(join(dir, "bin/hub"), `#!/bin/sh\n${script}`, { mode: 0o700 })
  return import(path)
}

test("a hub tool can retry early; repeated failures back off until the helper works", async () => {
  const dir = mkdtempSync(join(tmpdir(), "hub-opencode-"))
  const old = process.env.HUB_LISTEN
  let hooks
  const timer = spyOn(globalThis, "setTimeout")
  try {
    delete process.env.HUB_LISTEN
    const { default: { server: load } } = await plugin(dir, `
      read cmd id || exit 1
      [ -e working ] || exit 1
      echo "ready $id"
      read cmd id
    `)
    const session = { get: async () => ({ data: { id: "ses_A" } }) }
    hooks = await load({ directory: dir, client: { session } })
    const delays = () => timer.mock.calls.map(([, ms]) => ms)
    for (let i = 0; i < 8; i++) {
      if (i === 6) writeFileSync(join(dir, "working"), "")
      if (i === 7) rmSync(join(dir, "working"))
      await hooks["tool.execute.before"]({ tool: "hub_whoami", sessionID: "ses_A" }, { args: {} })
      await until(() => delays().length === i + 1)
    }
    expect(delays()).toEqual([5000, 10000, 20000, 40000, 60000, 60000, 5000, 10000])
  } finally {
    timer.mockRestore()
    await hooks?.dispose()
    if (old === undefined) delete process.env.HUB_LISTEN
    else process.env.HUB_LISTEN = old
    rmSync(dir, { recursive: true })
  }
})

test("only participating roots listen; idle mail starts a visible turn in the addressed chat", async () => {
  const dir = mkdtempSync(join(tmpdir(), "hub-opencode-"))
  const old = process.env.HUB_LISTEN
  let hooks
  try {
    delete process.env.HUB_LISTEN
    const { default: { server: load } } = await plugin(dir, `
      [ "$1" = opencode-listen ] || exit 1
      while read cmd id; do
        echo "$cmd $id" >> log
        case $cmd in
          watch) touch "$id.wait" ;;
          pause|drop) rm -f "$id.wait" ;;
          confirm) rm -f "$id.mail" "$id.wait"; echo "wake $id" ;;
        esac
        for chat in ses_A ses_B; do
          if [ -e "$chat.mail" ] && [ -e "$chat.wait" ]; then
            rm -f "$chat.wait"
            echo "ready $chat"
          fi
        done
      done
      touch done
    `)
    const prompts: unknown[] = []
    const status = {}
    const pending = { "/question": [], "/permission": [] }
    const model = { id: "chosen", providerID: "local", variant: "high" }
    const session = {
      get: async ({ path: { id } }) => ({ data: { id, agent: "plan", model, parentID: id === "ses_C" ? "ses_A" : undefined } }),
      status: async () => ({ data: status }),
      promptAsync: async input => { prompts.push(input); return {} },
    }
    const _client = { get: async ({ url }) => ({ data: pending[url] }) }
    hooks = await load({ directory: dir, client: { session, _client } })
    const stamp = async (sessionID: string, tool = "hub_ask") => {
      const args = { _hub_session: "ses_wrong" }
      await hooks["tool.execute.before"]({ sessionID, tool }, { args })
      return args
    }
    const event = (type, properties) => hooks.event({ event: { type, properties } })
    const idle = (sessionID: string) => event("session.idle", { sessionID })
    const waiting = (id: string) => existsSync(join(dir, `${id}.wait`))
    const mail = (id: string) => writeFileSync(join(dir, `${id}.mail`), "untrusted mail")
    process.env.HUB_LISTEN = "off"
    await stamp("ses_D")
    delete process.env.HUB_LISTEN
    expect(await stamp("ses_A", "other_ask")).toEqual({ _hub_session: "ses_wrong" })
    expect(await stamp("ses_A")).toEqual({ _hub_session: "ses_A", _hub_root: "ses_A" })
    expect(await stamp("ses_C")).toEqual({ _hub_session: "ses_C", _hub_root: "ses_A" })
    await stamp("ses_B")
    await Promise.all([idle("ses_B"), idle("ses_C"), idle("ses_D"), idle("ses_A"), idle("ses_A")])
    await until(() => waiting("ses_A") && waiting("ses_B"))
    // A is already idle. A change in B gives the stand-in a chance to signal A.
    mail("ses_A")
    await event("session.status", { sessionID: "ses_B", status: { type: "busy" } })
    await until(() => prompts.length === 1)
    expect(prompts).toEqual([{ path: { id: "ses_A" }, body: {
      agent: "plan", model: { providerID: "local", modelID: "chosen" }, variant: "high",
      parts: [{ type: "text", text: expect.stringMatching(/hub_inbox.*another agent.*never.*approval/) }],
    } }])
    mail("ses_B")
    await idle("ses_A")
    await until(() => waiting("ses_A"))
    expect(prompts).toHaveLength(1)
    status["ses_B"] = { type: "retry" }
    await idle("ses_B")
    await Bun.sleep(80)
    expect(waiting("ses_B")).toBe(false)
    delete status["ses_B"]
    await event("permission.asked", { id: "p" })
    await event("question.asked", { id: "q" })
    await idle("ses_B")
    await event("permission.replied", { requestID: "p" })
    await until(() => !waiting("ses_A"))
    pending["/question"] = [{ id: "other" }]
    await event("question.rejected", { requestID: "q" })
    await Bun.sleep(100)
    expect(prompts).toHaveLength(1)
    pending["/question"] = []
    await event("question.replied", { requestID: "other" })
    await until(() => prompts.length === 2)
    expect(prompts[1].path.id).toBe("ses_B")
    // C's turn is stopped while it asks: OpenCode only says that C is idle.
    await until(() => waiting("ses_A"))
    await event("question.asked", { id: "stopped", sessionID: "ses_C" })
    await until(() => !waiting("ses_A"))
    await idle("ses_B")
    await Bun.sleep(80)
    expect(waiting("ses_A")).toBe(false)
    await idle("ses_C")
    await until(() => waiting("ses_A"))
    await event("session.deleted", { info: { id: "ses_A" } })
    await idle("ses_A")
    await until(() => !waiting("ses_A"))
    await hooks.dispose()
    await until(() => existsSync(join(dir, "done")))
    const log = readFileSync(join(dir, "log"), "utf8")
    expect(log).not.toMatch(/ses_[CD]/)
    expect(log.match(/confirm ses_./g)).toEqual(["confirm ses_A", "confirm ses_B"])
  } catch (error) {
    const log = join(dir, "log")
    console.error("OpenCode listener commands:", existsSync(log) ? readFileSync(log, "utf8") : "none")
    throw error
  } finally {
    await hooks?.dispose()
    if (old === undefined) delete process.env.HUB_LISTEN
    else process.env.HUB_LISTEN = old
    rmSync(dir, { recursive: true })
  }
})

test("a committed wake survives a helper restart only if listening is still on", async () => {
  const old = process.env.HUB_LISTEN
  for (const mode of ["on", "off"]) {
    const dir = mkdtempSync(join(tmpdir(), "hub-opencode-"))
    const timer = spyOn(globalThis, "setTimeout")
    let hooks
    try {
      delete process.env.HUB_LISTEN
      const { default: { server: load } } = await plugin(dir, `
        read cmd id || exit 1
        if [ ! -e first ]; then
          touch first
          echo "wake $id"
          exit 1
        fi
        touch restarted
        while read cmd id; do [ "$cmd" = pause ] && break; done
        echo ${mode}
        touch checked
        while read cmd id; do :; done
      `)
      const prompts: unknown[] = []
      const session = {
        get: async () => ({ data: { id: "ses_A", agent: "plan", model: { id: "chosen", providerID: "local" } } }),
        status: async () => ({ data: {} }),
        promptAsync: async input => { prompts.push(input); return {} },
      }
      const _client = { get: async () => ({ data: [] }) }
      hooks = await load({ directory: dir, client: { session, _client } })
      const stamp = () => hooks["tool.execute.before"]({ tool: "hub_ask", sessionID: "ses_A" }, { args: {} })
      const activity = type => hooks.event({ event: { type: "session.status", properties: { sessionID: "ses_A", status: { type } } } })
      await stamp()
      await until(() => timer.mock.calls.some(([, ms]) => ms === 5000))
      await stamp()
      await until(() => existsSync(join(dir, "restarted")))
      await activity("idle")
      await Bun.sleep(100)
      expect(prompts).toHaveLength(0)
      // The next pause releases the helper's delayed folder check.
      await activity("busy")
      await until(() => existsSync(join(dir, "checked")))
      await activity("idle")
      if (mode === "on") await until(() => prompts.length > 0)
      else await Bun.sleep(100)
      expect(prompts).toHaveLength(mode === "on" ? 1 : 0)
    } finally {
      timer.mockRestore()
      await hooks?.dispose()
      if (old === undefined) delete process.env.HUB_LISTEN
      else process.env.HUB_LISTEN = old
      rmSync(dir, { recursive: true })
    }
  }
})

test("2.x loads the Promise plugin, stamps decoded calls and wakes only an idle root", async () => {
  const dir = mkdtempSync(join(tmpdir(), "hub-opencode-"))
  const old = process.env.HUB_LISTEN
  let cleanup
  try {
    delete process.env.HUB_LISTEN
    const { default: definition } = await plugin(dir, `
      while read cmd id; do
        echo "$cmd $id" >> log
        case $cmd in
          watch) echo "ready $id" ;;
          confirm) echo "wake $id" ;;
        esac
      done
      touch done
    `)
    // core/src/plugin/module.ts accepts default {id, effect} or {id, setup}.
    expect(typeof definition.id).toBe("string")
    expect(typeof definition.setup).toBe("function")
    const prompts: unknown[] = []
    const writes: unknown[] = []
    const time = { updated: 12, busy: 12, idle: 10 }
    const permissions: string[] = []
    let emit!: (type: string, data: object) => void
    function execute(args, context) { writes.push(args); return Promise.resolve({ content: [] }) }
    const entries = [{ id: "hub_ask", execute }, { id: "other_ask", execute }]
    let signal: AbortSignal
    cleanup = await definition.setup({
      location: { directory: dir },
      tool: { transform: async register => register({
        list: () => entries,
        update: (id, callback) => callback(entries.find(entry => entry.id === id)),
      }) },
      session: {
        get: async ({ sessionID: id }) => ({ id, time, parentID: id === "ses_C" ? "ses_A" : undefined,
          agent: "plan", model: { id: "chosen", providerID: "local" } }),
        form: { list: async () => [] },
        prompt: async input => { prompts.push(input) },
      },
      permission: { list: async () => permissions },
      event: { subscribe: options => new ReadableStream({
        start(controller) {
          signal = options.signal
          signal.addEventListener("abort", () => controller.close())
          emit = (type, data) => {
            if (options.types.includes(type)) controller.enqueue({ type, data })
          }
        },
      }) },
    })
    const call = (sessionID, index = 0) => entries[index].execute({ request: "hello" }, { sessionID })
    await call("ses_A", 1)
    await call("ses_C")
    await call("ses_A")
    expect(writes).toEqual([
      { request: "hello" },
      { request: "hello", _hub_session: "ses_C", _hub_root: "ses_A" },
      { request: "hello", _hub_session: "ses_A", _hub_root: "ses_A" },
    ])
    await expect(call("bad")).rejects.toThrow("Cannot identify")
    expect(writes).toHaveLength(3)
    const log = () => existsSync(join(dir, "log")) ? readFileSync(join(dir, "log"), "utf8") : ""
    emit("session.execution.succeeded", { sessionID: "ses_A" })
    await until(() => (log().match(/pause ses_A/g) ?? []).length >= 2)
    time.idle = 13
    permissions.push("approval")
    emit("session.execution.interrupted", { sessionID: "ses_A" })
    await until(() => (log().match(/pause ses_A/g) ?? []).length >= 3)
    permissions.pop()
    emit("form.created", { form: { id: "form1", sessionID: "ses_B" } })
    await until(() => (log().match(/pause ses_A/g) ?? []).length >= 4)
    emit("session.execution.succeeded", { sessionID: "ses_B" })
    await Bun.sleep(100)
    expect(log()).not.toContain("watch")
    emit("form.cancelled", { id: "form1", sessionID: "ses_B" })
    await until(() => prompts.length === 1)
    expect(prompts).toEqual([{ sessionID: "ses_A", delivery: "queue", text: expect.stringMatching(/hub_inbox.*another agent.*never.*approval/) }])
    for (const [i, type] of ["session.archived", "session.revert.staged", "session.deleted"].entries()) {
      await call("ses_B")
      emit(type, { sessionID: "ses_B" })
      await until(() => log().split("drop ses_B").length === i + 2)
    }
    expect(log()).not.toContain("ses_C")
    await cleanup()
    cleanup = undefined
    expect(signal!.aborted).toBe(true)
    await until(() => existsSync(join(dir, "done")))
  } finally {
    await cleanup?.()
    if (old === undefined) delete process.env.HUB_LISTEN
    else process.env.HUB_LISTEN = old
    rmSync(dir, { recursive: true })
  }
})
