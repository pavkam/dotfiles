# Agent Tasks

Press **Ctrl+Space**, then **T**, or choose **Tasks: Toggle** from the Rex
palette. All seven tabs share one screen. **Progress**, **History** and **Ready**
cover the current directory’s board. Select a project, lane or task in **Progress**
to choose the project for **Details**, **Comments**, **Prerequisites** and **Artifacts**.
Click a tab or use **Tab** and **Shift+Tab** to switch views. **Esc** closes the board.
The viewer follows changes automatically. Pass `project=<id>` to limit the board to one project.

The pane opens while Tasks finds the board and loads the first page. The footer
divider shows loading progress. Switching tabs updates the highlight immediately
and waits 120 ms before reading the selected tab. **Ctrl+R** refreshes immediately.

When the work pane changes hosts, the open board stays on its original host.
Use **F5** to open the offered board. Tasks waits for the new board to load
before moving focus and closing the old one. A failed switch leaves the old board open.
From a record, **Ctrl+Space → T** focuses its parent board. Use
**Ctrl+P → Zoom / restore** for more room in a short record pane.

Within Progress, project bars count completed lanes and lane bars count closed
tasks. Expand a lane to see its tasks. Wider panes show each record’s ID beside
its kind. Lane and task records open in a pane below.

The **Activity** strip above the Progress footer follows the selected row’s
project. A project-scoped board always follows that project. New messages
arrive at the bottom and briefly glow. The strip shows up to four recent
updates, including comment excerpts, claims, reviews and completions.
Press **F8** or click **Activity** in the footer to toggle the Activity pane
below Progress. The key is green while the pane is open and amber when closed.
**Ctrl+P** offers **Open activity** or **Close activity** accordingly.
The pane stays on the chosen project when you move in the tree. Press **F8**
in either pane to close Activity, or press **Esc** in Activity. To follow
another project, select it in Progress and reopen Activity.

New events appear first. Browse older entries with the arrows, search with
**/** and open an event with **Enter**. The toggle works even when the strip
is too small to display.
**History** keeps the full audit log. With reduced motion, updates appear immediately.

Tasks remembers **Finished** on this machine across boards and restarts.
On first use, Finished is on.

Uncheck **Finished** in the bottom action bar or press **F7** to hide done, cancelled and superseded tasks
and completed lanes and projects. It applies to
Progress and the Tasks list inside a lane, including their search results. A record opened from
the board inherits the setting. Progress bars still count all children.

Press **Ctrl+B** to mark the selected task as blocked, or **Ctrl+X** to cancel a
task or lane. A lane cancels every unfinished task it holds, and finished tasks
keep their status. Cancelling asks for confirmation. Both work on the selected row
of Progress and on the record open in a Details pane, and appear in Actions under
**Status**. In sortable tables **Ctrl+B** still reverses the order.

Active tasks show their workflow stage and claim owner below the title. A task
waiting on prerequisites names the first blocker and counts any others. Open
**Prerequisites** in task Details for the full list, including inherited project dependencies.
**Manually blocked** identifies a task an agent explicitly paused.

The badge at the right end of the tab divider is the route badge every Rex
plugin shares (`ui.host.route`): where the pane runs, how the board is reached
and the host it lives on. Native event, artifact and file-scope readers show
the same badge above their text.
A local board reads **Local** with this machine's name. For a shared board,
follow the **SSH →** arrow from this machine to the server, for example
`mac › SSH → hub.cloud (team)`; the board alias appears in parentheses when it
differs and space permits. A board routed to the master host reads
`SSH → master`, with **read-only** while the master is unreachable.
When the pane that opens the board is running plain `ssh host`, Agent Tasks
opens the board of the repository the remote shell is in and reads it over the
pane's own SSH options. The badge then shows **SSH →** that host and the folder.
The remote machine needs only `python3`: the store is shipped there on first use. An explicit `board=` alias still wins.
A focused project keeps its name visible first. Narrow panes drop the origin
before the destination.

Look for the laptop beside an agent working on this machine, the server for
the board host, or a desktop for another worker. **Owner** identifies the
agent who claimed a task. **Updated by** identifies the last editor when
there is no claim. **Lead** identifies the project coordinator when supplied
by the board. These labels describe recorded activity, not online presence.
History includes a **Host** column when space permits.

Click a tab or press **Tab** or **Shift+Tab** to switch while a read is in
progress. The highlight moves immediately and the shared footer divider sweeps
while the selected tab loads. On the first read, tables show **Loading…** below
their headings. Returning to a table or refreshing it keeps the last rows or
empty message visible while the footer shows progress.
Use **Ctrl+R** to retry a failed read.

**Ready** lists tasks available to claim, highest priority first.

Use **Delete** or **Ctrl+P → Delete project** on an unfiltered Progress project
row or in the project's own Details. Child lists and search results cannot delete
their parent. Confirming permanently removes the project,
its lanes, tasks, comments, history, file scopes, reminders and artifact references.
The files those references point to stay in place. Deleting the last project leaves
History empty.

Use **↑ / ↓** to select a row. **← / →** fold or expand a branch and move
between parents and children. Clicking a disclosure arrow also folds the branch.
Progress keeps the tree full width. **Enter** or a double-click opens a lane
or task in its own pane. Selecting a row alone keeps you in the tree.
For project information, press **Alt+D** for Details, **Alt+C** for Comments,
**Alt+Q** for Prerequisites or **Alt+A** for Artifacts. **Alt+P** returns to
Progress with the tree selection, folds and filter intact.

The record’s **Details** tab
shows the description, status or progress,
contributor block IDs and recent activity. Wide panes show comments beside history.
In smaller panes the sections stack and scroll together. **Esc** closes a separate
detail pane. The parent keeps its selection, scroll position and filter.

**F4** or **Ctrl+O** opens a floating Rex pane for a comment on the selected
project, lane or task. **F2** or **Ctrl+S** posts it. **Esc** cancels an empty
comment immediately and asks before discarding a draft.
The board stays in place while you type. If posting fails, the draft stays open.

History shows the item, change, time and agent in a sortable table.
**Enter** opens the event below. **Ctrl+Enter** opens the changed record, except
on deletion events. In Ready, **Enter** opens a task without claiming it.
Events under 24 hours old show their age in History and record details. At 24 hours they switch to the viewer’s local date. The event pane includes
the full local timestamp for those events, including the time zone.
Item icons distinguish projects, lanes, tasks and comments. The change icon shows
the action or, for status updates, the resulting status.
Item, Change, When and Agent fit their contents and share the remaining
width equally. Host stays aligned to the right edge.
Click a heading to sort the loaded rows, or use **Ctrl+T** to cycle columns
and **Ctrl+B** to reverse the order. A comment shows its message, author, time and parent. An edited
comment also shows its earlier text. Changed fields align the old values,
arrows and new values in three columns. **Pane** shows the name recorded at
the time of the event. For older entries without a name, **Current pane** shows
the live local pane name when available. Otherwise **Rex block** shows the ID.

Task **Details** shows up to three entries each for **Prerequisites** (Alt+P),
**File scopes** (Alt+S), **Conflicts** (Alt+N) and **Artifacts** (Alt+A).
Click a section heading, use its shortcut or choose it in **Ctrl+P** to open
the full list in a pane below. **Enter** opens a prerequisite, the task holding
a conflicting path, a file scope or an artifact reference. Projects and
lanes retain their **Artifacts** tab.

Drag or hold **Shift** with the arrows to select text in detail
panes. **Ctrl+A** selects the document. **Ctrl+C** copies the selection and
**Ctrl+V** pastes it into the work pane. Copied text keeps its original line
breaks across soft wraps and columns. With nothing highlighted, copying a
comment gives its message, an artifact its location, and a file scope its path.

Use the arrows, Page Down, or the mouse wheel to browse. Taller panes load enough
rows to fill the view. Moving toward the end brings in the next batch and keeps
earlier rows available above. A counter such as `18/25+` means more rows are
available. Type to filter. The view continues looking for matches as you browse.
**Esc** clears an active filter first. Each open pane listens for board changes independently, including over SSH.
When a worker claims a task, the active tab refreshes. Views without the Activity strip
briefly show the change in the divider when space permits.
An open history entry keeps its original text while showing new activity
on that record. Scrolling, tab changes and text selection take priority over the background read.

## Plan and claim work

Run from the agent's Rex pane. Each contribution records the full block ID and the pane name at the time of the action.
A named Rex pane uses its label. A default shell pane uses its terminal title when available.
Claims keep the name used when the work was taken. Later edits and comments keep their own snapshots.
An explicit `agent` remains a separate role. Older history retains its original agent and block ID.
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
| `remind` | Project `project`, reminder text in `description`, and either `delay` in seconds or an ISO 8601 `due` time with timezone. Returns the reminder ID and Unix deadline. |
| `reminders`, `cancel_reminder` | List by `project` with optional paging. Each row includes its status, notification recipient count and confirmed Codex queue count. Cancel a scheduled reminder by its reminder `id`. |
| `ack` | `cursor` is the last processed inbox event ID. Marks matching events through that ID as read for this block. Supply `project` to acknowledge only that project. Retrying is safe. |
| `attach` | Item `id`, `location`, optional `title`, `kind`, `description`, `version`. The same item and location identify an artifact. Identical writes keep its ID, author and version. Changed metadata records an attributed edit. |
| `artifacts`, `detach` | List with `id` and optional paging. Detach with the owning item’s `id`, the `artifact` ID and optional item `version`. The audit history retains the reference. |
| `depend`, `undepend` | `id` is the waiting item. `requires` is its prerequisite. Link two tasks or two projects. Adding or removing the same edge twice is safe. |
| `dependencies` | `id`, optional `limit`, `cursor`. Lists direct and inherited prerequisites with their satisfaction and current state. |
| `history` | Optional `id`, `limit`, `cursor`. Project and lane histories include their descendants. A task history includes its comments. Omit the ID for changes across all remaining projects. |
| `timeline` | Optional scope `id`, `limit`, `cursor` and `actor_event`. Pass an event ID in `actor_event` to follow its originating block across pages. Entries include the subject, actor, summary, excerpt and source event ID. |
| `event` | History entry `id`. Returns that change, its timestamp, agent and originating block. Pass `live=true` to include the board revision from the same snapshot. |
| `revision` | Returns the latest committed event ID. Pass `since` and an optional record `id` for the most recent contribution in scope since that revision. |
| `search` | Pass `query` and the active `tab`, with its `id` or timeline `actor_event` when applicable. Results use the same cursor and scope as the tab. Search on `tree` includes folded work and comments within the requested scope and pages by item ID. In the viewer, press **/** and type. The active tab updates after a short pause. **Enter** opens the selected match and **Esc** restores the original list. |
| `screen` | Optional item `id`, `tab`, `limit`, `cursor`. Root API views are `projects`, `tree`, `history`, `timeline`, `inbox`, and `ready`. Record API views include `details`, `work`, `comments`, `dependencies`, `history`, `timeline`, `artifacts`, `scopes`, and `conflicts` where applicable. Timeline accepts the same `actor_event` filter as the API. The root `tree` tab returns rows in outline order plus ancestor `context` on continuation pages. Pass `folded` as comma-separated branch IDs to hide their descendants. On the same view, pass the last `revision` as `since` and any `watch_revision` as `since_watch` to detect both public and private changes. With `screen` or `revision`, use `since` and `timeout=0..60` to wait for a commit. |
| `cancel` | Task or lane `id`, optional `version`. Cancels the task, or every unfinished task in the lane. Finished tasks keep their status. |
| `delete` | Project `id`, optional `version`. Permanently removes the project, its descendants, history and coordination data. Releases dependencies on the deleted work. |

Use `tab=tree` for the board. The API also accepts `tab=projects` for clients that need a project summary. Pass a project `id` to scope `tree`, `history`, `timeline`, `inbox` and `ready` to that project.
For `screen` and `search`, pass `hide_finished=true` on the `projects` or `tree` tab or a project or lane’s `work` tab to return unfinished work.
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

**Change delivery for agents.** The viewer follows changes automatically.
Agents can separately subscribe through the API. A watch follows descendants, comments, status rollups and
artifact edits. Each block has its own durable read position. Reads and timeouts
leave it untouched. A restarted client in the same block resumes automatically;
a replacement block can subscribe with `since=<last processed event ID>`.
For a longer wait, allow enough time on the calling CLI, for example
`rex --timeout 30s do -b "$REX_BLOCK" task_tracker op=wait timeout=15 --json`.
Process events in order, then acknowledge the last processed ID. The coordinator
can contact the event’s originating block for an immediate decision.

**Delivery reminders.** To ask for a handoff in 30 minutes, run this from your pane:

```sh
rex do -b "$REX_BLOCK" task_tracker op=remind project=42 delay=1800 'description=Please post your delivery update and link the artifact.'
```

Use the real project ID and add `board=<alias>` for a shared board. The authority runs
one Rex timer while reminders are pending, independently of open viewers. When due,
every Rex block that has contributed to the project by then receives one durable notification.
The reminder also goes to each reachable registered Codex thread, including SSH contacts.
A closed pane or unreachable return route leaves the reminder in the agent’s inbox. Project deletion
removes pending reminders and inbox entries. After an authority restart, the next Tasks request resumes overdue work.
Deadlines and cancellation appear in project History.

**Deliverables.** Attach a reference to an accessible file, patch, commit, report
or URL. Include the repository, host or worktree in the description when needed.
The tracker stores the reference and authorship. Files stay at their original
location. Review the actual output before marking the task done.

## Work across Rex servers

One Rex host holds every shared board. On that host, choose **Tasks: Make Master**
once from the Rex palette or run the equivalent command below.

```sh
rex do task_master
```

Other hosts find it through their own Rex host list (`rex hosts add LABEL ssh://HOST`,
which they need anyway to reach it). Tracker calls, viewers and messages then work
the same on every host, with no `board` argument.

- A board belongs to a repository: clones and worktrees with the same origin and
  root commit share it on every host. The master also holds boards for
  repositories it has no checkout of.
- Claims, file scopes and history use the master's file transaction, so claims
  from different hosts conflict correctly.
- The viewer badge reads "Board on <master>". When the master can't be reached,
  the board shows the checkout's copy read-only with the time of the last sync,
  writes fail without changing anything, and **Ctrl+R** retries.
- To override on one machine, set `REX_TASKS_MASTER=<ssh destination>` in
  `~/.zshenv.local` or `"master"` in the private `~/.config/rex/task-boards.json`.
  `rex do task_master on=false` removes the mark. Keep host names out of shared files.

### Optional: set up a project on named hosts

Use `task_project` only when hosts have no common master or you want a project
created on specific hosts. Start in the project checkout on the coordinating machine. Pick the remote labels from `rex hosts list`.
The calling machine is already included. For example, with two saved SSH hosts
named Builder and Reviewer, run

```sh
rex --timeout 120s do -b "$REX_BLOCK" task_project hosts="Builder,Reviewer" \
  title="Release checks" description="Compare the build with the release checklist" --json
```

The command opens the shared board and returns one project ID, the server
holding its files, and a `participants` list. Each row gives that host's
board name, project and lane. Give each remote agent its `handoff` and work brief.
The action leaves agent startup and messaging to the coordinator.
Pass `open=false` to skip the viewer. Repeating the same title and hosts
reuses the project and lanes, preserves an existing coordinator and keeps an
open board visible. Use a distinct title for a new project.

Rex Tasks must be installed on each server. The caller needs noninteractive SSH
access to the selected hosts, and all participants must be able to reach one
of those hosts over SSH with verified host keys. The authority needs the project checkout at the same home-relative path, or pass `repository` with the checkout path on the authority. The command checks the Rex
server identities and tries eligible hosts in alphabetical order. An existing
project stays on its original host. If no common route works, setup stops
before creating a project. It never falls back to a private local project.

Setup adds missing board aliases to the participating workers' private
`${XDG_CONFIG_HOME:-~/.config}/rex/task-boards.json` and preserves existing
routes. The host that owns the files uses `board=local`. Use the returned
board on every call from each agent's own Rex pane. Workers claim tasks from
their assigned lane and post comments, blockers and results on those tasks.
The coordinator watches the project inbox and uses `op=brief` to follow progress.

### Optional manual routing

For an existing board you can define aliases yourself. For example,
a worker reachable as `build-worker` can use the `shared` board on `plan-host`.

```json
{
  "origin": "build-worker",
  "boards": { "shared": "plan-host" },
  "repositories": { "shared": "~/src/game" }
}
```

Use distinct origin aliases that peers can resolve in their SSH config. Verify
the authority's host key and set up noninteractive SSH access. To use a dedicated
SSH config, set the optional top-level `ssh_config` to its absolute or `~/` path.
The SSH account on the authority needs `python3` (the store is shipped there) and
access to the same board directory as the account running the project’s local board. The optional `repositories` entry resolves on the SSH host. Without it, Tasks uses the calling checkout’s home-relative path.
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

Add `project=1` to open that project directly. **Esc** closes a pane opened
directly on a project. `task_project` opens the project it created or resumed.

Claims, file reservations, subscriptions, revisions and history all use the
authority's file transaction. Each board has its own item IDs and cursors.
The viewer keeps the board when it opens a record, event or artifact.
Omitting `board` selects the local store. A failed SSH request returns an
error. If the connection broke during a write, check its outcome before retrying.
For a long poll, give the Rex CLI more time than the requested wait plus SSH setup.
An artifact path still refers to the host or worktree where its author put it.

### Message an agent

```sh
rex do -b "$REX_BLOCK" agent_message to="<label|block:ID[@host]>" "message=[$label $REX_BLOCK] Ready for review" --json
```

`agent_message` finds the pane by label on this host, or through the board's
contacts on another host, and returns a receipt: `delivered`, `queued`, `held`
or `failed`. It never types over a draft or into a pane without an agent. A held
message is retried for 24 h, and `rex do agent_message flush=true` retries now.
A message for a host this one can't reach goes to the master (`held_on` in the
receipt). The master keeps it until that host's agents next use the tracker.
A Codex agent registers its thread at startup and after switching threads so
messages reach its queue:

```sh
rex do -b "$REX_BLOCK" task_contact thread="$CODEX_THREAD_ID"
```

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
Claims, state transitions, comments and edits retain the timestamp,
actor, pane name, Rex block ID and field changes in the same transaction.

## Repository storage

Tasks resolves the directory of the calling **Rex server pane**. Inside Git the
board is always `.tasks/` at the root of the main worktree, shared by every
subdirectory and linked worktree; a `.tasks/` elsewhere in a checkout (such as a
committed copy in a linked worktree) is ignored. Outside Git it is the nearest
`.tasks/` above the calling directory, or the calling directory itself. Use `repository=/path/to/directory` to select a different
location. For shared boards the SSH authority resolves the path and performs all
reads, claims and writes. The Rex client receives the results.

```text
.tasks/
  12/project.json
  12/17/lane.json
  12/17/23/task.json
  12/17/23/comments/24.md
```

Directory names and comment filename stems are positive integer IDs unique
across a board. Projects, lanes and tasks use JSON objects with a `title` and
optional `description`. A task also accepts `status` (default `backlog`).
Comments can belong to any of the three. Their Markdown body follows YAML
front matter with one scalar field per line. The tracker writes JSON-quoted
strings in the header, including `agent`, `block_id` and `pane_name` when known.
You can create records with unused IDs and edit titles, descriptions or status
on disk. Keep existing IDs stable when moving work. Use `delete` to remove a project and its history from the board.
Only structural IDs and record types remain for existing cursors. Older archives
and projects removed directly on disk are excluded from the viewer and event
queries. Reading a board does not purge those archives.

To copy or version a board, include its numbered directories, `.board.json`
(coordination state, links and cursors) and `.history/` (audit events). The tracker
locks the board during a request and finishes an interrupted file transaction
on the next access. Keep `.lock`, `.clock` and `.pending.json` local. Newly
created boards are Git-ignored by default.

## Development

The store is the `tasks` package of the [Python backend](../../backend/rexbackend/tasks/)
(standard library only), described in [docs/tasks.md](../../docs/tasks.md). Its
tests live in `backend/tests/test_tasks_*.py`
(`python3 -B -m unittest discover -s backend/tests` from `.config/rex`); the
end-to-end tests drive the same CLI (`tests/tasks.py`, `tests/task_*.py`). The
viewer and actions stay in Lua; their busted specs (`busted` from `.config/rex`)
live in `tests/*_spec.lua`.
