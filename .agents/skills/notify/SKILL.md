---
name: notify
description: Reach the user away from this session, on their phone and a signal lamp, with the notify command. Use when you are blocked on a decision or an action of theirs, when long work they are waiting for finishes or fails, to show its progress, or when they ask to be told, pinged or notified.
allowed-tools: Bash(notify:*)
---

# Notify the user

`notify` works on every machine and returns at once. Delivery goes on in the background.

```sh
notify --type question --sender checkout-release --emoji 🚀 \
  --message "Checkout 2.4 passed its tests. Deploy it to production now?" \
  --choice "Deploy now" --choice "Wait until Monday"
```

It prints an ID. `--sender` and `--emoji` are always needed.

## Choose the type

| Type | When | Also give |
| --- | --- | --- |
| `question` | You need an answer | `--message`, and 2 to 6 `--choice` unless they should write it |
| `attention` | You are stuck until they do something, such as sign in | `--message` |
| `failed` | Something they count on failed and you can't fix it | `--message` |
| `success` | Something they are waiting for is done | `--message` |
| `info` | They asked to be told, and there is nothing to do | `--message` |
| `progress` | They follow long work | `--value` 1 to 100, again as it grows |

`working`, `meeting` and `person` only light the lamp. Use them when the user or a tool built for them asks for it.

All but `progress`, `working`, `meeting` and `person` ring the phone. Send what the user would want to be interrupted for, once. Finishing an ordinary turn isn't that. If another agent gave you the work, tell that agent and leave the user to it.

## Write it for a phone

- Say what happened and what you need in one or two sentences that make sense without this session. Name the project.
- Make each choice an action, with the one you recommend first.
- The machine and the project of the current folder go along by themselves. Use `--project` when it is about another one, and `--link` for the pull request, run or page it is about.
- Never include secrets, tokens or private data.
- Pick the emoji for the subject, such as 🚀 for a release or 🔑 for a sign-in.
- Choose a sender that names the work, such as `checkout-release`, and keep it. What a sender says next replaces what it said before, except its questions.
- For text with quotes or `$`, use `--message -` and give it on stdin from a quoted here-document.

## Get the answer

```sh
notify --wait <id> --timeout 540
```

- It prints the question as JSON. `answer.choice` is the number of the choice, or null for their own words in `answer.text`. With `state` `cleared` there is no answer: they dealt with it another way, so don't assume a yes.
- Exit 3 means they haven't answered yet. Run it again, in the background if you can, or go on with work that doesn't depend on it.
- Ask in this session too. If they answer here, clear the question.

## Clean up

As soon as it is settled, end what you sent. A question ends by itself when it is answered through `notify`.

```sh
notify --clear --sender checkout-release
```

`notify --list` shows what is open and `notify --status` what is wrong. If `NOTIFY_SERVER` is not set on this machine, tell the user here instead.
