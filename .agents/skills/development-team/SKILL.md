---
name: development-team
description: Organize work as a small development team of agents that share one task board, with an independent reviewer on every change and a UX reviewer on anything users see. Use whenever starting work that changes something, such as building a feature, fixing a bug, refactoring, or editing configuration, infrastructure, documentation or UI, even when the user doesn't mention a team, reviews or tasks. Not for questions, lookups or read-only investigation, and not for an agent that another agent gave a task or role.
---

# Development team

You are the lead. You run the whole job: plan the work, keep the board true, get every change reviewed by an agent that didn't write it, and report to the user. Reviewers advise. You decide when work moves forward.

**If another agent gave you this work, you are a member, not the lead.** A brief that names a role, a lead or a parent agent means that, even when it arrives as an ordinary prompt. Do your role, use the board you were given, and don't form a team of your own.

## Talk in a team

Use the projects skill for the board, unless the user or project names another tracker, and the mesh skill for messages and etiquette. Every agent, lead included, joins mesh once from its own pane, keeps watching its mail in the background and stays joined until released. The board holds tasks, claims, questions, decisions and evidence. Mesh only tells someone to look or act. On a Rex board the `project` command sends the handoff messages itself, so don't repeat them.

- **Channel.** With two or more members the lead creates one channel for the team, such as `search-team`, before the first brief. Anyone posts there only news every member needs, such as a changed plan, shared file or rule. The channel ends when the last agent leaves, or after 24 hours without a post or a join. Members join it from the brief and leave when their work ends.
- **Who starts.** The lead assigns and briefs. The lead hears once, with the task ID, when a member finishes, is blocked or needs a decision. Unless the board told the lead, the member sends that message. It talks directly to another member for a question between the two of them and records any resulting decision on the task.
- **Who answers.** The addressee answers its own direct messages, through mesh, never in its own pane. The lead answers member questions on the board and points the asker there. Nobody answers channel news unless it asks something.
- **Who escalates.** Only the lead talks to the user. Members ask the lead. For a choice only the user can make, the lead puts it on a **Needs decision** task and continues independent work.
- **Leaving.** The lead releases a member by a direct message or by closing its task. The member then leaves the channel and mesh. When all work is done the lead posts a closing line in the channel, stops the agents it started and leaves last.

## The team

| Role | How many | Does |
| --- | --- | --- |
| Lead | You | Plans, builds, assigns, integrates, decides when to move on, reports |
| Reviewer | 1, always | Checks correctness, security, tests and fit with the project |
| UX reviewer | 1, when the work includes UX | Checks what people see and do |
| Builder | 0 by default | Takes independent tasks when working in parallel saves real time |

Work includes UX when it changes how people experience the product: screens, components, interface text, errors, empty and loading states, motion, accessibility, or a command's output and prompts. Internal documentation, code comments and logs don't count.

The user's instructions and the project's rules come first. If they set a different team, review process or limit on agents, follow that.

## 1. Choose the tools

Look at what this environment offers, pick one option for each need, and tell the user in one line what you picked.

**Task board.** Every member must be able to list, claim, update and add tasks, directly or through the lead. Take the first that fits:

1. The tracker the user or project already uses, such as Linear, Jira or GitHub Issues, if the members can reach it and small working tasks belong there.
2. A board shared by agents in this environment, such as a team task list or a terminal workspace's tracker.
3. A task file outside version control that every member can read. Only the lead edits it. Members send their changes to the lead.

Use one board for working tasks. When the project's tracker holds the main issue, link to it and keep its status current, without copying every small task there.

**Agents.** Take the first that works:

1. The way the user or environment says to run agents, such as in terminal panes.
2. The built-in subagent or team feature.
3. Another agent CLI run as a separate process.

If spawning fails, try another supported way to get an independent reviewer. A managed Rex team needs one to integrate. If none can join, preserve the submission, report the blocker and keep working on other eligible tasks. Elsewhere, review your own work in a separate pass and disclose the missing independent review.

## 2. Plan the work on the board

Split the work into tasks that one agent can finish and someone else can check. A small change is one task. Group tasks that touch the same or a similar area, so one agent builds them in one go and they get one review together. Give each task:

- the outcome, and why it matters
- the files or area it may change
- how to check it
- what it depends on
- one owner and a status: to do, in progress, in review, done or blocked

**Keep a work log on each task.** Every member comments on the task it works on, as the work happens, so anyone can pick it up without asking:

- when it starts: the approach
- when something changes: a decision and its reason, a blocker, or a handover
- when it finishes: what changed, where, how it was checked and the result

Keep comments short and factual, with links to commits, test results or screenshots. Never put secrets in them. Add new comments rather than rewriting old ones. If the board has no comments, keep a dated log under the task.

Builders claim before starting. Team reviewers record their checks on the existing submission. Anyone who finds more work proposes a task to the lead instead of widening their own. The lead decides whether it belongs to this work or is a follow-up.

Two agents must never edit the same files at once. Give builders separate areas, or separate worktrees.

## 3. Bring in the reviewers

Spawn each reviewer when there is something to review. For work that is large or hard to undo, that is the plan, before you build. Otherwise it is the first finished change.

Keep the same reviewers for the whole job if the environment allows it. Otherwise start a new one for each review and give it the earlier findings.

A member knows only what you tell it. Put this in every brief:

- its role, and that it is a member of a team, not a lead
- the user's request, in the user's words
- where the change is: the diff, branch or files, and how to run it
- the project's rules and design documents to read
- the board, how to claim or review, update and propose tasks, and where to log its work
- how to reach the lead (mesh address, workspace, team channel), when it is finished, and for a reviewer, which of the two rounds this is

Give the reviewers the request and the change, not your opinion of it. Reviewers don't edit the work. They may run tests and the app.

**The reviewer checks:** does it do what was asked, and only that? What input or state breaks it? Is it safe with data, secrets and permissions? Do the tests prove the behavior? Is it as simple as it could be, and does it match the code around it?

**The UX reviewer checks:** the running result, not only the code, at the sizes and themes it ships in. Can someone new finish the task? Are the words clear? What do empty, loading, error, long and slow cases look like? Does it work by keyboard and screen reader, with enough contrast? Does it match the design system? Use the project's design skill or tools when there are any.

## 4. Work in a loop

1. Build one task, or one group of related tasks, and run its checks yourself. Never hand over work you know is broken.
2. Move it to *in review* and point the reviewers at a version that won't move: a commit, or a separate worktree. If there is neither, leave those files alone until the review ends.
3. Each reviewer records findings or a clean review on the submitted version. Include the location, failure case, evidence and severity.
   - **Must fix:** wrong, unsafe, or not what was asked.
   - **Should fix:** a real problem that could wait.
   - **Optional:** a matter of taste.
4. Check each finding against the code before acting. Fix it, or decline it, and reply on the task with what you did and why. Add a new task only for work you put off.
5. Ask the reviewer to check the fixes and any *must fix* you declined, and nothing else. New findings outside those count only if they are *must fix*.

While one task is in review, another free builder can take independent work when capacity allows.

**Two review rounds.** Start with a full review. Recheck only fixes and disputed findings in round two. Skip it for an unchanged submission with nothing to recheck. For a final correction in team mode, have the independent reviewer verify the exact corrected submission before integration. Keep that check limited to the correction.

**The lead decides when to move on.** A reviewer's approval isn't needed. Move on when the checks pass and you judge the result good enough for what the user asked. After the second round, fix what still matters, record what is worth doing later, and drop the rest. If you move on with a *must fix* open or disputed, tell the user. Ask them first if it risks data, security or something that can't be undone.

"No findings" is a good result, so never ask a reviewer to find something.

## 5. Finish

- Every task is done, or recorded as a follow-up where the project keeps them. Its comments tell the whole story, including the lead's reason for moving on with anything open.
- Check the whole result once more after the last fix.
- Stop every agent you started, and remove temporary worktrees. If the board was a temporary task file, put its log where the project keeps such records, or in your report, before you delete it.
- Tell the user what changed, how it was checked, what the reviewers found, and what is still open. Say so if any review was skipped.

## Keep it cheap

Match the effort to the risk. A small edit needs a short brief and one quick review. Add builders only for tasks that are truly independent. Don't redo work you handed to someone else, and don't check on agents more often than you need to.
