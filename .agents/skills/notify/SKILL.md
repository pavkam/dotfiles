---
name: notify
description: Sends Cockpit notices, questions and lamp signals when the user needs to act, is waiting for an outcome, or asks for an update away from the session.
allowed-tools: Bash(notify:*)
---

# Notify the user

Use `notify` for decisions, blockers, significant failures and outcomes the user is waiting for. If another agent assigned the work, report to that agent. Respect quiet hours and skip routine or duplicate alerts.

## Choose a source

Use a stable sender that names the work, such as `checkout-release`, and one emoji. Give independent tasks separate senders. Cockpit builds the title from the sender, so include the tool name there when required. The machine and current project accompany the notice. Override the project when needed and add a safe HTTPS link if useful.

Keep the message short and safe for a lock screen. Leave out secrets, private data and credentials in links. For multiline text, `--message -` reads UTF-8 from standard input.

| Type | When to use it |
| --- | --- |
| question | A decision is needed. Offer two to six distinct choices or ask for free text. |
| attention | The user needs to act, for example to sign in or approve a prompt. |
| failed, success | An important outcome is ready. |
| info | The user requested an update and no action is needed. |
| progress | Show 1–100 percent on the lamp when the user wants progress. |
| working, meeting, person | Lamp signals for an explicit request or a dedicated integration. |

The first four rows require a message and create phone notices. The other types only affect the lamp. The next update from the same sender replaces earlier signals, except questions. An info notice leaves signals alone.

## Follow through

The printed ID identifies the queued request. Let the command retry automatically with that ID. A new send creates a new request and can ring twice. Check an ID with `--get`. A phone result of `accepted` means Apple accepted delivery. It does not show whether the user read it. Use `--status` for queue and delivery problems. Report unresolved delivery in the session.

Ask the question in the session and direct the user there to reply. Use `--wait` with the printed ID when an answer is needed. Choice numbers start at one. Check the answer itself. A cleared question or a null answer gives no approval. Exit 3 means the wait timed out, possibly during an outage. Continue unrelated work.

When the user answers in the session, record the answer or clear that specific ID. Clear by sender only when all its requests are settled. Use `notify --help` for options. If the private server is unconfigured, tell the user in the session.
