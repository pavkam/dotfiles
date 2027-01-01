// node --test .config/opencode/tests/waiting.test.mjs
import assert from "node:assert/strict"
import { registerHooks } from "node:module"
import { test } from "node:test"
import { setImmediate } from "node:timers/promises"

// Load the plugin with a fake OpenCode host and capture all subprocess calls.
const modules = {
  "@opencode/plugin": "export const Plugin = { define: plugin => plugin }",
  "node:child_process": "export const execFile = (...args) => globalThis.calls.push(args)",
}
const hooks = registerHooks({
  resolve(name, context, next) {
    if (Object.hasOwn(modules, name)) {
      return { shortCircuit: true, url: "data:text/javascript," + encodeURIComponent(modules[name]) }
    }
    return next(name, context)
  },
})
const { default: plugin } = await import("../plugins/waiting.ts")
hooks.deregister()

test("only unanswered prompts cause a reminder, never a permission decision", async (t) => {
  process.env.REX_BLOCK = "test"
  globalThis.calls = []
  t.mock.timers.enable({ apis: ["setTimeout"] })
  const events = [
    { type: "permission.asked", data: { id: "one", command: "secret" } },
    { type: "form.created", data: { form: { id: "one", body: "secret" } } },
    { type: "permission.replied", data: { requestID: "one" } },
    { type: "form.created", data: { form: { id: "two" } } },
    { type: "form.cancelled", data: { formID: "two" } },
    { type: "form.created", data: { form: { id: "three" } } },
    { type: "form.replied", data: { formID: "three" } },
    { type: "permission.asked", data: { id: "four", command: "secret" } },
  ]
  const cleanup = plugin.setup({ event: { subscribe: () => events } })
  await setImmediate()
  t.mock.timers.tick(29_999)
  assert.equal(calls.length, 0)
  t.mock.timers.tick(1)
  assert.equal(calls.length, 2)
  for (const [command, args] of calls) {
    assert.ok(command.endsWith("/.local/bin/mesh"))
    assert.deepEqual(args.slice(0, 2), ["send", "human"])
    assert.deepEqual(args.slice(3), ["--type", "attention"])
    assert.doesNotMatch(args[2], /secret/)
  }
  assert.match(calls[0][1][2], /question/)
  assert.match(calls[1][1][2], /permission/)
  cleanup()
})

test("closing the plugin cancels its pending timers", async (t) => {
  process.env.REX_BLOCK = "test"
  globalThis.calls = []
  t.mock.timers.enable({ apis: ["setTimeout"] })
  const cleanup = plugin.setup({ event: { subscribe: () => [{ type: "permission.asked", data: { id: "open" } }] } })
  await setImmediate()
  cleanup()
  t.mock.timers.tick(60_000)
  assert.equal(calls.length, 0)
})
