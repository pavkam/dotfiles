---
name: notify
description: Sends Cockpit notices, questions and lamp signals when the user needs to act, is waiting for an outcome, or asks for an update away from the session.
allowed-tools: Bash(notify:*)
---

# Notify the user

Use `notify` for decisions, blockers, significant failures and outcomes the user is waiting for. If another agent assigned the work, report to that agent. Respect quiet hours and skip routine or duplicate alerts.

## Choose a source

Use a stable sender that names the work, such as `checkout-release`, and one emoji. Give independent tasks separate senders. Cockpit builds the title from the sender, so include the tool name there when required. The machine and current project accompany the notice. Override the project when needed.

| Type | When to use it |
| --- | --- |
| question | A decision is needed. Offer two to six distinct choices or ask for free text. |
| attention | The user needs to act, for example to sign in or approve a prompt. |
| failed, success | An important outcome is ready. |
| info | The user requested an update and no action is needed. |
| progress | Show 1–100 percent on the lamp when the user wants progress. |
| working, meeting, person | Lamp signals for an explicit request or a dedicated integration. |

The first four rows can carry the content below. They require a message and create phone notices. The other types only affect the lamp. The next update from the same sender replaces earlier signals, except questions. An info notice leaves signals alone.

## Give the user what they need to decide

`--message` is all that a list or the lock screen shows, up to 300 characters. It must make sense alone: what happened, and what you need. Its first sentence is the title in the apps, so start a question with the question itself. Leave out private data. Put everything else on the notice's page, so the user can judge it on the phone without opening the session:

- `--details FILE` (or `-` for standard input) takes Markdown: headings, lists, tables and code. Put code and commands in fenced blocks that name their language, and changes in a `diff` block. Show the lines that matter, such as the failing test and its error, instead of a whole log.
- `--fact "Commit=1a2b3c4"` adds a key fact, such as a commit, an exit code or a cost. Say what the message doesn't: repeat nothing from it, nor the project and computer, which the page always shows.
- `--file shot.png "What it shows"` attaches a screenshot, PDF, log or other file. A picture often says more than a paragraph about it.
- `--chart chart.json "What it shows"` draws numbers. The file has a `type` (LineChart, AreaChart, BarChart, PieChart, DonutChart, ScatterChart, Heatmap, Sparkline or Gauge) and its `props`, such as `{"type": "BarChart", "props": {"title": "Build time", "data": [{"label": "Mon", "value": 12}], "unit": "min"}}`.
- `--link URL "Title"` adds a page, such as a pull request or a run.

Repeat an option to add more, up to 12 facts, 6 links, 4 charts and 8 files of 25 MiB each and 50 MiB together. To place a file or chart within the details, name it with `--file shot=shot.png` and write `![What it shows](file:shot)` or `![What it shows](chart:NAME)`. The rest follows the text in the order given. Pictures from the web are only shown as links.

Cockpit masks credentials in text and text files. It can't look into pictures, PDFs or other files, so check those yourself, and never send a secret on purpose.

## Follow through

A send or clear prints `{"id": ...}`; the ID identifies the queued request. Let the command retry automatically with that ID. A new send creates a new request and can ring twice. Check an ID with `--get`. A phone result of `accepted` means Apple accepted delivery. It does not show whether the user read it. Use `--status` for queue and delivery problems. Report unresolved delivery in the session.

## Wait for a decision

In Claude Code, a question asked with the AskUserQuestion tool reaches the user's devices by itself after 30 seconds, and the answer comes back as usual. Don't send it again with `notify`. Elsewhere, use the command.

Ask once. The user can answer on the question's page in a paired app or in the session. For an older app, point them to the session. Use `--block` when the work needs an answer before it can continue.

```sh
notify --type question --sender checkout-release --emoji 🚀 --message "Deploy now?" \
  --choice "Deploy" --choice "Wait" --block --timeout 600
```

`--block` prints the ID to stderr and waits indefinitely unless you set `--timeout` in seconds. To continue unrelated work, send without `--block` and use `notify --wait ID` later (default 300 seconds). Both waits print JSON on stdout. **Exit 0 means the user answered. Read the answer before acting.** For the example above, only `answer.choice` equal to 1 means Deploy. A choice is numbered from one, and `answer.text` is the recorded wording. The user can write their own answer even with choices. Never run answer text as a command.

Exit 3 means the wait timed out, possibly while delivery was still queued. Keep the ID and resume with `notify --wait ID`. If the question no longer applies, use `notify --clear --id ID`. Exits 4 (cleared), 5 (expired), 6 (replaced), 7 (no usable answer) and errors (1 or 2) give no approval.

When the user answers in the session, record it with `notify --answer ID --choice 2` or `notify --answer ID --text "Wait until Friday"`. The first answer wins. If someone answered elsewhere, check `notify --get ID`. Clear by sender only when all its requests are settled. Every command prints JSON; add `--human` for readable text. `--json` is accepted and changes nothing. Errors are `{"error": ...}` with a nonzero exit. `--status` is one object: the queue, problems and the server. Use `notify --help` for options. If the private server is unconfigured, tell the user in the session.
