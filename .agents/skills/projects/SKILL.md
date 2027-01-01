---
name: projects
description: Start or resume a Rex project, organize lanes, coordinate a development team, register a member, review work and recover stalled handoffs on one shared task board, with the project command.
allowed-tools: Bash(project:*)
---

# Agent Tasks in Rex

Use `project` for the board and `mesh` for messages. Every command prints one line of JSON without empty fields, and `project COMMAND --help` lists the options. An error is `{"error": "…"}` with exit code 2. Add `--human` to any command, before or after it, for readable text instead (errors on stderr). `--json` is accepted and changes nothing.

- **Join mesh first.** Mesh then proves which pane is yours, also in Codex, which can inherit another pane's block. Without mesh the board trusts `REX_BLOCK` and nobody hears about your handoffs.
- **The board** is the one of the folder you run the command in. Use `--repository DIR` for another. `project list` also shows the projects for this repository on your other computers. Their IDs read `12@hub`. Use them as they are, in every command.
- **Handoffs tell people.** `join`, team role changes, `ask`, `answer`, `submit`, `review`, `move` and `finish` send one mesh message to whoever has to know: for a task in a lane that has a lead, that lane lead, and otherwise the project lead. `told` in the reply lists them. Don't send the same news again. Tell anyone listed as `not sent` yourself, or your lead when they left. The board sends task assignments and decisions separately in the background.

## Commands

```sh
# Everyone
project list                                   # open projects, --all for finished ones
project show ID                                # a project with lanes, team and mesh addresses, or a task with comments and evidence
project tasks PROJECT --lane LANE              # unfinished tasks
project comment ID "Approach: rebuild in place"

# Lead
project create "Search indexing" --description "Why and what" --wip 1    # starts a team that you lead
project lane PROJECT "Index"                   # --lead TARGET hands the lane to a Mesh agent
project task LANE "Build index" --description - --path search:src/index --needs ID --ready
project assign PROJECT MEMBER reviewer         # builder, reviewer, ux or remove, --lane to restrict
project assign TASK TARGET                     # a Mesh name or address, including human. Use --anyone to clear
project assign LANE TARGET                     # names the lead of a lane. --anyone clears it
project merge TARGET SOURCE …  [--join-lanes]  # moves whole projects into TARGET, with the IDs of their work
project merge-lanes TARGET_LANE SOURCE_LANE …  # merges lanes of one project
project compact PROJECT --dry-run              # then without --dry-run: drops comments and history, keeps work and results
project edit TASK --needs ID --priority 5      # change a plan
project team PROJECT --wip 2                   # start team mode on a project, or resize it
project answer QUESTION "Keep it. Resume."
project escalate TASK --text "What should the exported file be called?"
project task LANE "Choose a location" --text "Which folder should hold the exports?"
project move TASK integrating                  # after the review, then merge and test, then done
project finish PROJECT                         # releases the team

# Builder, or the lead when building
project join PROJECT                           # members only
project claim PROJECT                          # the next task you can work on
project claim PROJECT --task TASK              # a task assigned to you
project ask TASK "Keep the old index? I recommend yes."
project move TASK blocked                      # tells the lead. "in progress" resumes, todo returns the claim
project submit TASK COMMIT --evidence "Index tests passed"

# Reviewer
project review TASK VERSION -                  # findings from standard input, for exactly that version

# Follow a project
project wait PROJECT                           # in the background, ends with the next unread changes, also your own
project ack PROJECT EVENT                      # the last one you handled. Do this before you wait again
project api OPERATION key=value …              # recover, remind, history, search, ttl and the rest

# Screenshots and other images, on any item
project attach TASK shot.png                   # PNG, JPEG, GIF, WebP, BMP, TIFF, HEIC up to 20 MiB, --description "what it shows"
project attach TASK --clipboard                # the image on this computer's clipboard
project attachment ARTIFACT --output /tmp/a.png  # save an image from project show, then look at the file
```

The [board guide](~/.config/rex/plugins/tasks/README.md) has every operation, field and status rule.

## Images as evidence

Attach a screenshot of what you saw or built with `project attach TASK shot.png --description "Error after the change"`. The board keeps the bytes, so the lead and reviewers on any computer can open them in the viewer, and you can look at one with `project attachment ARTIFACT --output /tmp/shot.png`. `project show` lists images with their name and size. Only images are uploaded, never SVGs. For a commit, patch or report use `project submit` with its location.

## Find the work

The board holds claims, questions, decisions and evidence. Messages follow the mesh skill. A mesh role is self-described and grants no board permissions.

- Linked worktrees normally share the main checkout’s board. Elsewhere the nearest board counts. IDs belong to one board.
- **Given a handoff** — keep its host, board, repository, project and lane. Read the brief and relevant history. On a managed team, join from your own pane and wait for the lead's assignment. On an ordinary board, watch the supplied project and follow the existing handoff. Never bootstrap another project or assume a role from a label.
- **Leading** — reuse the matching project. Check its brief, owners, pending questions and worktrees before changing anything. Contact any existing lead. For a new development team, choose the mode before claims, as described under **Run a team**. Preserve open projects and solo boards unless intentionally adopting team rules. A project with live claims needs a coordinated handoff first.
- **Across computers** — a project stays on the board where it started, and agents anywhere work on it from their own clone. Never start a second one for the same work. Give a new agent the ID with its computer, as in `12@hub`. Reply to an assignment or question from `project@HOST` with `mesh reply` and the message ID. An assignment reply becomes a comment. A decision reply hands work back to the lead. When a board is unreachable, wait, and check it before repeating a change. Never fork a local board to bypass an outage.

## Run a team

The development-team skill sets roles, review and who talks to whom. The lead owns scope and priorities, decides and integrates. The project shows the roster with roles, lanes, current tasks and the mesh address of everyone who runs. Join again after a rename. Remove departed members after resolving claims.

- Team mode holds a task and its builder until the reviews are recorded. Use it when changes are reviewed before they land. When review follows in bulk after landing, use an ordinary project with a coordinator: the lead closes a task when it has landed, and testing is a task of its own. Changes that the development-team skill wants read first wait for a reviewer's comment on the task.
- In team mode, start with one work slot for serial work or a lead building with reviewers. Add a slot per independent builder only when scopes, review capacity and integration order allow it. Keep one active claim per builder. Review, integration and owned blocks retain slots and paths.
- Plan in backlog. Use lanes for deliverables or specializations, prerequisites for ordering, shared repository labels and relative paths for edit boundaries. Publish ready tasks only after these are set. Assign members by the number in their join message, after checking that you started them. Restrict specialists to their lane. Reviewers work on submissions without claiming them.
- Claim atomically and check the returned task before editing. A ready list is a snapshot. On an empty queue, check the reason, dependencies, conflicting owners and the brief. Report new work to the lead for triage. Log decisions and evidence as task comments.
- Ask the lead on the active task. Include a recommendation and impact. Pause with **Blocked** only when needed. The lead answers routine questions on the board and names who resumes. Keep moving on independent work.
- When work needs the user, the lead runs `project escalate TASK`. Add `--question ID` to link an open member question. For a standalone decision use `project task LANE TITLE` with the same question flags. Both put the task in **Needs decision**. Respect user holds and exhausted return limits. Never bypass them by requeueing or replacing the task.
- Group related questions in one `--questions` JSON array. Give each a clear `prompt`, including your recommendation and its impact when helpful. Use `single` for one answer, `multiple` for one or more, and `text` for a written answer. Give choices distinct labels in `options`. Set `allow_other` to true to offer a write-in. Reserve `--text PROMPT` for one genuinely open question. The user must answer every question in the set.

```sh
project escalate TASK --questions - <<'JSON'
[
  {"type":"single","prompt":"Which export format? PNG keeps transparency.","options":["PNG","JPEG","SVG"]},
  {"type":"multiple","prompt":"Which pages should be included?","options":["Cover","Notes","Index"],"allow_other":true},
  {"type":"text","prompt":"What should the file be called?"}
]
JSON
```

- Needs decision asks `human` through Mesh by default. Use `--assign TARGET` on task creation or escalation to ask a specific agent. A single choice with up to six short options gets buttons. Grouped questions take one written reply.
- A decision returns work to the lead. Read the decision comment in `project show TASK`. Check `mesh_reply.text` for a written reply and `decision_answers` for structured answers. Check whether the task is assigned or queued for the lead, and confirm the previous writer has stopped before editing or redistributing. Treat earlier submissions as historical.
- Attach an immutable commit, patch or report and test evidence. In team mode submit for review, freeze the output and have an independent reviewer record findings against that exact task version. Assign UX review to the affected lanes, or across the project when every task needs it. For rework return to progress, attach fresh evidence and repeat review on the new version. Only the lead integrates, checks the combined result and closes.

## Merge, compact and delegate

- **Merge** instead of duplicating work. `project merge` moves every lane, task, comment and artifact of each source project under the target and keeps their IDs. The source project is removed and its description becomes a comment of the target. `--join-lanes` folds a source lane into the target lane with the same title, ignoring case. `project merge-lanes` does the same for lanes of one project. Both refuse, and change nothing, while the source has a team, a coordinator, open reminders or claimed tasks. Run `project finish` or release the claims first. Read `show` of the target afterwards.
- **Compact** a finished project before you archive it. It keeps the lanes, tasks and their artifacts (for a closed task without one, its last comment) and throws away all other comments, the history, dependencies, watches, reminders and team state. It cannot be undone, so read the counts of `--dry-run` first. It refuses while the project has a team, a coordinator or claimed tasks.
- **Delegate a lane** with `project lane PROJECT "Title" --lead TARGET` or `project assign LANE TARGET`. The lane lead hears questions, submissions and reviews of that lane instead of the project lead. In a team it answers questions, moves tasks, and staffs its lane with `project assign PROJECT MEMBER ROLE --lane LANE`. Only the project lead integrates, closes reviewed work, and finishes the project. The project lead still hears about blocked tasks, escalations and decisions. As a lane lead, answer with `project answer`, and send what only the project lead can do to the project lead.

## Keep moving

Handoffs reach you through mesh. Wait on the project in the background for the rest. After a message, check-in or wait, inspect the roster, decisions, lead queue, reviews, capacity and ready work. Process pages in order and acknowledge only processed events in this project. Acknowledging a notice leaves decisions outstanding. Look at history on resume. A pane notice can be delayed or lost.

**Time limits.** A task may stay in progress, in review or blocked by an agent for one hour each, unless its project or lane sets another limit. Then the board tells the owner, 10 minutes later the lead, and 10 minutes after that it reopens the task and frees the claim. That spends a return. On the last one the task goes to Needs decision and keeps its claim. Comments don't stop the clock. Finish, submit or return the task, or have the lead raise the limit before long work. When your claim expires, stop writing, keep your changes and claim the task again.

Dispatch eligible work, answer questions, unblock prerequisites or integrate a submission before waiting again. If a slot is held without progress, check the pane, last contribution and working tree. Contact the owner. Preserve partial changes and confirm the old writer has stopped before returning a claim and reassigning it. Recheck cross-project file holders even without a new local event.

For a missing lead, verify the departure or agreed handoff. A fresh lead pane recovers with a current project version and a recorded reason. Reconcile the roster, active claims, open decisions and artifacts before proceeding. Never run two leads. Finish only after verification and cleanup, or report a concrete external blocker with its owner and resume condition. Release coordination and watches when finished.
