// Gives every OpenCode session the shared agent instructions, as the session-start hooks of the other agents do.
import { execFile } from "node:child_process"
import { homedir } from "node:os"
import { join } from "node:path"
import { Plugin } from "@opencode/plugin"

const script = join(homedir(), ".agents/instructions/load")

function load(directory: string) {
  return new Promise<string>((resolve) => {
    execFile(script, { cwd: directory, timeout: 5000, maxBuffer: 256 * 1024 }, (error, stdout) => {
      resolve(error ? "" : stdout.trim())
    })
  })
}

export default Plugin.define({
  id: "dotfiles.instructions",
  async setup(ctx) {
    const text = await load(ctx.location.directory)
    if (!text) return
    await ctx.session.hook("context", (event) => {
      event.system.push({ type: "text", text })
    })
  },
})
