# Agent Tasks

Press **Ctrl+Space**, then **T**, or choose **Toggle Agent Tasks** from the Rex
palette. The **Progress** tab shows the expanded tree, with lanes under each project
and tasks under each lane. The bars beneath projects count completed lanes. The bars beneath
lanes count closed tasks. Task icons show workflow status.

**Timeline** follows agent contributions, newest first, grouped by UTC day.
Open it on the board for all projects, or inside a project, lane or task to
follow that work. Each entry names the agent, what they did, and the record
title at the time. Parallel tracks in wide panes connect successive claimants.
A review or completion by another agent also identifies who claimed the work.
Comments, shared artifacts, file scopes, prerequisites and coordinator changes
provide the handoff context. Direct Codex messages stay in their threads.

Use **Ctrl+G** on an entry to follow that agent’s Rex block across pages.
Press it again to show everyone. **Enter** opens the original audit event;
**Ctrl+Enter** opens the work item. **Ctrl+N / Ctrl+P** page back and forward
through time. History includes automatic status and progress rollups.

**Ready** lists tasks that can be claimed now, highest priority first. **Inbox**
lists unread changes to projects, lanes and tasks watched by the originating
Rex block. **Ctrl+W** toggles a watch on the selected tree row or open record.
In Inbox, **Enter** opens the change, **Ctrl+Enter** opens the affected record
and **Ctrl+K** confirms marking updates through the selection as read.

Use **↑ / ↓** to select a row. The bottom of the pane shows its description,
recent comments and recent changes. **← / →** fold or expand a branch and move
between parents and children. Clicking a disclosure arrow also folds the branch.
**Enter** opens the full record in a focused pane below the selection. Details
shows the description, status or progress,
contributor block IDs and recent activity. Wide panes show comments beside history.
In smaller panes the sections stack and scroll together. Click a tab or press **Tab** to see
related items, comments, prerequisites or history below the record title.
Opening a related record creates a child pane of its own. **Esc** closes the detail
pane. The parent keeps its selection, page, and filter. **Ctrl+O** comments on the selection.

History shows the item, change, UTC time and agent in a sortable table.
Click a heading to sort the current page, or use **Ctrl+T** to cycle columns
and **Ctrl+B** to reverse the order. **Enter** opens the full timestamp,
contributor block and field changes in a pane below History. Task records have
**File scopes** and **Conflicts** tabs for planned paths and the work holding them.
**Artifacts** lists deliverables on a project, lane or task. Opening an artifact
shows its reference, author, block and notes.

Type to filter the current page. **Esc** clears an active filter first.
**Ctrl+P / Ctrl+N** change pages. Continuation pages show the parent project
and lane above their children. The open view refreshes every two seconds.

## Plan and claim work

Run from the agent's Rex pane. The action records the full target block ID
and its label on writes. Supply `agent=...` for a more descriptive name.
When using a detached runner, explicitly target the verified agent pane.

```sh
tracker() { rex do -b "$REX_BLOCK" task_tracker --json "$@"; }
project=$(tracker op=create kind=project title="Search" color='#4DB6AC' icon='◈' | jq -r .id)
lane=$(tracker op=create kind=lane parent="$project" title="Indexing" | jq -r .id)
build=$(tracker op=create kind=task parent="$lane" title="Build index" status=backlog | jq -r .id)
check=$(tracker op=create kind=task parent="$lane" title="Verify index" | jq -r .id)
tracker op=scope id="$build" repo=search path=src/index
tracker op=prioritize id="$build" priority=10
tracker op=depend id="$check" requires="$build"
tracker op=update id="$build" status=todo
tracker op=update id="$check" status=todo

tracker op=queue project="$project" lane="$lane"
tracker op=claim project="$project" lane="$lane" agent=builder
tracker op=attach id="$build" kind=file title="Index implementation" location=src/index
tracker op=create kind=comment parent="$build" description="Index built. Corpus checks passed."
tracker op=update id="$build" status=done
tracker op=list kind=task lane="$lane" status=todo
```

Use `--args @file.json` or `--args -` with `rex do` for a structured request,
including multiline descriptions. Item IDs are positive integers. Edits to
shared work record the originating agent and Rex block. Subscriptions and
acknowledgements belong to the caller's block.

| Operation | Arguments and result |
| --- | --- |
| `create` | `kind=project\|lane\|task\|comment`. A lane takes a project `parent`, a task takes a lane, and a comment takes a project, lane or task. Work items require `title`. A comment requires its body in `description`. |
| `get`, `update` | `id`. Update any combination of `title`, `description`, `color` (#RRGGBB), `icon`, or the task's `status` and `superseded_by`. Pass the last observed `version` to detect intervening changes. |
| `list` | Required `kind`, optional `project`, `lane`, `parent`, effective `status`, `limit` and `cursor`. |
| `claim` | Required `project`, optional `lane`. Takes the highest-priority eligible todo task (oldest ID on a tie), sets it in progress and records its owner. Returns `claimed` and, on success, `task`. Returning a task to todo or backlog clears its claim. |
| `queue` | Required `project`, optional `lane`, `limit`, `cursor`, `revision`. Returns claimable tasks in claim order. Pass the first page’s revision on later pages for a consistent traversal. A revision mismatch asks the caller to restart. |
| `prioritize` | Task `id`, signed 32-bit integer `priority`, optional `version`. The default is zero. |
| `scope`, `unscope` | Task `id`, `repo`, `path`, optional `version`. Declare or remove a repo-relative path. Returns the task and its updated version. |
| `scopes`, `conflicts` | Task `id` and optional paging. Lists its declarations or the overlapping reservations, including the task, owner and Rex block to contact. |
| `coordinate`, `uncoordinate` | Project `id`, optional `version`. Register or release the coordinator. A takeover requires the current project version. Taking the role watches the project. |
| `brief` | Required `project`, optional paging. Returns coordinator contact, project version and per-lane counts by effective task status. Use `queue` for file-aware availability. |
| `watch`, `unwatch` | Item `id` for a project, lane or task. A new watch defaults to future changes. With `watch`, pass an optional `since` event ID (zero for full replay). Retrying preserves the original starting point. |
| `watches`, `inbox` | Optional paging. Lists this block’s subscriptions or unread matching events, oldest first. Overlapping subscriptions deliver each event once. |
| `wait` | Same result as `inbox`, plus `timed_out`. Waits for matching unread changes up to `timeout` seconds (0–60, default 15). |
| `ack` | `cursor` is the last processed inbox event ID. Marks matching events through that ID as read for this block. Retrying is safe. |
| `attach` | Item `id`, `location`, optional `title`, `kind`, `description`, `version`. The same item and location identify an artifact. Identical writes keep its ID, author and version. Changed metadata records an attributed edit. |
| `artifacts`, `detach` | List with `id` and optional paging. Detach with the owning item’s `id`, the `artifact` ID and optional item `version`. The audit history retains the reference. |
| `depend`, `undepend` | `id` is the waiting item. `requires` is its prerequisite. Link two tasks or two projects. Adding or removing the same edge twice is safe. |
| `dependencies` | `id`, optional `limit`, `cursor`. Lists direct and inherited prerequisites with their satisfaction and current state. |
| `history` | Optional `id`, `limit`, `cursor`. Project and lane histories include their descendants. A task history includes its comments. Omit the ID for all changes. |
| `timeline` | Optional scope `id`, `limit`, `cursor` and `actor_event`. Pass an event ID in `actor_event` to follow its originating block across pages. Entries include the subject, actor, summary, excerpt and source event ID. |
| `event` | History entry `id`. Returns that change, its timestamp, agent and originating block. |
| `revision` | Returns the most recent committed event ID. |
| `screen` | Optional item `id`, `tab`, `limit`, `cursor`. Root tabs are `tree`, `history`, `timeline`, `inbox`, and `ready`. Record tabs include `details`, `work`, `comments`, `dependencies`, `history`, `timeline`, `artifacts`, `scopes`, and `conflicts` where applicable. Timeline accepts the same `actor_event` filter as the API. The root `tree` tab returns rows in outline order plus ancestor `context` on continuation pages. Pass `folded` as comma-separated branch IDs to hide their descendants. On the same view, pass the last `revision` as `since` and any `watch_revision` as `since_watch` to detect both public and private changes. |
| `delete` | Project `id`, optional `version`. Archives the project and its descendants, and releases dependencies on the deleted work. History remains readable by ID. |

Use the returned `next_cursor` verbatim as the next request’s `cursor`. Work and prerequisites are oldest first. Comments
and history are newest first. Pages contain `count`, an `items` array on
nonempty pages, and `next_cursor` when more results exist. The default limit is
30 and the maximum is 100. Read `.items // []` in jq. Each request sees one
committed snapshot. Check `op=revision` or reload the first page for newer changes.

## Working with peers

A single worker can claim and complete tasks directly. When a build spans lanes,
a peer can run `coordinate id=<project>` and own integration. The coordinator
uses `brief` to find blocked work and reviews, `queue` for the next dispatch, and
the project inbox for handoffs. Agents still choose and claim work atomically.
At handoff, read `get id=<project>`, contact the recorded coordinator and use
its project version for a deliberate takeover. Releasing the role keeps the
watch until the agent unsubscribes.

Within a priority, the oldest eligible task goes first. If lower-priority
work keeps getting passed over, use `prioritize` with its current task
version and leave a comment explaining the change.

**File ownership.** Use the same case-insensitive repository label across clones
and projects, and literal, case-sensitive POSIX paths. A path covers itself
and its descendants; `src/api` and `src/api2` are independent. Use `.` for the
whole repo. Declare paths before publishing a task to `todo`. A claim reserves
its paths while the task is in progress, under review, integrating, or manually
blocked with an owner. A new unmet prerequisite preserves an active reservation.
A conflicting declaration on already active work rolls back. When an agent
leaves, check its block and working changes, attach any patch or commit, then
return the task to `todo` for a new claim. Returning or closing the task releases
the reservation. Reservations coordinate tracker participants. Other tools
can still edit the files.

A task in another project can hold a path your task needs. Use `conflicts`
to find the holder and watch that task to receive its release event. If you
only watch your own project, recheck `queue` when a wait times out.

**Change delivery.** A watch follows descendants, comments, status rollups and
artifact edits. Each block has its own durable read position. Reads and timeouts
leave it untouched. A restarted client in the same block resumes automatically;
a replacement block can subscribe with `since=<last processed event ID>`.
For a longer wait, allow enough time on the calling CLI, for example
`rex --timeout 30s do -b "$REX_BLOCK" task_tracker op=wait timeout=15 --json`.
Process events in order, then acknowledge the last processed ID. The coordinator
can contact the event’s originating block for an immediate decision.

**Deliverables.** Attach a reference to an accessible file, patch, commit, report
or URL. Include the repository, host or worktree in the description when needed.
The tracker stores the reference and authorship. Files stay at their original
location. Review the actual output before marking the task done.

## Work across Rex servers

Start on the coordinating machine. Pick the remote labels from `rex hosts list`.
The calling machine is already included. For example, with two saved SSH hosts
named Builder and Reviewer, run

```sh
rex --timeout 120s do -b "$REX_BLOCK" task_project hosts="Builder,Reviewer" \
  title="Release checks" description="Compare the build with the release checklist" --json
```

The command opens the shared board and returns one project ID, the server
holding its database, and a `participants` list. Each row gives that host's
board name, project and lane. Give each remote agent its `handoff` and work brief.
The action leaves agent startup and messaging to the coordinator.
Pass `open=false` to skip the viewer. Repeating the same title and hosts
reuses the project and lanes, preserves an existing coordinator and keeps an
open board visible. Use a distinct title for a new project.

Rex Tasks must be installed on each server. The caller needs noninteractive SSH
access to the selected hosts, and all participants must be able to reach one
of those hosts over SSH with verified host keys. The command checks the Rex
server identities and tries eligible hosts in alphabetical order. An existing
project stays on its original host. If no common route works, setup stops
before creating a project. It never falls back to a private local project.

Setup adds missing board aliases to the participating workers' private
`${XDG_CONFIG_HOME:-~/.config}/rex/task-boards.json` and preserves existing
routes. The host that owns the database uses `board=local`. Use the returned
board on every call from each agent's own Rex pane. Workers claim tasks from
their assigned lane and post comments, blockers and results on those tasks.
The coordinator watches the project inbox and uses `op=brief` to follow progress.

### Optional manual routing

For an existing board you can define aliases yourself. For example,
a worker reachable as `build-worker` can use the `shared` board on `plan-host`.

```json
{
  "origin": "build-worker",
  "boards": { "shared": "plan-host" }
}
```

Use distinct origin aliases that peers can resolve in their SSH config. Verify
the authority's host key and set up noninteractive SSH access. To use a dedicated
SSH config, set the optional top-level `ssh_config` to its absolute or `~/` path.
The SSH account on the authority needs Python 3.9+, the installed plugin, and
the same Rex state directory as the account running the project's local board.
All participants with SSH access to that account can edit its boards.
On the authority use the usual local tracker. On a worker, select the board
on each call, including when opening a viewer.

```sh
tracker() { rex --timeout 30s do -b "$REX_BLOCK" task_tracker board=shared --json "$@"; }
tracker op=list kind=project
tracker op=queue project=1
tracker op=claim project=1
rex do -b "$REX_BLOCK" open_tasks board=shared
```

Claims, file reservations, subscriptions, revisions and history all use the
authority's SQLite transaction. Each board has its own item IDs and cursors.
The viewer keeps the board when it opens a record, event or artifact.
Omitting `board` selects the local store. A failed SSH request returns an
error. If the connection broke during a write, check its outcome before retrying.
For a long poll, give the Rex CLI more time than the requested wait plus SSH setup.
An artifact path still refers to the host or worktree where its author put it.

### Send a message to a peer

A Codex agent registers its thread against its own Rex block on startup and
after switching threads. Use the verified block ID when running detached.

```sh
rex do -b "$REX_BLOCK" task_contact thread="$CODEX_THREAD_ID"
rex do -b "$peer_block" task_message "message=[$label $REX_BLOCK] Ready for review" --json
```

The action returns a queue receipt and leaves the receiver's draft intact.
Across servers, contacts are written as `block:<uuid>@<ssh-alias>`. For a
contact at `build-worker`, run the action on that worker's Rex server.

```sh
rex -S ssh://build-worker do -b "$peer_block" task_message "message=[$label $REX_BLOCK] Ready for review" --json
```

Here `peer_block` is the bare `block:<uuid>`. Both hosts need the Tasks actions
loaded, and the receiving host needs a Codex CLI with `codex queue`. Registration
belongs to the running Codex process. Starting a new process in an old pane
requires fresh registration. A queue receipt confirms submission. The recipient
can acknowledge or answer separately.

## Status and completion

Tasks start in `backlog`. The writable statuses are `backlog`, `todo`,
`blocked`, `in progress`, `in review`, `integrating`, `done`, `cancelled`
and `superseded`. The API also accepts `superseeded`. Superseding requires
another task's ID in `superseded_by` in the same write. Cycles, including
cycles across project and task dependencies, roll back the whole change.

An unfinished task with an unsatisfied prerequisite gets the effective status
`unmet prerequisites`. Its requested workflow status resumes when those inputs
clear. Manual `blocked` covers a blocker that an agent needs to clear.
A done task satisfies a dependency. A cancelled prerequisite holds its
dependents until the edge is removed. A superseded prerequisite follows its
replacement. Project prerequisites apply to every task in the waiting project.

A nonempty lane completes when all its tasks are done, cancelled or superseded.
A nonempty project completes when every lane is complete and its project
prerequisites are satisfied. Adding or reopening work updates the totals.
Claims, state transitions, comments, edits and deletion retain the timestamp,
actor, Rex block and field changes in the same transaction.

Python 3.9+ stores the board on the Rex host at
`${XDG_STATE_HOME:-~/.local/state}/rex/tasks.sqlite3`. The database stays
local to that host across Rex restarts. Use the recorded block ID with
`rex block inspect <block-id> --json` to locate a contributor's live pane.
