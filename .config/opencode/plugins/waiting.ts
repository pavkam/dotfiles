// Remind the user about prompts that stay open. Only OpenCode can settle them.
import { execFile } from "node:child_process"
import { homedir } from "node:os"
import { join } from "node:path"
import { Plugin } from "@opencode/plugin"

const mesh = join(homedir(), ".local/bin/mesh")

export default Plugin.define({
  id: "dotfiles.waiting",
  setup(ctx) {
    if (!process.env.REX_BLOCK) return
    const stop = new AbortController()
    const open = new Map<string, ReturnType<typeof setTimeout>>()

    void (async () => {
      const types = ["permission.asked", "permission.replied", "form.created", "form.replied", "form.cancelled"] as const
      for await (const event of ctx.event.subscribe({ types: [...types], signal: stop.signal })) {
        if (stop.signal.aborted) break
        const data = event.data as Record<string, any>
        const prompt = data.requestID ?? data.formID ?? data.form?.id ?? data.id
        if (!prompt) continue
        const key = event.type.split(".")[0] + ":" + prompt
        clearTimeout(open.get(key))
        open.delete(key)
        if (event.type !== "permission.asked" && event.type !== "form.created") continue
        const what = event.type === "form.created" ? "has a question for you" : "needs your permission"
        open.set(key, setTimeout(() => {
          open.delete(key)
          const message = `OpenCode ${what}. Review the prompt in its session.`
          execFile(mesh, ["send", "human", message, "--type", "attention"], { timeout: 20_000 }, () => {})
        }, 30_000))
      }
    })().catch(() => {})

    return () => {
      stop.abort()
      for (const timer of open.values()) clearTimeout(timer)
      open.clear()
    }
  },
})
