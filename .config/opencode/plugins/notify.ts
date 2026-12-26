// Tells the notify command when OpenCode waits at a prompt, and when it goes on.
import { spawn } from "node:child_process"
import { homedir } from "node:os"
import { join } from "node:path"
import { Plugin } from "@opencode/plugin"

const script = join(homedir(), ".agents/hooks/notify")

export default Plugin.define({
  id: "dotfiles.notify",
  setup(ctx) {
    const stop = new AbortController()
    const open = new Map<string, string>()

    function tell(event: "blocked" | "resumed", session: string, prompt: string) {
      const child = spawn(script, [event, "opencode"], { stdio: ["pipe", "ignore", "ignore"] })
      child.on("error", () => {})
      child.stdin.on("error", () => {})
      child.stdin.end(
        JSON.stringify({
          session_id: session,
          agent_id: prompt,
          hook_event_name: "PostToolUse",
          cwd: ctx.location.directory,
        }),
      )
    }

    void (async () => {
      const types = ["permission.asked", "permission.replied", "form.created", "form.replied", "form.cancelled"] as const
      for await (const event of ctx.event.subscribe({ types: [...types], signal: stop.signal })) {
        // Each prompt is told apart by its own ID, so answering one leaves the others waiting.
        const data = event.data as Record<string, any>
        const asked = event.type === "permission.asked" || event.type === "form.created"
        const session = data.sessionID ?? data.form?.sessionID
        const prompt = data.requestID ?? data.formID ?? data.form?.id ?? data.id
        if (asked) open.set(String(prompt), String(session))
        else open.delete(String(prompt))
        tell(asked ? "blocked" : "resumed", String(session), String(prompt))
      }
    })().catch(() => {})

    return () => {
      stop.abort()
      for (const [prompt, session] of open) tell("resumed", session, prompt)
    }
  },
})
