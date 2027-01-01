# Agent Tasks

Press **Ctrl+Space**, then **T**, or choose **Toggle Tasks** from the Rex
palette. All six board tabs share one screen. **Progress**, **History** and **Ready**
cover one board, normally the current directory’s. Select a project, lane or task in **Progress**
to choose the project for **Details**, **Comments** and **Artifacts**.
Click a tab or use **Tab** and **Shift+Tab** to switch views. **Esc** closes the board.
The viewer follows changes automatically. Pass `project=<id>` to limit the board to one project.

The pane opens while Tasks finds the board and loads the first page. The footer
divider shows loading progress. Switching tabs updates the highlight immediately
and waits 120 ms before reading the selected tab. **Ctrl+R** refreshes immediately.
The board and Decisions list keep trying after a busy or timed-out read,
even on first open. A failed refresh keeps the last rows and selection visible.
Tasks never resubmits a decision automatically.

When the work pane changes hosts, the open board stays on its original host.
Use **F5** to open the offered board. Tasks waits for the new board to load
before moving focus and closing the old one. A failed switch leaves the old board open.
From a record, **Ctrl+Space → T** focuses its parent board. Use
**Ctrl+P → Zoom / restore** for more room in a short record pane.

In Progress, lane bars count closed tasks. Project bars count tasks across
lanes when the totals are available and completed lanes otherwise. Each bar
shows the percentage in the middle and shades the remaining work with `░`.
Only a full bar reads 100%. Expand a lane to see its tasks. Wider panes show
each record’s ID beside its kind. Lane and task records open in a pane below.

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

Click **Block** or press **Ctrl+B** on a task in Progress or Details to pause it.
This keeps the claim and prevents agents from resuming the task. Click
**Decide** or press **Ctrl+D** to answer. In sortable tables **Ctrl+B** still
reverses the order.
**Ctrl+X** asks for confirmation before cancelling a task or every unfinished
task in a lane.

### Find the board

An agent can work in another folder than the one its pane was opened in. Tasks
opens the first of these that applies:

1. The board the pane’s agent last changed, or the one you picked for the pane.
   The pane has to be in the same directory as then.
2. The directory’s own board, when it has projects.
3. The board noted for the pane while it was in another directory.
4. A known board whose history names the pane.
5. The directory’s own board. When it is empty and other boards have projects,
   the list of boards opens over it. The home folder stands in for a directory
   that no longer exists.

A short notice names the board and says whether the agent works there or you
picked it. Reading a board
never moves a pane to it.

Press **F3** or choose **Tasks: Open Board…** in the Rex palette to switch
boards in place. The list holds boards used on this machine, the repositories
the [start menu](../../../../shell/start-menu.example.yaml) scans, and the home and
current folders. Boards with projects come first. With a [master host](#tasks-master-over-ssh) the list says **On** that host
instead of a number, and puts the boards used from this machine first. Type to filter. **Ctrl+O** in the list,
**Tasks: Open Folder…** in the palette or **Open a folder’s board** in Actions
opens a folder dialog. Use **→** to expand a folder, **Backspace** to go up,
**Ctrl+H** for hidden folders and **Enter** to open the selected one. The pane
keeps your choice until its agent changes another board.

The list belongs to the machine the pane runs on. It is not offered for a board
read through plain SSH. Pass `repository=` to `open_tasks` to open a folder’s
board from a script.

### Set time limits on the board

Select a project or lane in Progress and choose **Ctrl+P → Set project time limits**
or **Set lane time limits**. **Details** lists the three limits in force under
**Time limits** and says whether each is set here, inherited or the default.
Press **Enter** on one to change it.

Enter a time such as `45m`, `1h 30m` or `2d`. A plain number counts minutes. Leave a
field empty, or choose **Reset** for all three, to use the project's limit on a lane
and one hour on a project. **Tab** and **↑/↓** move between the fields. **Enter**, **F2**
or **Ctrl+S** saves and **Esc** cancels. If someone else changed the record in the
meantime, press **Ctrl+R** to load it. The card keeps what you typed.
[Time limits](#time-limits) says what happens when one passes.

### Images

Attach a picture to a project, lane or task as an artifact of kind `image`. Select the record
in Progress, open its Details or its **Artifacts** tab, then do either:

- **Ctrl+P → Attach image from clipboard.** The viewer reads the picture on the clipboard
  (PNG, or anything else the clipboard offers, such as JPEG or a screenshot's TIFF), sends it to the
  board and says `Attached image (1.2 MB, 800x600) to task #12`. On the Artifacts tab the new
  artifact is selected. It reads the clipboard of the computer that the viewer runs on,
  which for a bundled viewer on another Rex host is that host, and needs `osascript` on a Mac,
  `wl-paste` on Wayland or `xclip` on X11. A clipboard without a picture, a picture over 20 MiB
  and a board that refuses it (not an image, 200 MiB of pictures on the board) each give a
  notice, and nothing is attached.
- **Paste or drop a file.** A paste in the list or in Details whose text is the path of a
  picture file attaches that file: a plain path, a quoted or backslash-escaped path, a
  `file://` URL, or several of them on separate lines, as Finder and terminals produce when you
  drop files. Any other paste is text and filters the list. Comments are edited in their own
  pane, where a pasted path stays text.

**Artifacts** shows a picture with the image icon and its size, dimensions and type in place of a
location. **Enter** opens the artifact; there **Enter** or **O** opens the picture beside the viewer
with Leaf (`leaf open`), so Leaf has to be installed. The picture comes
from `.tasks/.attachments/` when the board is on this computer, and otherwise from the board host
into `~/.cache/rex/tasks-attachments/` (or `$XDG_CACHE_HOME/rex/tasks-attachments/`), where it
stays for the next time. Without Leaf the notice names the saved file.

The bytes of a picture are stored on the board host, see [Repository storage](#repository-storage).
A picture travels with the request as base64, so the viewer gives `attach_image` and `attachment` 90
seconds instead of 20.

### Questions for you

Press **F9** in Progress or choose **Tasks: Decisions** in Rex. A separate pane
lists only tasks marked **Needs decision** on this board or in the selected
project scope. The count includes folded work and tasks waiting on prerequisites.
Use **Enter**, **Ctrl+D** or click **Decide** on a question. **Ctrl+D** also
opens the decision editor for blocked tasks and requests in Progress and Details.

The board also sends a Mesh question to the assignee, by default `human`.
You can answer on the phone or in the decision editor. The first accepted
answer closes the request. The editor shows the task, project, lane and
where your answer will go.
Use **Tab** and **Shift+Tab** or click a question to move between them.
Check marks show which questions have answers. Type an option's number, click
it or use **↑/↓** and **Space**. For options 10 and up, type the digits
within a second of each other. Circles allow one choice. With checkboxes,
type a number again to clear that choice.
When **Other** is available, select it and type a write-in. **Esc** returns
to the options. On a checked **Other** row, **Enter** resumes editing.
Written questions accept multiple lines.

Press **Ctrl+S Save** or **F2** to send all answers together. An incomplete
form takes you to the first missing answer. The list refreshes as soon as
the editor closes. Scroll long questions with **PgUp/PgDn** or the mouse.
**Esc** asks before discarding a draft. **Ctrl+R** retries a failed load and
preserves answers when the questions are unchanged. If the questions changed,
the editor asks before replacing the old draft. Older requests, blocked tasks
and automatic return-limit questions still accept a written decision.

Saving records one decision comment and lifts the hold together. The lead
gets a notice pointing to the answer. The task goes into progress with the
current lead when capacity, prerequisites and file scopes allow it. Otherwise
**Queued for lead** reserves the next claim for the lead, even after takeover.
Without a coordinator, an ordinary project returns the task to its general queue.
User decisions start a fresh submission. Attach new evidence before review.

Active tasks show their workflow stage and claim owner below the title. Tasks
in progress, in review or blocked by an agent end that line with the time since
they entered the status and their limit, such as `◷ 48m / 1h`. Comments and edits
don't reset it. The clock turns amber at 80% of the limit and red with `⚠` once it
is over. A line below then says what the board does next: **Next alert in 7m**
(**Lead alert** when another agent leads the project), **Reopens in 4m**, or **Needs decision in 4m** when the task has no returns left.
**Alert missed** means that the last alert could not be delivered.
A lane's **Tasks** tab and the task's **Details** show the same. Phone-size panes
show the clock on the title row when there is room, and drop the limit first.
Your own holds, pending decisions, integration and tasks waiting on prerequisites have no clock.
A board on a computer with an older Rex shows the time without a limit.
A task waiting on prerequisites names the first blocker and counts any others. Open
**Details** and look under **Relations** for the full list, including inherited project dependencies.
**Manually blocked** identifies a task an agent explicitly paused.

The badge at the right end of the tab divider is the route badge every Rex
plugin shares (`ui.host.route`): where the pane runs, how the board is reached
and the host it lives on. Native event, artifact and file-scope readers show
the same badge above their text.
A local board reads **Local** with this machine's name. For a board on another
computer, follow the **Mesh →** arrow from this machine, for example
`mac › Mesh → hub`. A board routed to the master host reads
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

**Ready** lists tasks available to claim, highest priority first. Use
**Ctrl+D** to comment on the selected task without claiming it.

Use **Delete** or **Ctrl+P → Delete project** on an unfiltered Progress project
row or in the project's own Details. Child lists and search results cannot delete
their parent. Confirming permanently removes the project,
its lanes, tasks, comments, history, file scopes, reminders and artifact references.
The files those references point to stay in place. Deleting the last project leaves
History empty.

**Ctrl+P** also offers these for the selected project or lane, in the Progress
tree or in its Details. They are not offered on a read-only board, and each asks
first with Cancel as the default:

- **Merge project into…** picks another open project, asks whether lanes with the
  same title are joined, and says that the project disappears. The board returns
  the counts, which the notice repeats, and the row that took the lanes is selected.
- **Compact project…** asks the board for a dry run first and shows the counts:
  what is kept (tasks and their results) and what is removed (comments, history,
  dependencies and coordination records). It cannot be undone.
- **Merge lane into…** picks another lane of the same project.
- **Set lane lead…** picks an agent from `mesh list`, or **No lead**. A lane with a
  lead shows it with the agent glyph in the tree, in its row and in its Details.

A refusal, such as an active team or a claimed task, shows as a notice that names
what to finish first. Nothing has changed then.

Use **↑ / ↓** to select a row. **← / →** fold or expand a branch and move
between parents and children. Clicking a disclosure arrow also folds the branch.
Progress keeps the tree full width. **Enter** or a double-click opens a lane
or task in its own pane. Selecting a row alone keeps you in the tree.
For project information, press **Alt+D** for Details, **Alt+C** for Comments
or **Alt+A** for Artifacts. **Alt+P** returns to Progress with the tree
selection, folds and filter intact.

**Details** shows status or progress, contributors and a full-width description.
The **Relations** table lists blockers, work waiting on this record, file
conflicts, other prerequisites and replacements. **Recent activity** follows
with the six newest events, including comments, assignments and status changes.
Use **↑ / ↓** or click to select a relation or event. **Enter** or a
double-click opens the linked record or the full event. **Comments** keeps the
discussion and **History** shows the full audit trail. Older board hosts show
the previews they have and tell you when the list is incomplete.
**Esc** closes a separate detail pane. The parent keeps its selection,
scroll position and filter.

Press **Ctrl+D** to reply to the selected record. This follows the highlighted
task in **Ready** and in a lane’s **Tasks** tab. On a blocked task or one
marked **Needs decision**, **Decide** opens the decision editor. Otherwise
**Comment** opens a floating editor for the project, lane or task. **F4**
is a second key for the same action. **F2** or **Ctrl+S** posts a comment.
**Esc** cancels an empty comment immediately and asks before discarding a draft.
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

Tasks have **File scopes** (**Alt+S**) and **Artifacts** (**Alt+A**) tabs.
Use **Enter** to read the selected entry in place and **Esc** to return to
the same list, filter and selection. Projects and lanes also have **Artifacts**.

Drag or hold **Shift** with the arrows to select text in detail
panes. **Ctrl+A** selects the document. **Ctrl+C** copies the selection and
**Ctrl+V** pastes it into the work pane. Copied text keeps its original line
breaks across soft wraps and columns. With nothing highlighted, copying a
comment gives its message, an artifact its location, and a file scope its path.

Use the arrows, Page Down, or the mouse wheel to browse. Taller panes load enough
rows to fill the view. Moving toward the end brings in the next batch and keeps
earlier rows available above. A counter such as `18/25+` means more rows are
available. Type to filter. The view continues looking for matches as you browse.
**Esc** clears an active filter first. Each open pane listens for board changes independently, also on another computer.
When a worker claims a task, the active tab refreshes. Views without the Activity strip
briefly show the change in the divider when space permits.
An open history entry keeps its original text while showing new activity
on that record. Scrolling, tab changes and text selection take priority over the background read.

## Development teams

Choose the workflow per project. Existing projects keep their current rules.
For a new development project in Rex, the agent receiving the request is
the lead. It opens or resumes the board, sets the limit, launches members in
named panes and assigns their roles. A member joins the supplied project.
Only the lead asks the user for decisions, integrates changes and reports back.

| Pattern | Setup | How work moves |
| --- | --- | --- |
| Solo exploration or existing free-form board | Ordinary project | Claim and finish directly. Coordination is optional. |
| Lead builds, reviewer checks | Team with one slot | The lead claims, an independent reviewer checks the submission in place, the lead integrates. |
| Parallel delivery | One slot per independent builder | Assign lanes and declare disjoint paths. Integrate reviewed commits one at a time and test the combined tree. |
| Land first, review in bulk | Ordinary project with a coordinator | Builders claim, land their own work and go on. The coordinator closes a task once it has landed, and testing is a task of its own. Team mode would hold the builder until the reviews are recorded. |
| Shared pool | Builders without lane restrictions | Builders pull the highest-priority eligible work. The project limit and one claim per builder still apply. |
| Specialist pipeline | Restrict a member to a lane | Link downstream tasks to completed upstream tasks. Reviewers can cover a lane or the project without a build slot. |
| Interrupted or distributed work | Same board and project | Recover ownership using the brief, history, saved artifacts and verified pane identities. Use the same backend version on each host. |

### Start and staff a project

Agents use the `project` command, as they use `mesh` for messages. Join mesh first, so that the board knows the pane and teammates hear about handoffs. Each member runs its own commands from a folder of the repository. Replace the capitals with the IDs the board returns. On resume, read the project before creating anything.

```sh
# Lead, new project only
project create "Search indexing" --wip 1
project lane PROJECT "Index"
project task LANE "Build index" --path search:src/index --ready

# Each new member
project join PROJECT

# Lead, with the member numbers from the join messages
project assign PROJECT BUILDER builder --lane LANE
project assign PROJECT REVIEWER reviewer
```

Team mode starts on an unclaimed project. An existing coordinator must start
it. Starting or refreshing a team and joining it subscribe the caller to the
project. A member number is the event ID of its registration. Only the lead
can assign it. Pending members cannot claim. A builder can claim once, even
if the project has more capacity. An assigned lane restricts claiming,
questions and review. Omit the lane on reassignment to cover the project.
The lead can claim in any lane. Return or finish a claim before changing its
owner's role. Use `role=remove` to retire a registration.

Rex preserves distinct hyphenated labels such as `inbox-app-dev` on registration
and supplies one when missing or duplicated in the session. The brief records the lead,
member numbers, roles, lanes, pane names and full block IDs. Local
`in_session`, `live_name` and `live_program` are observations at read time.
An absent pane may have moved. A remote block may have no live fields.
After a rename, refresh the registration with the same operation. Check
`label_error` if a registration succeeded but the pane could not be renamed.
Use block IDs for decisions and routing. Labels and the caller's `agent`
string grant no privileges.

### Assign a task

`project assign TASK TARGET` reserves a task for one agent from `mesh list`.
Use `human` for the user, `me` for yourself or another agent’s name or address. On a managed team, only the
lead assigns tasks. A Rex assignee must be the lead or a builder for the lane.

```sh
project task LANE "Build index" --assign search-dev --ready
project assign TASK human
project assign TASK --anyone
project claim PROJECT --task TASK
```

Assignments go to the recipient's Mesh inbox without waiting for a reply.
An assigned Rex agent still claims the task before editing. The same
prerequisites, file conflicts and work limits apply. Return an active claim
to todo before reassigning it. Use `--anyone` to release a reservation.

Reply on the phone or with `mesh reply MESSAGE_ID "…"`. One reply adds a
comment and tells the lead or the person who assigned the task. The task
stays open for the normal completion or review steps. To request a decision
and hand work back automatically, use **Needs decision**.

### Work, ask and review

```sh
# Builder, or lead when building
project claim PROJECT --lane LANE
# Use the returned task ID. A failed claim has no task.
project ask TASK "Keep the old index during rebuild? I recommend yes."

# Lead, using the question ID from the message
project answer QUESTION "Keep it until verification passes. Builder can resume."

# Owner, after testing and committing in its own worktree
project submit TASK COMMIT --evidence "Index tests passed"

# Independent reviewer, after inspecting the exact commit
project review TASK VERSION "Index and rollback tests passed."

# Lead, after reading the findings
project move TASK integrating
# Merge the reviewed commit, resolve conflicts and run combined checks here.
project move TASK done
```

- **Flow control.** The Ready tab shows dispatchable tasks. The API queue
  filters further by caller. Empty team queues and unsuccessful claims give
  a reason. The same lock covers claims, file reservations and capacity.
  Review, integration, owned blocks and active work hidden by dependencies
  retain their slots. If blocked work holds the last slot needed for its
  prerequisite, preserve the patch and return the task to the queue with its
  dependency set. Past its [time limit](#time-limits) the board returns a task by
  itself. That frees the claim and leaves the worktree alone, so check that the
  previous writer has stopped before you assign the task again.
- **Questions.** Ask on an active task before integration. Pause explicitly
  if necessary. A question remains in the brief after acknowledgement and
  after lead recovery. The lead answers once by question ID. Both messages
  remain in task comments. Answering does not change task status. Resume
  blocked work explicitly. Use a direct message for urgency and the board
  for the decision.
- **User decisions.** Only the lead escalates a choice the user must make.
  Keep the affected task and describe the choice, recommendation and impact.
  Link one open question on that task when relevant. Saving the decision
  answers only that question. Other questions remain for the lead. For a
  standalone decision use `project task LANE TITLE --questions JSON`.
  Keep the task description for background. The Decisions pane
  excludes ordinary member questions and routine blocks.
- **Review.** Submit from in progress with a fresh artifact reference.
  Use an immutable commit or patch plus the tests and base revision. A
  reviewer records findings against the task version returned by submission.
  Assign a separate UX reviewer to lanes with user-facing changes. An
  unrestricted UX assignment covers all lanes. Review does not claim another
  task. Integration requires a correctness review plus any assigned UX review.
  A pane that contributed artifact evidence to the task cannot later review it.
  The lead judges the findings and records the disposition of objections. Questions
  must be resolved before integration. Comments leave the submitted version
  unchanged. Rework requires a return to in progress, fresh evidence and a new
  review. The board stores references, so check the actual revision before merging.
- **Integration.** Only the lead moves a reviewed task to integrating.
  The board permits one integration at a time per team project. Use
  that response's version for completion. Integrate one exact change at a time
  on a clean target, test the combined result, and record the resulting commit
  and checks in a comment. If conflict resolution or a failed check changes the
  submission, return to progress for another review. The tracker never runs Git.

### Limit returns

Priority orders eligible work. **TTL** counts remaining returns. Team tasks
start at three. Ordinary tasks have no limit unless one is set. Returning
a claim to todo or backlog, or sending a submission back for rework, spends
one return. A pause between review and rework still counts once. First claims,
normal pauses, edits, questions and forward progress spend none.

At zero the task switches to **Needs decision**, retaining its claim and file
reservations. A user decision restores the exhausted budget. Other decisions
preserve the remaining count. Check **Returns used** in Details. The lead can
change the limit before exhaustion without erasing returns already used.

### Time limits

A task can stay in progress, in review or manually blocked for **one hour** each.
Then the board acts, on every project and with no viewer open:

1. It tells the owner.
2. If the status is the same 10 minutes later, it tells the lead.
3. If it is the same after 10 more minutes, the task goes back to todo without an
   owner. The WIP slot and files are free, and both get a message.

A new status or owner stops this, and so does a limit raised past the time already
spent. Comments and edits don't. Each step gets its
full 10 minutes, also after the computer was off. Without a lead the owner gets both
warnings, and without an owner the lead does. With neither, nothing happens. A
lead who takes over after the second warning gets a new one and another 10 minutes.
The return spends one of the task's returns. When none is left, the task goes to
**Needs decision** and keeps its claim. Artifacts, comments and worktrees stay.

A user's block, a pending decision, an unmet prerequisite and integration have no limit.

Set limits in minutes for a project or a lane. A lane inherits what it doesn't set
from its project. `0` goes back to the inherited limit. In team mode only the lead
and you, on the board, can change them.

```sh
project create "Search indexing" --review-minutes 120
project lane PROJECT "Migrations" --progress-minutes 180
project edit LANE --progress-minutes 0 --blocked-minutes 30
```

A message that was held or refused goes out again every 30 seconds, up to 20 times.
If the owner's never arrived, History says so and the lead is told.

### Keep the team moving

Every ten minutes the board clock prompts the current coordinator when
someone needs an assignment or an answer, another agent is working, a
required review is missing, or work is available in **Ready**. After a
handoff, the new lead gets checks for claims left by the previous lead. On ordinary
projects, a coordinator’s own work, including a task in review, stays quiet.

In team mode, once the current submission has all required reviews, an
unacknowledged review can prompt one final check. If Mesh is unavailable,
the clock retries every 30 seconds up to 20 times while the
same lead still has that review to read. Waiting after review,
working alone, blocked tasks, requests for a user decision and backlog
don’t trigger recurring checks by themselves. Checks resume when work
becomes available, even with no viewer open. A missed interval never
creates a backlog of pings. Check-ins leave claims and inboxes unchanged.
Explicit reminders and user decisions are delivered separately. An undelivered
reminder is retried every 30 seconds up to 20 times, until it is delivered or
read in the inbox.

On a user decision, read the comment and check the new assignment. The team
brief lists pending `decisions` and the `lead_queue`. Verify the previous
writer has stopped and preserve changes before resuming or redistributing.
If Mesh is unavailable, the clock retries the lead's notice every 30 seconds
for up to ten minutes. The decision stays on the board.

Read the brief on startup, after handoffs and after each bounded wait. The
`team.next` list suggests actions for the lead even on timeout. Resolve questions and
pending registrations, check overdue owners, dispatch eligible work and drain
reviews before starting more. Inspect the active tasks' last event times,
artifacts and review comment IDs. The active row separates current `artifacts`
from `prior_artifacts` left by earlier owners or submissions. An old event
is a prompt to investigate.

```sh
project wait PROJECT          # in the background, ends with the next unread changes
# Process each event, then acknowledge only through the last one handled.
project ack PROJECT EVENT
project show PROJECT
```

On an empty queue, check the lane, WIP, unmet dependencies, manually blocked
work and file conflicts across projects. A cancelled prerequisite stays
unsatisfied. When a worker disappears, check its pane and worktree, preserve
its changes, confirm it stopped writing, then return the task to todo for a
fresh claim. Resolve pending questions and remove the old registration.

For a missing or deliberately replaced lead, verify the handoff first.
A fresh pane outside the team uses `op=recover project=… version=… description=…`
with the current **project** version and a reason. It takes the single lead
position and starts watching. Check history, open questions, reviews and
orphaned claims immediately. A version alone cannot displace a team lead via
ordinary coordination. Finish a completed team with `op=uncoordinate id=…`,
then remove watches. The project retains its rules. A new lead can reopen
the released team with `op=team`.

**Limits.** Team mode coordinates cooperative agents using this tracker.
The lead must stay active to dispatch work and decide. A wait returns state
and suggested next steps. It cannot wake a terminated lead, verify a human
decision, stop a direct filesystem edit, authenticate someone selecting a
different pane, or prevent an older backend from writing. Use the same
updated plugin everywhere and verify the actual work before release.

### Asking for a decision

Use `project escalate TASK --text PROMPT` for one written answer or
`--questions` for a JSON array. Pass `-` to read from standard input.
The same flags on `project task` create a task that starts in **Needs decision**.
Both ask `human` by default, even on a task assigned to a builder. Use
`--assign TARGET` to ask another agent, or `project assign TASK TARGET` to
redirect a pending decision. Its previous notice can no longer be answered.

```sh
project escalate 42 --questions - <<'JSON'
[
  {"type":"single","prompt":"Which format should we use?","options":["PNG","JPEG","SVG"]},
  {"type":"multiple","prompt":"Which pages should be included?","options":["Cover","Notes","Index"],"allow_other":true},
  {"type":"text","prompt":"What should the file be called?"}
]
JSON
```

Each question requires a nonempty prompt. For `single` and `multiple`, supply
distinct one-line labels in `options`. Either type can include `allow_other`
to offer a write-in. Provide at least two choices including that write-in.
No option starts selected. Each question requires an answer.

The board stores the pending form in `decision_questions` and a readable
summary in `decision_request`. After saving, `project show TASK` includes
a decision comment with `decision_answers` in question order. Each entry
contains the prompt, type, and either `text` or the selected labels in
`choices` and any write-in in `other`. A write-in can stand alone.

Mesh offers buttons for a single choice with two to six short options.
Answer grouped questions in one written message. The board keeps the
original text, message ID, sender registration, host and version in
`mesh_reply` on the comment. A written answer that does not map to a
single form entry is recorded as text without `decision_answers`.
Only the original mailbox on its original host can answer the current
version. Changes to the task or lead invalidate older decision requests.
The clock retries delivery for about a day. The viewer remains available.

### Team operations

| Operation | Inputs and result |
| --- | --- |
| `team` | `project`, positive `wip`, optional project `version`. Start or resize the team without dropping below active usage. |
| `join` | `project`. Register this block as pending or refresh its existing entry. |
| `assign` | `project`, numeric `member`, `role=builder\|reviewer\|ux\|remove`, optional `lane` and project `version`. |
| `give` | Task or lane `id`, Mesh `assignee` (empty to clear), optional `version`. On a lane it sets the [lane lead](#merge-compact-and-delegate). Task creation also accepts `assignee`, and lane creation `lead`. |
| `ask`, `answer` | Task ID for a question, question comment ID for its answer, both in `id`. Supply `description`. |
| `request_decision` | Task `id`, current `version`, `questions` as a JSON array encoded in a string, optional `assignee` and optional open member question ID in `question`. Moves the task to Needs decision. |
| `ttl` | Task `id`, current `version` and positive integer `ttl` for the total return limit. The task reports remaining `ttl` and original `return_limit`. |
| `review` | Task `id`, submitted task `version` and findings in `description`. Returns the review comment. |
| `recover` | `project`, current project `version`, replacement reason in `description`. Returns the team snapshot. |
| `brief`, `wait` | With `project`, includes `team` on managed projects, with each lane's lead under `lane_leads`. Read empty lists as absent or empty collections in Rex JSON. |

## Merge, compact and delegate

Three operations change the shape of a board, and a lane can have a lead. They run under the
board lock like every other write, also on a master or another computer, and a team project
accepts them from its lead only.

```sh
project merge TARGET SOURCE [SOURCE …] [--join-lanes]   # each source in turn, one line each in the reply
project merge-lanes TARGET_LANE SOURCE_LANE [SOURCE_LANE …]
project compact PROJECT [--dry-run]
project lane PROJECT "Docs" --lead docs-dev              # a new lane with a lead
project assign LANE docs-dev                             # name or change the lead. --anyone clears it
```

**Merge projects.** Every lane of the source, with its tasks, comments and artifacts, moves under the
target. IDs stay, so links, cursors and open records keep working. With `--join-lanes` a source lane
whose title equals a target lane's, ignoring case, is merged into that lane as `merge-lanes` does.
The source's own comments move too, and its description becomes a comment of the target that starts
with “Merged project #S “Title””. Its project prerequisites move to the target, without the links that
would point the target at itself. Watches move. Events of the moved work now belong to the target
project, so its History and timeline show them, and one `merged` event records the merge. The
source project is then removed the way delete removes one, without what moved. The target may have a
team. Moved tasks are new work in it, with the usual return budget.

The board refuses, and changes nothing, when the source equals the target, when either is not a project,
or when the source has live coordination that a move would orphan: an active team, a registered
coordinator, open reminders, or tasks claimed in progress, in review, integrating or blocked by an
owner. Finish the source with `project finish`, or release the claims and cancel the reminders, first.
A project prerequisite cycle that the merge would create also refuses it.

**Merge lanes.** Both lanes must belong to the same project. Tasks keep their claims, status,
prerequisites and file scopes. Lane comments and artifacts, watches and team members restricted to
the source lane move to the target lane. The target keeps its own time limits, and takes the source's
lane lead only when it has none. The source lane is removed. One `merged` event records it.

**Compact.** Throws away what was intermediary and keeps what the work was and what came of it. It
keeps the project, its lanes and its tasks with their IDs, titles, descriptions, status, priority,
color, icon and `superseded_by`, every live artifact, and for a closed task without an artifact its
last comment as the result. It removes all other comments, every history and timeline event of the
project (one `compacted` event stays, with the counts), dependencies of its items, watches, read
positions, reminders and deliveries, team state, file scopes, comment requests, inquiry receipts,
claims and assignments, lane leads and detached artifacts. Dependencies that other projects have
on its tasks stay. Unfinished tasks keep their description. The versions of the kept items change, so
an editor that holds an older one has to read again. Compact is the only operation that discards
history without deleting the project, and it cannot be undone.

It refuses while the project has an active team, a coordinator, claimed tasks, or tasks that wait for a
decision, and says to run `project finish` or settle them first. `--dry-run` reports the same counts
and changes nothing.

**Lane leads.** A lane can name a lead: a Mesh agent by name or address, or `human`, resolved like a
task `assignee`. The project lead sets it with `project lane … --lead`, `project assign LANE TARGET` or
the `give` operation, and clears it with an empty target. The lead of a lane hears about the lane's
tasks instead of the project lead: questions, submissions, reviews, returned claims and the
second [time limit](#time-limits) alert. The project lead still hears about blocked tasks, and about
escalations and decisions. In a team, the lane lead, when it is a Rex pane, has the lead's rights for
the tasks of that lane only. It answers questions, moves tasks, edits, plans and assigns them,
creates tasks in the lane, and gives roles restricted to the lane to pending members or releases the
ones restricted to it. Integrating, closing reviewed work, the lane itself, other lanes and finishing the
project stay with the project lead. A lead outside Rex, or `human`, is told but holds no rights.
`list kind=lane`, `show`, `brief` and the team roster return each lead as `lead`, and `project show`
lists it beside the lane.

## Plan and claim work

The direct-completion example below uses an ordinary project. Run from the agent's Rex pane. Each contribution records the full block ID and the pane name at the time of the action.
A named Rex pane uses its label. A default shell pane uses its terminal title when available.
Claims keep the name used when the work was taken. Later edits and comments keep their own snapshots.
An explicit `agent` remains a separate role. Older history retains its original agent and block ID.
When using a detached runner, explicitly target the verified agent pane.

```sh
project create "Search"
project lane PROJECT "Indexing"
project task LANE "Build index" --path search:src/index --priority 10 --ready
project task LANE "Verify index" --needs BUILD --ready
project claim PROJECT --lane LANE
project comment BUILD "Index built. Corpus checks passed."
project move BUILD done
project edit LANE --progress-minutes 120
project tasks PROJECT --lane LANE --status todo
```

### The project command

`project` runs from an agent's Rex pane and prints one line of JSON without empty fields. An error is `{"error": "…"}` with exit code 2. `--human` prints readable text, colored on a terminal, with errors on stderr.

- **Who acts.** An agent on the mesh acts for the pane that mesh verified. Otherwise the board uses `REX_BLOCK`. A Codex agent has to join mesh first, because its shell can carry the block of another pane.
- **Which board.** The one of the current folder, also when the pane was opened elsewhere. `--repository DIR` picks another. An ID such as `12@hub` picks the one on that computer.
- **Who hears.** The commands in this table send one mesh message to each person listed. `told` in the reply names them with the receipt. The board change stands when a message or the lookup before it fails, and `not sent` gives the reason. Don't repeat the command then.

| Command | Tells |
| --- | --- |
| `join` | The lead |
| `ask`, `review` | The lead of the task's lane, or the project lead when the lane has none |
| `submit` | The reviewers of the lane and the lead of the lane, or the project lead |
| `answer` | Who asked |
| `assign PROJECT MEMBER ROLE` | The member |
| `assign LANE TARGET`, `lane … --lead TARGET` | The new lane lead |
| `move` | The task's owner, when someone else moves it, except to integrating. The lead of the lane, or the project lead, when the owner returns it. Both leads, when the owner blocks it |
| `finish` | Every member |

`merge`, `merge-lanes`, `compact`, `attach` and `attachment` tell nobody. `show` adds the mesh address of the lead, the members and whoever asked a question, and lists each lane with its lead. `project --help` lists all commands.

### Images

```sh
project attach ID FILE [FILE …] [--title T] [--description D]   # image files of a project, lane or task
project attach ID --clipboard                                   # the image on this computer's clipboard
project attach ID - [--name NAME]                               # image bytes on standard input, NAME defaults to stdin.png
project attachment ARTIFACT [--output PATH]                     # save an attached image, print its path
```

`attach` uploads the images to the board (see [Attached images](#attached-images)) and prints the artifact with its `attachment` details. Several files print `{attached: […]}`, and all are checked before the first is sent. A file that is not an image is refused with a hint to attach it by location (`project submit` or `project api attach … location=…`). `--clipboard` reads the computer the command runs on: `pngpaste` or the macOS pasteboard (a TIFF becomes a PNG), `wl-paste` on Wayland or `xclip` on X11. Without an image there it fails with a clear error. `attachment` saves the image to `PATH` (a file, or a folder; the default is the stored name in the current folder), so that an agent can look at it. Artifact IDs are in `project show`, where each image has its name and size.

### Operations

`project api OPERATION key=value …` runs any operation below and prints its unshortened reply. Scripts can call the same API through Rex:

```sh
rex do -b "$REX_BLOCK" task_tracker op=queue project=42 --json
```

Use `--args @file.json` or `--args -` with `rex do` for a structured request,
including multiline descriptions. Item IDs are positive integers. Edits to
shared work record the originating agent and Rex block. Subscriptions and
acknowledgements belong to the caller's block.

| Operation | Arguments and result |
| --- | --- |
| `create` | `kind=project\|lane\|task\|comment`. A lane takes a project `parent` and an optional `lead`, a task takes a lane, and a comment takes a project, lane or task. Work items require `title`. A comment requires its body in `description`. A project or lane takes the [time limits](#time-limits) `blocked_minutes`, `progress_minutes` and `review_minutes`, from 1 to 525600. |
| `get`, `update` | `id`. Update any combination of `title`, `description`, `color` (#RRGGBB), `icon`, the task's `status` and `superseded_by`, or the time limits of a project or lane, where 0 removes one. Pass the last observed `version` to detect intervening changes. Projects and lanes return the limits that apply as `time_limits`. A timed task returns `status_since`, `limit_minutes` and the Unix time of the next step as `timeout_due`. `timeout_stage` is `owner` or `lead` once they were warned, `timeout_lead_next` is true while the next warning goes to a lead other than the owner, and `timeout_missed` is true if that message did not arrive. `show`, `list`, `claim` and the `tree`, `work` and `details` screens return the task fields too. |
| `set_limits` | Project or lane `id`, current `version` and one or more time limits. For the interactive board only. |
| `show` | `id`. Returns `item` and the first 100 entries of each related list under `pages` in one board read. Lanes have comments, artifacts and tasks. Tasks have comments, artifacts, needs, paths and conflicts. `project show` fetches any remaining pages. |
| `list` | Required `kind`, optional `project`, `lane`, `parent`, effective `status`, `limit` and `cursor`. The `needs decision` filter checks workflow status even with unmet prerequisites. |
| `screen` with `tab=decisions` | Optional project `id` and paging. Returns the pending questions, their destinations and a total `decision_count`. |
| `claim` | Required `project`, optional `lane` and `task`. Takes the specified task assigned to this pane or the highest-priority eligible todo task (oldest ID on a tie), sets it in progress and records its owner. Returns `claimed` and, on success, `task`. Returning a task to todo or backlog clears its claim and assignment. |
| `queue` | Required `project`, optional `lane`, `limit`, `cursor`, `revision`. Returns claimable tasks in claim order. Pass the first page’s revision on later pages for a consistent traversal. A revision mismatch asks the caller to restart. |
| `prioritize` | Task `id`, signed 32-bit integer `priority`, optional `version`. The default is zero. |
| `scope`, `unscope` | Task `id`, `repo`, `path`, optional `version`. Declare or remove a repo-relative path. Returns the task and its updated version. |
| `scopes`, `conflicts` | Task `id` and optional paging. Lists its declarations or the overlapping reservations, including the task, owner and Rex block to contact. |
| `coordinate`, `uncoordinate` | Project `id`, optional `version`. Register or release the coordinator. A takeover on an ordinary project requires the current project version. Team projects use explicit recovery. Taking the role watches the project. |
| `brief` | Required `project`, optional paging. Returns coordinator contact, project version and per-lane counts by effective task status. Use `queue` for file-aware availability. |
| `watch`, `unwatch` | Item `id` for a project, lane or task. A new watch defaults to future changes. With `watch`, pass an optional `since` event ID (zero for full replay). Retrying preserves the original starting point. |
| `watches`, `inbox` | Optional paging. Lists this block’s subscriptions or unread matching events, oldest first. Pass `project` to scope inbox and wait. Overlapping subscriptions deliver each event once. |
| `wait` | Same result as `inbox`, plus `timed_out`. Waits for matching unread changes up to `timeout` seconds (0–60, default 15). |
| `remind` | Project `project`, reminder text in `description`, and either `delay` in seconds or an ISO 8601 `due` time with timezone. Returns the reminder ID and Unix deadline. |
| `reminders`, `cancel_reminder` | List by `project` with optional paging. Each row includes its status, recipient count and confirmed agent delivery count. Cancel a scheduled reminder by its reminder `id`. |
| `ack` | `cursor` is the last processed inbox event ID. Marks matching events through that ID as read for this block. Supply `project` to acknowledge only that project. Retrying is safe. |
| `attach` | Item `id`, `location`, optional `title`, `kind`, `description`, `version`. The same item and location identify an artifact. Identical writes keep its ID, author and version. Changed metadata records an attributed edit. |
| `artifacts`, `detach` | List with `id` and optional paging. Detach with the owning item’s `id`, the `artifact` ID and optional item `version`. The audit history retains the reference. Image artifacts carry `attachment: {name, size, mime}` (no bytes, and `missing` when the file is not on this board). Detaching removes the image file once no artifact names it. A location that starts with `attachment:` belongs to images, and `attach` refuses it. |
| `attach_image` | Item `id` (project, lane or task), `name` (the original file name), `data` (the image as base64), optional `title` (default `name`), `description` and `version`. Creates the artifact `kind=image`, `location=attachment:<stored name>` and stores the bytes on the board’s computer under [`.attachments/`](#attached-images). Returns the artifact and `attachment: {name, size, mime, width, height}` (the pixels only for PNG, JPEG and GIF). An image of the same bytes on the same item is the same artifact. Team rules for `attach` apply. Instead of `data`, a large image can name an `upload` that `attachment_part` filled. |
| `attachment` | Image artifact ID in `artifact` and optionally its item in `id`. Returns `{name, size, mime, data}` with the image as base64, for a viewer on another computer. With `offset` and `length` (bytes) it returns that slice with its `offset`, and `size` stays the whole size. An artifact that is not an attached image is an error. |
| `attachment_part` | `upload` (16 to 80 letters, digits or hyphens that you choose), `offset` and `data` (base64, at most 1 MiB decoded). Adds the next part of an image that is too big for one request, and answers `{upload, size}`. A part can be sent again, and a part out of order is refused. Finish with `attach_image` and the same `upload`. Unfinished uploads go after an hour. |
| `depend`, `undepend` | `id` is the waiting item. `requires` is its prerequisite. Link two tasks or two projects. Adding or removing the same edge twice is safe. |
| `dependencies` | `id`, optional `limit`, `cursor`. Lists direct and inherited prerequisites with their satisfaction and current state. |
| `history` | Optional `id`, `limit`, `cursor`. Project and lane histories include their descendants. A task history includes its comments. Omit the ID for changes across all remaining projects. |
| `timeline` | Optional scope `id`, `limit`, `cursor` and `actor_event`. Pass an event ID in `actor_event` to follow its originating block across pages. Entries include the subject, actor, summary, excerpt and source event ID. |
| `event` | History entry `id`. Returns that change, its timestamp, agent and originating block. Pass `live=true` to include the board revision from the same snapshot. |
| `revision` | Returns the latest committed event ID. Pass `since` and an optional record `id` for the most recent contribution in scope since that revision. |
| `search` | Pass `query` and the active `tab`, with its `id` or timeline `actor_event` when applicable. Results use the same cursor and scope as the tab. Search on `tree` includes folded work and comments within the requested scope and pages by item ID. In the viewer, press **/** and type. The active tab updates after a short pause. **Enter** opens the selected match and **Esc** restores the original list. |
| `screen` | Optional item `id`, `tab`, `limit`, `cursor`. Root API views are `projects`, `tree`, `history`, `timeline`, `inbox`, and `ready`. Record API views include `details`, `work`, `comments`, `dependencies`, `history`, `timeline`, `artifacts`, `scopes`, and `conflicts` where applicable. Timeline accepts the same `actor_event` filter as the API. The root `tree` tab returns rows in outline order plus ancestor `context` on continuation pages. Pass `folded` as comma-separated branch IDs to hide their descendants. On the same view, pass the last `revision` as `since` and any `watch_revision` as `since_watch` to detect both public and private changes. With `screen` or `revision`, use `since` and `timeout=0..60` to wait for a commit. |
| `cancel` | Task or lane `id`, optional `version`. Cancels the task, or every unfinished task in the lane. Finished tasks keep their status. |
| `merge_projects` | Target project `id`, source project `from`, optional target `version` and `join_lanes`. Returns `{merged: {project, from, lanes, tasks}, item}`. See [Merge, compact and delegate](#merge-compact-and-delegate). |
| `merge_lanes` | Target lane `id`, source lane `from` in the same project, optional target `version`. Returns `{merged: {lane, from, tasks}, item}`. |
| `compact` | Project `id`, optional `version` and `dry_run`. Returns `{compacted: {project, lanes, tasks, removed: {comments, events, artifacts, links, other}}, dry_run}`. Irreversible. |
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
`project wait` waits as long as it takes.
Process events in order, then acknowledge the last processed ID. The coordinator
can contact the event’s originating block for an immediate decision.

**Delivery reminders.** To ask for a handoff in 30 minutes, run this from your pane:

```sh
project api remind project=42 delay=1800 'description=Please post your delivery update and link the artifact.'
```

Use the real project ID, such as `project=42@hub` for a board on another computer. The authority runs
one Rex timer while reminders are pending, independently of open viewers. When due,
every Rex block that has contributed to the project by then receives one durable notification.
The reminder also goes to each agent over mesh, on whichever computer it runs.
A closed pane or unreachable return route leaves the reminder in the agent’s inbox. Project deletion
removes pending reminders and inbox entries. After an authority restart, the next Tasks request resumes overdue work, including time limits.
Deadlines and cancellation appear in project History.

**Deliverables.** Attach a reference to an accessible file, patch, commit, report
or URL. Include the repository, host or worktree in the description when needed.
The tracker stores the reference and authorship. Files stay at their original
location. Review the actual output before marking the task done.

## Work across computers

Agents on any of your computers can work on one project. There is nothing to set up
beyond [Mesh](../../docs/mesh.md) and a clone of the repository. The board stays on the
computer where the project started, and mesh carries requests and notices.

```sh
project list             # the projects for this repository on every computer
project show 12@hub      # an ID from another computer works in every command
project join 12@hub
project claim 12@hub
```

- **IDs** belong to one board. An ID from another computer reads `12@hub`, in replies and
  in messages, and works as it is from anywhere. On hub itself `12` is enough.
- **The same repository** means the same origin and root commit. A folder without Git
  matches the same folder below home. Requests never open another folder.
- **One board** for each repository on a computer. Worktrees share it. When two separate clones there have
  projects, also finished ones, others get an error that names both, because an ID could mean either. Delete those of one clone.
- **Access** covers every computer in your mesh. Each can read and change every board
  that it can name by a repository.
- **Handoffs and notices** arrive as mesh messages on whichever computer the agent runs.
  The board writes as `project@hub`. Reply directly to an assignment or question
  using its message ID. Other notices point to the board. An agent outside
  Mesh can still read its board inbox.
- **An unreachable board** gives an error, and a change that was not sent says so. When
  the reply was lost, check the board before you repeat a change.
- An earlier release of Mesh on either computer can't carry boards. The error names the computer to update.
- An artifact path still refers to the computer or worktree where its author put it.
- `--board hub` picks the computer for a command without an ID, such as `project --board hub create "Search"`.
  It needs a board for the repository there.

The viewer finds the board too. When the repository has no projects here, it opens
the board of the computer that has some, and **F3** lists them all. Once an agent has written
to a board, Tasks opens that one from its pane. The badge reads **Mesh →** and the computer.

### Tasks master over SSH

Where Rex hosts reach each other through `ssh://` addresses, one of them can hold every
board. Choose **Tasks: Make Master** there, or run `rex do task_master`. Others find it
through their Rex host list and use it without `--board`. When it can't be reached, the
board shows the checkout's copy read-only and writes fail. `rex do task_master on=false`
removes the mark. `REX_TASKS_MASTER` or `tasks.master` in `~/.dotfiles/config.yaml` overrides it on one machine.

### Message an agent

Use `mesh` for messages between agents. Each agent joins once from its own
pane, and a team shares one workspace and one channel. The board keeps
assignments, questions, reviews, decisions and evidence. A message only tells
someone to look or act. See `mesh --skill` for commands and etiquette, and the
development-team skill for which way each kind of team message goes.

### Rex delivery actions

Explicit Rex delivery actions remain available to older clients. The board
clock sends its notices through Mesh.
`agent_message` finds the pane by label on this host, or through the board's
contacts on another host, and returns a receipt: `delivered`, `queued`, `held`
or `failed`. It never types over a draft it can see, or into a pane without an agent. A held
message is retried for 24 h, and `rex do agent_message flush=true` retries now.
A message for a host this one can't reach goes to the master (`held_on` in the
receipt). The master keeps it until that host's agents next use the tracker.
A registered Codex thread receives messages through its native queue. When
there is no registration, the extension can paste into an empty Codex prompt.
Terminal delivery never types over a draft it can see. A dim suggestion is not a draft. It
pastes a long message in pieces, because both agents fold a long paste into a
placeholder, and reads the input box after each one. A long input scrolls and
shows only its end, so the pieces are small enough for the box to show each one
whole. Only a message near the length limit in a small pane gets larger ones. It
waits **500 ms** (one second for Codex), checks the agent and sends Enter
separately, then confirms that the input was submitted and presses Enter again
if it was not. A message that cannot be submitted is removed from the input, so
it does not hold later ones. If the pane shrank too far to do that, the next
delivery after it has grown removes the message first, provided the input shows
nothing else. Text that someone else changed is left alone. Line
breaks become spaces in a message with too many lines, and one over about
10,000 characters fails before anything is typed. Claude Code cuts its input box
off in a short pane. With 11 rows or fewer, line breaks become spaces. With 10
or 11, input with the cursor moved off the last row counts as a draft. From 10
rows up, so does input with rows hidden below the visible ones.

With fewer than 10 rows the end of the input is out of view, and the message is
typed and submitted anyway. **Words you typed that the pane hides are sent with
it.** A draft you can see still holds the message: its first row shows from 6
rows up, and the `↑ N more` of a draft over three rows from 4 rows up. An open
dialog also holds it, because Enter would answer it.

A lost remote receipt can still cause a retry. For board notifications
Codex registers the verified block at startup and after switching threads.

```sh
rex do -s "$session" -b "$block" task_contact thread="$CODEX_THREAD_ID"
```

## Status and completion

Tasks start in `backlog`. Supply an optional positive `ttl` at creation.
Create a task with `status=needs decision` or escalate an existing task with
`request_decision`. Both require [structured questions](#asking-for-a-decision).
The other writable statuses are `backlog`, `todo`,
`blocked`, `in progress`, `in review`, `integrating`, `done`, `cancelled`
and `superseded`. The API also accepts `superseeded`. Superseding requires
another task's ID in `superseded_by` in the same write. Cycles, including
cycles across project and task dependencies, roll back the whole change.

An unfinished task with an unsatisfied prerequisite gets the effective status
`unmet prerequisites`. Its requested workflow status resumes when those inputs
clear. Manual `blocked` covers a blocker that an agent needs to clear. It has a
[time limit](#time-limits), as do `in progress` and `in review`.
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
  .attachments/0123456789abcdef-shot.png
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
(coordination state, time limits, links and cursors), `.history/` (audit events) and `.attachments/` (the images that artifacts name; a copy without it shows them as missing). The tracker
locks the board during a request and finishes an interrupted file transaction
on the next access. Keep `.lock`, `.clock`, `.clock-2` and `.pending.json` local. Newly
created boards are Git-ignored by default, and `.attachments/` has a `.gitignore` of its own, because its files are binary.

### Attached images

An image is an ordinary artifact of kind `image` whose location is `attachment:<stored name>`. The bytes live only on the board’s computer, in `.tasks/.attachments/<first 16 hex of the SHA-256>-<name>`. The name is the original one cut to at most 60 characters of `A-Za-z0-9._-`, with the extension of what the bytes are. The same bytes are one file, however often and under whichever name they are attached. The board writes the file before it saves the artifact, outside its journal, and never leaves one behind when the request is refused.

- **Accepted** by content, whatever the name says: PNG, JPEG, GIF, WebP, BMP, TIFF and HEIC, up to 20 MiB each and 200 MiB for all images of a board. An SVG is refused, because it can hold scripts, and so is anything else (`Not an image`).
- **Removed** when no artifact names the file any more: by `detach`, by `delete` of the project, and by `compact`, which also clears files that nothing names. `merge_projects` and `merge_lanes` keep the files, because the artifacts move with their items.
- **Read** with the `attachment` operation, also from another computer, or `project attachment`. Every list of artifacts (`show`, the screen tab, history, search) shows an image with its name, size and type and never sends the bytes.
- **Over the wire.** Over SSH and the Tasks master an image is one request of up to 28 MB, and the waiting time grows with its size. A mesh frame is smaller, so the store sends an image to a board on another computer in parts of 384 KiB (`attachment_part`, then `attach_image`) and reads it back the same way. `rex do` takes 1 MiB of arguments at most, so `project attach` and `project attachment` work in such parts too. A board can only be read and written by a backend that knows these operations.

## Development

The store is the `tasks` package of the [Python backend](../../backend/rexbackend/tasks/)
(standard library only), described in [docs/tasks.md](../../docs/tasks.md). Its
tests live in `backend/tests/test_tasks_*.py`
(`python3 -B -m unittest discover -s backend/tests` from `.config/rex`); the
end-to-end tests drive the same CLI (`tests/tasks.py`, `tests/task_*.py`). The
viewer and actions stay in Lua; their busted specs (`busted` from `.config/rex`)
live in `tests/*_spec.lua`.
