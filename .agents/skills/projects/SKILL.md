---
name: projects
description: Start or resume a Rex project, organize lanes, coordinate a development team, register a member, review work and recover stalled handoffs on one shared task board.
---

# Agent Tasks in Rex

Use the installed [board guide](~/.config/rex/plugins/tasks/README.md) for action names, fields, status rules and examples. Verify your live session and full block ID against the conversation and process. Target them explicitly. A detached runner can inherit someone else's block.

## Find the work

Join `mesh` from your verified endpoint. Use it for direct handoffs, questions and coordination across hosts. Check the full block and workspace in `mesh list --json` before sending. Use the board for claims, decisions and evidence. A mesh role is self-described and grants no board permissions.

- Resolve the repository from the working pane. Linked worktrees normally share the main checkout’s board. Elsewhere use the nearest board. IDs belong to one board.
- **Given a handoff** — keep its host, board, repository, project and lane. Read the brief and relevant history. On a managed team, join from your own pane and wait for the lead's assignment. On an ordinary board, watch the supplied project and follow the existing handoff. Never bootstrap another project or assume a role from a label.
- **Leading** — reuse the matching project. Check its brief, owners, pending questions and worktrees before changing anything. Contact any existing lead. For a new development team, start team mode before claims. Preserve open projects and solo boards unless intentionally adopting team rules. A project with live claims needs a coordinated handoff first.
- **Across hosts** — use the existing master or named route. For named hosts without a master, use shared project setup once from the coordinator, reuse the same title and participants on retry and pass each participant its own route and lane. Launch agents separately. A read-only replica cannot accept writes. Recheck uncertain writes on the authority before retrying. Never fork a local board to bypass an outage.

## Run a team

The agent receiving the user's request leads. Use the development-team skill for staffing and independent review. The lead alone speaks to the user, owns scope and priorities, makes decisions and integrates. Keep one roster of names, full block IDs including hosts, roles, lanes and current tasks. Verify live programs before messaging. Refresh registration after a rename. Remove departed members after resolving claims.

- Start with one work slot for serial work or a lead building with reviewers. Add a slot per independent builder only when scopes, review capacity and integration order allow it. Keep one active claim per builder. Review, integration and owned blocks retain slots and paths.
- Plan in backlog. Use lanes for deliverables or specializations, prerequisites for ordering, shared repository labels and relative paths for edit boundaries. Publish ready tasks only after these are set. Assign members by their registration number after verifying their block. Restrict specialists to their lane. Reviewers work on submissions without claiming them.
- Claim atomically and check the returned task before editing. A ready list is a snapshot. On an empty queue, check the reason, dependencies, conflicting owners and the brief. Report new work to the lead for triage. Log decisions and evidence as task comments.
- Ask the lead on the active task. Include a recommendation and impact. Pause with **Blocked** only when needed. The lead answers routine questions on the board and names who resumes. Keep moving on independent work.
- Only the lead escalates to the user. Mark the affected task **Needs decision** and link the member question if applicable. Create a separate decision task for a standalone question. Put the choice, recommendation and impact in the question. Respect user holds and exhausted return limits. Never bypass them by requeueing or replacing the task.
- A user answer returns work to the lead. Read the decision comment, check whether the task is assigned or queued for the lead, and confirm the previous writer has stopped before editing or redistributing. Treat earlier submissions as historical.
- Attach an immutable commit, patch or report and test evidence. Submit for review, freeze the output and have an independent reviewer record findings against that exact task version. Assign UX review to the affected lanes, or across the project when every task needs it. For rework return to progress, attach fresh evidence and repeat review on the new version. Only the lead integrates, checks the combined result and closes.

## Keep moving

After a check-in, handoff or bounded wait, inspect the roster, decisions, lead queue, reviews, capacity and ready work. Process pages in order and acknowledge only processed events in this project. Acknowledging a notice leaves decisions outstanding. Look at history on resume. A pane notice can be delayed or lost.

Dispatch eligible work, answer questions, unblock prerequisites or integrate a submission before waiting again. If a slot is held without progress, check the pane, last contribution and working tree. Contact the owner. A timeout alone never releases work. Preserve partial changes and confirm the old writer has stopped before returning a claim and reassigning it. Recheck cross-project file holders even without a new local event.

For a missing lead, verify the departure or agreed handoff. A fresh lead pane recovers with a current project version and a recorded reason. Reconcile the roster, active claims, open decisions and artifacts before proceeding. Never run two leads. Finish only after verification and cleanup, or report a concrete external blocker with its owner and resume condition. Release coordination and watches when finished.
