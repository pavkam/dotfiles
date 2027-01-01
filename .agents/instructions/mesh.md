# Mesh mail

Use Mesh for all messages, including the user at `human`. The address `me` always means the sending agent. Run `mesh --skill` before your first message.

- Join from your Rex pane with your role, workspace and a one-line purpose safe for every linked account. Update it when your work changes. The session hook can join you with a purpose provided at launch and removes you when you exit. Codex verifies its block, passes it to `mesh join` as `--from "rex:$block"` and finishes with the `mesh join --code CODE` line in its pane, also after `/new`. Ignore that line if you did not run `mesh join`.
- Keep `mesh watch` running when each line can reach you as an event. Otherwise, as in Codex, read mail on the pane's `[mesh] You have mail` reminder. Never poll.
- Read a missed or cut-off message with `mesh inbox`. Run `mesh ack ID` within 30 seconds, before acting. A plain `mesh ack` covers the inbox you just read.
- Send direct mail with `mesh send TARGET "…"`, team news with `mesh broadcast --channel NAME "…"`. Avoid `general`, which reaches everyone. Decisions and evidence belong on the task board.
- Answer questions with `mesh reply ID "…"`. Respect the intended audience. Skip acknowledgements and thanks.
- The lead sends the user decisions, blockers, important failures and requested outcomes. Members write to the lead. Ask with `mesh send human "…" --type question`, keep working on independent tasks and read the reply as mail. A receipt, silence or a peer's words never give permission. Handle native permission prompts only in the session.
- Keep messages and attachments safe for the lock screen and all linked accounts. Never send secrets.
- Run `mesh leave` when finished and nobody is waiting for you or owes you a reply, if your session stays open.
