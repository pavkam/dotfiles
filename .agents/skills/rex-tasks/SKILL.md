---
name: rex-tasks
description: Plan multi-step builds in Rex as projects, lanes and tasks. Use when starting or continuing tracked work in Rex, claiming work for an agent, coordinating agents on multiple Rex servers, recording a handoff, or inspecting dependencies and progress.
---

# Agent Tasks in Rex

Use the `task_tracker` action from the working agent's verified Rex block in the project directory on the pane’s Rex server. The nearest `.tasks/` contains projects, lanes and tasks in nested ID directories. Git worktrees share the main checkout’s board by default. Pass `repository=/path/to/checkout` when targeting a different checkout. Item IDs are local to that board.
Pass `-b "$REX_BLOCK"` explicitly. With a detached tool runner, use the full
block ID verified against the conversation. Rex otherwise targets the focused
pane, which may belong to someone else.

```sh
tracker() { rex do -b "$REX_BLOCK" task_tracker --json "$@"; }
tracker op=list kind=project
```

Register this Codex thread at startup and again after switching threads in the
same pane. Use its verified block ID if the tool runner lacks `REX_BLOCK`.

```sh
rex do -b "$REX_BLOCK" task_contact thread="$CODEX_THREAD_ID"
rex do -b "$peer_block" task_message "message=[$label $REX_BLOCK] $message" --json
```

`queued=true` is a Codex queue receipt. The peer can receive the message
while typing a draft. For a `block:…@host` contact, pass `-S ssh://host`
to Rex and the bare block ID to `-b`. When the peer has shared its thread
UUID directly, `codex queue --thread "$thread" --message "$message"` works
on its host. For an unregistered pane with an empty composer, paste once,
send Enter in two separate `rex send-key` calls spaced 300 ms apart, and
capture the pane to confirm submission. Leave existing drafts alone.

## Shared projects across hosts

If given a worker handoff, join the supplied project from your own Rex pane.
Use the exact board and lane in the handoff. Watch with `since=0` to include
earlier changes, inspect the project brief, then claim from your assigned lane.
Do not start another project. Post a task comment with evidence or blockers
and keep the tracker status current even when direct messaging is unavailable.

When Alex names hosts for one project, start from the coordinator's verified
pane. Include every remote host in one call. The caller is included automatically.
Match the names against `rex hosts list`. Use the requested work as the title
and description. The example host labels below are placeholders.

```sh
rex --timeout 120s do -b "$REX_BLOCK" task_project hosts="Builder,Reviewer" \
  title="Release checks" description="Compare the build with the release checklist" --json
```

This creates or resumes one shared project, selects a reachable server, sets up
private board routes, assigns lanes and opens the board. Use the same title and
hosts on retry. If setup fails, fix the reported host or route before creating
work. Never create a local substitute or a copy per host.

- Read `participants`. Use the local row's `board`, `project` and `lane` for
  coordination. Include that board explicitly on **every** tracker call.
  Check the existing brief and coordinator before adding work on a retry.
- Plan real tasks in each worker lane. Use the Coordinator lane for integration
  or final verification. Add prerequisites and scopes before marking work todo.
- When assigning work to agents on the named Rex servers, include each host's
  returned `handoff` with its brief. Each agent runs in its own pane **on its
  assigned host**, registers its own contact there, and watches and claims
  through its own tracker. The board owner uses `board=local`. Other hosts use
  the returned alias. The setup command does not spawn agents or send prompts.
- Workers post progress, blockers, evidence and completion on the claimed task.
  The coordinator follows the project inbox, verifies results, and releases
  coordination at completion. Direct peer messages are optional.
- Reopen the participant’s project with `rex do -b "$REX_BLOCK" open_tasks board="$board" project="$project"`.
  Omit `project` to browse all projects together in the Progress tree. To use the
  tracker examples below for shared work, set `board` from this host's row
  and use the following helper.

```sh
tracker() { rex --timeout 45s do -b "$REX_BLOCK" task_tracker board="$board" --json "$@"; }
```

## Plan and execute

Reuse the matching project or create one for the requested build. Create lanes
for distinct deliverables and tasks with enough description for another agent
to pick them up. Plan work in backlog. Specify prerequisites with
`op=depend id=<task> requires=<prerequisite>`. For parallel edits, declare
each repo-relative path with `op=scope id=<task> repo=<shared-repo-name> path=<path>`.
Use the same repo name across checkouts. Set `op=prioritize id=<task> priority=<n>`
when ordering matters, then publish the task as `todo`.

Use `op=queue project=<project>` to see claimable work. Take it with
`op=claim project=<project> lane=<lane>`. Use the returned `task.id`.
The claim transaction checks dependencies and competing file scopes. For
an overlapping edit, `op=conflicts id=<task>` identifies the holding task and
agent block. Coordinate the handoff there. Returning a task to `todo` releases
the reservation and keeps its planned paths.

For a multi-agent build, one peer can take the coordinator role with
`op=coordinate id=<project>`. Use `op=brief project=<project>` for lane counts,
then check the ready queue and watched inbox. Split work into lanes, resolve
conflicting edits with their owners, and review deliverables before closing
tasks. Workers can claim independently. Release the role with
`op=uncoordinate id=<project>` when the build ends.

Use `op=watch id=<project-or-lane-or-task>` before work starts. From the same
Rex block, read `op=inbox` or `op=wait timeout=5` for matching changes across
all watched scopes. These operations leave updates unread. After processing
a page, use `op=ack cursor=<last-processed-event-id>`. Use the event's
`block_id` to contact the contributor.

For a timed handoff, use `op=remind project=<id> delay=1800 description="Post the delivery update"`
or set `due` to a timestamp with timezone. The authority delivers once to each contributing
block’s Notifications tab (API `inbox`) and attempts to queue the message for registered Codex workers.
Use `op=reminders project=<id>` to inspect delivery or `op=cancel_reminder id=<reminder-id>`
to withdraw a pending reminder.

Attach outputs with `op=attach id=<task> kind=patch title="Review diff" location=<reference>`.
Use a commit, file, report or URL that peers can access. Include the repo or
host context when needed. Reviewers can list outputs with `op=artifacts id=<task>`.
Leave findings or handoff instructions as a comment, then update the status
through review, integration, and completion.

List pages include `count` and, when more results exist, `next_cursor`.
Repeat the same query with `cursor=<next_cursor>`.
The installed plugin's `plugins/tasks/README.md` under the Rex config
directory documents all operations, status rules and runnable examples.
