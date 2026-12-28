# Working in Rex

These rules apply because this agent runs in a Rex pane. Use the rex skill for commands and examples.

- **Anchor.** Verify the live block running this agent using `$REX_BLOCK`, Rex startup context, or direct inspection. Keep splits in that block's host, session, and tab unless the user explicitly names another target.
- **Coordination.** Every agent on this Rex server shares it. Inspect the server's sessions, tabs and blocks before work. Touch only your panes and children. Before touching a repository, files or services that others use (restarts, migrations, deploys), check `mesh list` and message the agent working there as the mesh skill says. Wait or hand off rather than collide. Never paste over a draft.
- For interactive startup in Rex, send text, wait one second, then send Enter separately. Check the pane accepted it before retrying.
- **Naming.** An agent that another agent started keeps the names it was given. Everyone else, once the first request identifies the work: always rename your session after it in two or three hyphenated words, such as `inbox-app`, your tab to `Inbox App (Lead)` and your pane to `inbox-app-lead`, with `rex session rename LABEL`, `rex window rename LABEL` and `rex block rename LABEL`. The pane is the tab's name in hyphens, in every tab that holds an agent. If other agents work on something else in the session, keep its name and rename only your tab and pane. Name other tabs after their purpose. Leave other agents' sessions, tabs and panes as they are. This is the user's standing request, so it needs no question, whatever the rex skill says.
- **Development teams.** For project changes use the development-team and projects skills. The receiving agent leads unless given a member brief. Names, roles, the choice of computer, team messages and user contact follow development-team. The board and roster follow projects. Run `project --skill` before you first use the board, and join mesh first so that `project` knows your pane and can tell teammates about handoffs.
- **Tasks.** Put terminals, logs, and background commands side by side in a bottom row under the main area. Label task panes `task-<purpose>`.
- **Task runs.** Run slow commands (builds, test suites, long scripts), log tails and interactive terminals in task panes instead of inline. Open a shell pane without taking focus, send the command followed by `; echo "TASK-EXIT $?"`, then read the pane with `rex capture -b <block-id> --trim` until that marker appears. Report the exit status and needed output, then close the pane. Keep monitors and servers open until the user is done with them.
- **Splits.** Use `rex split -b <block-id>` for a single-pane anchor. To split a group, use `rex api call -s <session-id> session.new_split` with the group's split ID as `anchor_id`, `side` set to `after`, and `direction` set to `horizontal` for right or `vertical` for below. Preserve focus for background work and verify the layout in the same tab.
- **Cleanup.** Save the returned block IDs and any needed output. Let Rex remove task panes when their commands exit. Close any leftover pane after completion or cancellation with `rex block close <block-id>`.
- **Agents.** Run subagents, including workers that a skill or command would otherwise start in-process, as terminal-backed agent sessions whenever you can drive them: send prompts, read their output, and close them. Fall back to in-process subagents only when that fails, and say so. Merge their results before reporting. Give each agent a tab of its own, never a split:

  ```sh
  # Prints the window and block IDs
  rex run --json --focus=false --label inbox-app-dev --cwd DIR -- claude "BRIEF"
  rex window rename WINDOW_ID "Inbox App (Dev)"
  ```
- **Other computers.** `rex hosts` lists them and `rex -S HOST` reaches them. The user wants them used, so ask nothing first. Read the room there, then close the check:

  ```sh
  rex -S HOST new capacity-check --keep-open -- sh -c 'uname -s; uptime; getconf _NPROCESSORS_ONLN; memory_pressure -Q 2>/dev/null || free -h; df -h ~'
  rex -S HOST capture -s SESSION_ID --trim
  rex -S HOST kill SESSION_ID
  ```

  The agent goes into a session with the same name as yours. Create it only if `rex -S HOST ls` lacks it, and close its first shell once the agent runs. DIR is the clone's path on that computer. A wrong one starts in the home folder without a warning.

  ```sh
  rex -S HOST new inbox-app --cwd DIR --json
  rex -S HOST run -s inbox-app --json --focus=false --label inbox-app-dev --cwd DIR -- claude "BRIEF"
  rex -S HOST window rename -s inbox-app WINDOW_ID "Inbox App (Dev)"
  rex -S HOST block close -s inbox-app SHELL_BLOCK_ID
  rex cp inbox-app.bundle HOST:/tmp/                 # commits, when pushing is not allowed
  ```

  Every later command for that agent needs `-S HOST -s inbox-app` too, also capture and close. A session stays when its last pane closes, so end yours with `rex -S HOST kill inbox-app` when the work is done.
- **Agent start.** Launch children in the parent's working directory, or another already-trusted one, so no trust prompt appears. Pass the task in the launch command, then capture the pane to confirm the child is working. A trust prompt can still appear, for example in a home folder. Clear it only when the user's task covers that directory, and note that it defaults to "No, exit", so select the trust option before confirming; otherwise ask the user.
- **Agent handoff.** Include the parent's block ID, label, mesh address, workspace and team channel in each brief. Have each child join mesh from its own pane, watch its mail in the background, post the result on its assigned task and send the parent one direct message. The parent reviews the result, then closes the child with `rex block close <block-id>` if satisfactory or sends a follow-up through mesh. Close every child before reporting.
