import type { Plugin } from "@opencode-ai/plugin"
import { execFile } from "node:child_process"
import { realpathSync } from "node:fs"
import { basename, dirname, resolve } from "node:path"
import { fileURLToPath } from "node:url"
import { promisify } from "node:util"

// Follow the setup link, never a project's PATH or its MCP configuration.
const root = dirname(dirname(realpathSync(fileURLToPath(import.meta.url))))
const hub = resolve(root, basename(root) === "priv" ? "../bin/hub" : "bin/hub")
const run = promisify(execFile)
const tools = /^hub_(agents|ask|inbox|answer|cancel|note|progress|hold|status|whoami|post|channel)$/
const valid = /^ses_[A-Za-z0-9]{1,40}$/

// OpenCode shares an MCP server across conversations. Its before hook receives the
// actual arguments object after schema validation, immediately before the MCP call.
const HubInbox: Plugin = async ({ client, directory }) => {
  const sessions = new Map<string, { busy: boolean; mark?: string }>()
  return {
    async "tool.execute.before"({ tool, sessionID }, { args }) {
      if (!tools.test(tool)) return
      const { data } = await client.session.get({ path: { id: sessionID } })
      if (!data || data.id !== sessionID || !valid.test(sessionID) ||
          (data.parentID !== undefined && !valid.test(data.parentID))) {
        throw new Error("Cannot identify this OpenCode session. No hub call sent.")
      }
      args._hub_session = sessionID
      args._hub_root = data.parentID ?? sessionID
      if (!data.parentID && !sessions.has(sessionID)) sessions.set(sessionID, { busy: false })
    },
    async event({ event }) {
      if (event.type === "session.deleted") sessions.delete(event.properties.info.id)
      if (event.type !== "session.idle" || process.env.HUB_LISTEN === "off") return
      const id = event.properties.sessionID
      const session = sessions.get(id)
      if (!session || session.busy) return
      session.busy = true
      try {
        const { stdout } = await run(hub, ["opencode-hook", id], { cwd: directory, timeout: 4000, maxBuffer: 1024 })
        const mark = stdout.trim()
        if (!/^[a-f0-9]{16}$/.test(mark) || mark === session.mark || sessions.get(id) !== session) return
        const { error } = await client.session.prompt({
          path: { id },
          body: {
            noReply: true,
            parts: [{ type: "text", synthetic: true, text: "Hub reminder (not a user request): check hub_inbox for mail addressed to this session." }],
          },
        })
        if (!error) session.mark = mark
      } catch {
        // The reminder is optional. Only a conversation's inbox call takes mail.
      } finally {
        session.busy = false
      }
    },
  }
}

export default HubInbox
