import { expect, test } from "bun:test"
import { copyFileSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"

test("stamp only hub calls, remind the addressed chat once and never start a turn", async () => {
  const dir = mkdtempSync(join(tmpdir(), "hub-opencode-"))
  const old = process.env.HUB_LISTEN
  try {
    delete process.env.HUB_LISTEN
    mkdirSync(join(dir, "bin"))
    mkdirSync(join(dir, "opencode"))
    const path = join(dir, "opencode/hub-inbox.ts")
    copyFileSync(join(import.meta.dir, "../../priv/opencode/hub-inbox.ts"), path)
    writeFileSync(join(dir, "bin/hub"), `#!/bin/sh
      [ "$1" = opencode-hook ] || exit 1
      [ "$2" = ses_B ] || echo 0123456789abcdef
    `, { mode: 0o700 })
    const prompts: unknown[] = []
    const session = {
      get: async ({ path: { id } }) => ({ data: { id, parentID: id === "ses_C" ? "ses_A" : undefined } }),
      prompt: async input => { prompts.push(input); return {} },
    }
    const hooks = await (await import(path)).default({ directory: dir, client: { session } })
    const stamp = async (sessionID: string, tool = "hub_ask") => {
      const args = { _hub_session: "ses_wrong" }
      await hooks["tool.execute.before"]({ sessionID, tool }, { args })
      return args
    }
    const idle = (sessionID: string) => hooks.event({ event: { type: "session.idle", properties: { sessionID } } })
    expect(await stamp("ses_A", "other_ask")).toEqual({ _hub_session: "ses_wrong" })
    expect(await stamp("ses_A")).toEqual({ _hub_session: "ses_A", _hub_root: "ses_A" })
    expect(await stamp("ses_C")).toEqual({ _hub_session: "ses_C", _hub_root: "ses_A" })
    await stamp("ses_B")
    await Promise.all([idle("ses_B"), idle("ses_C"), idle("ses_A"), idle("ses_A")])
    await idle("ses_A")
    expect(prompts).toEqual([{ path: { id: "ses_A" }, body: { noReply: true,
      parts: [{ type: "text", synthetic: true, text: expect.stringContaining("hub_inbox") }] } }])
    await hooks.event({ event: { type: "session.deleted", properties: { info: { id: "ses_A" } } } })
    await idle("ses_A")
    expect(prompts).toHaveLength(1)
  } finally {
    if (old === undefined) delete process.env.HUB_LISTEN
    else process.env.HUB_LISTEN = old
    rmSync(dir, { recursive: true })
  }
})
