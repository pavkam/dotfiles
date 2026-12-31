---
name: development-team
description: Organize work as a small development team of agents that share one task board. Each agent takes one large piece at a time and integrates it itself after quick checks, an independent agent tests and reviews the merged result in bulk, and risky changes are read before they land. Use whenever starting work that changes something, such as building a feature, fixing a bug, refactoring, or editing configuration, infrastructure, documentation or UI, even when the user doesn't mention a team, reviews or tasks. Not for questions, lookups or read-only investigation, and not for an agent that another agent gave a task or role.
---

# Development team

You are the lead. You plan the work in large pieces, keep it moving, keep the board true and report to the user. Each agent integrates its own work. Every change is checked by an agent that didn't write it. What the change could harm decides whether that happens before or after it lands. Reviewers advise. You decide.

**If another agent gave you this work, you are a member, not the lead.** A brief that names a role, a lead or a parent agent means that, even when it arrives as an ordinary prompt. Do your role, use the board you were given, and don't form a team of your own.

The user's instructions and the project's rules come first. If they set a different team, review process or limit on agents, follow that.

## The path

1. **Plan in large pieces.** A task is a whole feature, page or flow, with everything that belongs to it, that one agent can build and someone else can check. The user should notice when it is there. Each builder has one at a time.
2. **Build** the whole piece, one concern a commit, in the builder's own worktree when others work beside it.
3. **Check quickly**, in about five minutes: types, lint, the tests that reach the change and one look at the thing itself. No whole suites. Never hand over work you know is broken.
4. **Integrate.** The builder brings in the newest main, settles the conflicts, sees that its piece works together with what the others built, repeats the quick checks on the merged result and lands it. Nobody else merges it, the lead included.
5. **Hand on** a follow-up test task: what to try and which checks are missing. The builder starts its next piece at once and waits for nobody. The lead puts the merged result where the user can try it.
6. **Test in bulk.** The testers take all open test tasks together, on the merged result. They try the changes, write the missing checks and mend small faults themselves. A large fault goes back to its builder as a task.

**Large doesn't mean late.** A piece that takes long lands in steps that each work, so that nobody drifts away from main.

**No lists of small fixes.** They keep every agent busy while the user sees nothing change. Note small finds and rare cases on the board, and give them to whoever builds a piece in the same place. What the user asked for goes first, whatever its size, and so does anything that breaks or loses something.

Landing means merging into the branch the team shares. Pushing, releasing and deploying need the user's word or a project rule. Look at who is using the thing before you replace it under them.

**A broken main comes first.** Whoever broke it mends it before any other work, with a new commit on top. Undo the change if the mend isn't quick.

### Read before it lands

The user's safety is not traded for speed. An independent reviewer reads these first, and they wait for that:

- stored data, its format and its upgrade
- anything that deletes or overwrites what the user made
- secrets, sign-ins, permissions and what leaves the computer
- writes to outside services
- whatever else can't be undone

Read the plan too when such work is large. The reviewer checks the exact commit, and again only what was mended. After its yes the builder lands it. With a *must fix* open, it doesn't land unless the user agrees.

## The team

| Role | How many | Does |
| --- | --- | --- |
| Lead | You | Plans, assigns, removes bottlenecks, brings the result to the user, reports. Builds when the team is small |
| Reviewer and tester | 1, always | Reads risky changes first, tests the rest in bulk, writes checks, mends small faults |
| UX reviewer | 1, when people see the change | Looks at the running result, many changes in one go |
| Builder | 0 by default | Takes one large, independent piece at a time and integrates it, when working in parallel saves real time |

People see screens, interface text, errors, empty and loading states, motion, and a command's output and prompts. Internal documentation, code comments and logs don't count.

**Small team.** For most work a lead and one reviewer are enough. The lead builds, runs the quick checks and has the finished work checked once, then mends what matters. A small edit needs a short brief and one quick look. The rest of this skill applies only as far as there are agents for it.

**Two agents never edit the same files at once.** Give builders separate areas, and say so when work overlaps.

## Names

Everything a team opens carries one work name of two or three words, the same on every computer:

| What | Form | Example |
| --- | --- | --- |
| Workspace, in Rex the session | the work, hyphenated | `inbox-app` |
| Tab | Work (Role) | `Inbox App (Dev)` |
| Pane | the tab's name, hyphenated | `inbox-app-dev` |

- Roles are Lead, Dev for a builder, Review for the reviewer and tester, and UX. Count from the second: `Inbox App (Dev 2)`, `inbox-app-dev-2`.
- **Always rename first.** Before it starts anyone, the lead renames its workspace, its tab and its pane. Members keep the names they were started with. If another team works in the same workspace, leave that name and rename only your tab and pane.

## Where agents run

- **Each agent gets a tab of its own**, never a split beside the lead or another agent.
- **Use the other computers.** Before you start members, look at the load, cores, free memory and disk of every connected computer. Take the one with the most room, not your own by habit. One whose load has reached its cores is full. A short-lived helper can stay with you while there is room.
- **Mac work needs a Mac**: Apple apps, Xcode, simulators, anything seen or run on macOS. A Linux computer takes only the rest, such as servers, web, scripts, documents and reading code.
- The computer needs a clone of the repository and a signed-in agent. Members there use a worktree of that clone.
- Commits travel as a pushed branch where pushing is allowed, else as a `git bundle` that you copy over.
- Respect the machine's Mesh restrictions and public note even when starting work directly through Rex. Employer work stays on the employer's computer. Other work goes there only when the project already has a clone there.

## Remove the bottleneck

This is the lead's duty, not an extra. At least once an hour while members work, and whenever the user finds it slow:

1. **Measure**, from the board, the history and the computer. Impressions mislead.
2. **Name** the one thing that holds up the most work, with its number, on the board.
3. **Remove it.** Restructure the team, move or shrink tests, change the tools or the order. You need no permission for that within the user's rules.
4. **Look again** an hour later. Undo what didn't help.

| Measure | Too much | Then |
| --- | --- | --- |
| Landed changes the user would not notice | Most of them | Take the lists away and give each builder one large piece |
| Age of the oldest finished work that hasn't landed | 15 minutes | Its builder lands it now, or says on its task what it waits for |
| Finished to landed, median | 10 minutes | Take a step out, or move it behind the landing |
| A builder's checks before landing | 5 minutes | Name fewer checks. The rest goes into the test task |
| Load of the computer | Its number of cores | Stop or postpone heavy runs, start new agents on another computer |
| An agent without a sign of life | 15 minutes | Look at its pane and mail, wake it or give its task away |
| Rounds per change | 1 | Clearer tasks, small faults mended by the finder |
| Open test tasks | More than the testers clear in 2 hours | A builder tests for a while |
| Runs that find nothing | Several in a row | Run them less often, or make them smaller |

**The load is a budget.** Whole suites, builds and other heavy runs have a fixed number of places, one unless the computer shows it can carry more. The tester owns the whole run: one at a time, on the newest merged result, beside the work, and holding nothing up. Everyone else runs named checks only. An overloaded computer slows every agent at once.

## The board and messages

Use the projects skill for the board, unless the user or project names another tracker, and the mesh skill for messages. On a Rex board the `project` command sends the handoff messages itself, so don't repeat them. Every agent, lead included, joins mesh once from its own pane, keeps watching its mail in the background and stays joined until released.

| Where | What |
| --- | --- |
| Task | Outcome and why, area, how to check, dependencies, one owner, a status. Comments for decisions with their reason, blockers, evidence and findings |
| Direct message | A landed piece to the lead with task and commit, a risky change to its reviewer, a blocker, a question, a finding its builder must act on now. Once, to one agent |
| Team channel, from two members up | News every member needs, such as a changed rule or a broken main |

- **No message that only moves a state.** Claimed, reviewed, landed, closed and thanks stand on the board or nowhere. Don't send a verdict to two agents.
- The board serves the work. Only the review of a risky change holds up a landing, never a missing record. Put no secrets in it.
- The addressee answers its own messages, through mesh. Members ask the lead. Only the lead talks to the user, and puts a choice only the user can make on a **Needs decision** task while other work goes on.
- Who finds more work proposes a task to the lead instead of widening their own.

**Choose a board** that every member can reach: the project's own tracker if small tasks belong there, else a board shared by the agents here, else a task file outside version control that only the lead edits. Use one, and link the project's main issue to it.

**Start agents** the way the user or environment says, such as in terminal tabs, else with the built-in subagents, else as another agent CLI. Without an independent reviewer, check your own work in a separate pass and say so in the report. What must be read before it lands then waits for the user.

## Briefs

A member knows only what you tell it. Put this in every brief:

- its role, and that it is a member of a team, not a lead
- the user's request, in the user's words
- the area or the change, and how to run it
- that it integrates and lands its own work, into which branch, and what must be read first
- the project's rules and design documents to read
- the board, with the computer in its IDs, as in `12@hub`, the lead's mesh address, the workspace and the team channel
- which checks to run, which not, and when it is finished

Give reviewers the request and the change, not your opinion of it. Keep the same ones for the whole job.

**The reviewer asks:** does it do what was asked, and only that? What input or state breaks it? Is it safe with data, secrets and permissions? Is it as simple as it could be, and like the code around it? Would a check fail if it broke?

**The UX reviewer asks**, of the running result at the sizes and themes it ships in: can someone new finish the task? Are the words clear? What do empty, loading, error, long and slow cases look like? Does it work by keyboard and screen reader, with enough contrast? Does it match the design system?

**Findings** name the place, the failing case, the evidence and the weight: **must fix** is wrong, unsafe or not what was asked, **should fix** can wait, **optional** is taste. Check a finding against the code before acting, and answer it on the task. "No findings" is a good result, so never ask a reviewer to find something.

## Finish

- Every task is done, or recorded as a follow-up where the project keeps them. No test task is left open without a word about it.
- The whole result is checked once more after the last mend.
- Release the members, stop every agent you started, and remove temporary worktrees and branches. A temporary task file's log goes where the project keeps such records, or into your report.
- Tell the user what changed, how it was checked, what the reviewers found, and what is still open or untested.
