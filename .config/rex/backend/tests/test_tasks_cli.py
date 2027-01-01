"""The project command as agents run it: real panes, the real board store and a real mesh daemon. Only rex is fake."""
import json
import os
import subprocess
import sys
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from mesh_rig import BACKEND, REPO, REX, Cluster  # noqa: E402
from test_tasks_attachments import png  # noqa: E402

PROJECT = REPO / ".config/rex/plugins/tasks/project"
# The Tasks action, as init.lua runs it: the store with the label of the target pane. The rest is the Rex of the mesh tests.
ACTION = r"""
import json, os, subprocess, sys
from pathlib import Path
args = sys.argv[1:]
if "do" not in args:
    os.execv(sys.executable, [sys.executable, os.environ["HOME"] + "/mesh-rex", *args])
block, action = args[args.index("-b") + 1], args[args.index("-b") + 2]
assert args[args.index("-s") + 1] == block and action == "task_tracker", args
if "--args" in args:
    assert args[-1] == "-"
    raw = sys.stdin.read()
    # The real Rex takes 1 MiB of arguments at most.
    if len(raw) > 1024 * 1024:
        sys.exit("Error: the arguments are too large to send: the request is %d KiB, and the server accepts at most 1024 KiB" % (len(raw) // 1024))
    request = json.loads(raw)
    with (Path(os.environ["HOME"]) / "operations").open("a") as log:
        print(request["op"], file=log)
else:
    pairs = [a.split("=", 1) for a in args[args.index("--json") + 1:]]
    request = {k: int(v) if v.isdigit() else v for k, v in pairs}
root = Path(os.environ["HOME"])
if (root / "refuse").exists() and request["op"] in (root / "refuse").read_text().split():
    sys.exit("Error: refused " + request["op"])
label = json.loads((root / "panes" / block[6:]).read_text())["label"]
request.update(pane_name=label, pane_program="claude", directory=str(root / "elsewhere"))
run = subprocess.run([sys.executable, "-B", os.environ["STORE"], "tasks", block, label],
                     input=json.dumps(request), capture_output=True, text=True)
if run.returncode:
    sys.exit("Error: " + run.stderr.strip())
reply = json.loads(run.stdout)
def lua(value):
    # Lua cannot tell an empty list from an empty object.
    if isinstance(value, dict):
        return {k: lua(v) for k, v in value.items()}
    return [lua(v) for v in value] or {} if isinstance(value, list) else value
if reply.get("count") == 0:
    reply.pop("items", None)
print(json.dumps(lua(reply)))
"""


class ProjectCommand(Cluster):
    def setUp(self):
        super().setUp()
        self.executable("mesh-rex", REX)
        self.executable("rex", ACTION)
        self.node("a")
        self.repo = self.root / "repo"
        (self.repo / ".git").mkdir(parents=True)

    def project(self, agent, *args, error=False, text=None, folder=True, **env):
        where = ("--repository", self.repo) if folder else ()
        pane = self.pane("a", agent)
        result = pane.run([sys.executable, PROJECT, *where, *args],
                          {**self.env("a", REX_BLOCK=pane.block, STORE=str(BACKEND)), **env}, text)
        self.assertEqual(result.returncode, 2 if error else 0, (agent, args, result.stdout, result.stderr))
        reply = json.loads(self.short(result.stdout))
        return reply["error"] if error else reply

    def mail(self, agent):
        """New messages, by sender."""
        rows = [(r["from"], r["message"]) for r in self.run_mesh("a", "inbox", agent=agent)]
        self.run_mesh("a", "ack", agent=agent)
        return rows

    def staffed(self, *agents):
        for agent in ("agent-lead", *agents):
            self.join("a", agent)
        project = self.project("agent-lead", "create", "Search", "--wip", "1")["id"]
        lane = self.project("agent-lead", "lane", project, "Index")["id"]
        for agent in agents:
            role = agent.partition("-")[2]
            member = self.project(agent, "join", project)["member"]
            self.project("agent-lead", "assign", project, member, role)
            self.mail(agent)
        self.mail("agent-lead")
        return project, lane

    def test_a_team_hands_work_over_with_one_message_each(self):
        for agent in ("agent-lead", "agent-builder", "agent-reviewer"):
            self.join("a", agent)
        project = self.project("agent-lead", "create", "Search", "--wip", "1")["id"]
        lane = self.project("agent-lead", "lane", project, "Index")["id"]
        first = self.project("agent-lead", "task", lane, "Build index", "--path", "search:src/index", "--ready")
        second = self.project("agent-lead", "task", lane, "Check index", "--needs", first["id"], "--priority", "5", "--ready")
        self.assertEqual((first["status"], second["effective_status"]), ("todo", "unmet prerequisites"))

        joined = self.project("agent-builder", "join", project)
        self.assertEqual(joined["lead"]["address"], "agent-lead@a")
        self.assertEqual(joined["told"], [{"to": "agent-lead@a", "status": "received"}])
        [(sender, text)] = self.mail("agent-lead")
        self.assertEqual(sender, "agent-builder@a")
        self.assertIn(f"project assign {project} {joined['member']} ROLE", text)
        self.assertNotIn("told", self.project("agent-reader", "comment", project, "Hello"))
        told = self.project("agent-lead", "assign", project, joined["member"], "builder", "--lane", lane)["told"]
        self.assertEqual(told[0]["to"], "agent-builder@a")
        self.assertIn(f"You are builder on project #{project}", self.mail("agent-builder")[0][1])
        reviewer = self.project("agent-reviewer", "join", project)["member"]
        self.project("agent-lead", "assign", project, reviewer, "reviewer")
        self.mail("agent-lead"), self.mail("agent-reviewer")

        self.assertEqual(self.project("agent-builder", "claim", project)["task"]["id"], first["id"])
        question = self.project("agent-builder", "ask", first["id"], "Keep the old index?\nI recommend yes.")
        self.assertIn(f"Keep the old index? I recommend yes. Answer with project answer {question['id']} TEXT.",
                      self.mail("agent-lead")[0][1])
        members = self.project("agent-lead", "show", project)["team"]
        self.assertEqual(members["questions"][0]["address"], "agent-builder@a")
        self.assertEqual({m["address"] for m in members["members"]}, {"agent-builder@a", "agent-reviewer@a"})
        self.project("agent-lead", "answer", question["id"], "Keep it")
        self.assertIn(f"Answer to your question #{question['id']} on task #{first['id']}: Keep it",
                      self.mail("agent-builder")[0][1])

        submitted = self.project("agent-builder", "submit", first["id"], "1a2b3c4", "--evidence", "Tests passed")
        self.assertEqual([t["to"] for t in submitted["told"]], ["agent-reviewer@a", "agent-lead@a"])
        self.assertIn(f"project review {first['id']} {submitted['version']} TEXT", self.mail("agent-reviewer")[0][1])
        self.assertIn("No reply needed.", self.mail("agent-lead")[0][1])
        self.project("agent-reviewer", "review", first["id"], submitted["version"], "-", text="No findings\n")
        self.assertIn(f"Review of task #{first['id']}", self.mail("agent-lead")[0][1])
        item = self.project("agent-lead", "show", first["id"])
        self.assertEqual(item["artifacts"][0]["location"], "1a2b3c4")
        self.assertEqual(item["paths"][0]["path"], "src/index")
        self.assertTrue(item["comments"][-1]["description"].endswith(": No findings"))
        self.project("agent-lead", "move", first["id"], "integrating")
        self.project("agent-lead", "move", first["id"], "done")
        self.assertIn("is now done", self.mail("agent-builder")[-1][1])
        self.assertEqual([t["id"] for t in self.project("agent-lead", "tasks", project)], [second["id"]])
        self.project("agent-lead", "move", second["id"], "cancelled")
        released = self.project("agent-lead", "finish", project)["told"]
        self.assertEqual({t["to"] for t in released}, {"agent-builder@a", "agent-reviewer@a"})
        self.assertEqual(self.project("agent-lead", "list"), [])
        self.assertEqual(self.project("agent-lead", "list", "--all")[0]["id"], project)

    def test_the_board_works_without_the_mesh_and_says_who_was_not_told(self):
        project = self.project("agent-lead", "create", "Search", "--wip", "1")["id"]
        self.assertFalse((self.root / "a/mesh.sock").exists())
        [told] = self.project("agent-builder", "join", project)["told"]
        self.assertEqual((told["to"], told["status"]), ("agent-lead", "not sent"))
        self.assertIn("Run mesh join", told["reason"])
        self.join("a", "agent-reviewer")
        [told] = self.project("agent-reviewer", "join", project)["told"]
        self.assertEqual(told["reason"], "Not on the mesh.")

    def test_the_mesh_proves_the_pane_over_an_inherited_block(self):
        self.join("a", "agent-lead")
        other = self.pane("a", "agent-other")
        row = self.project("agent-lead", "create", "Mine", REX_BLOCK=other.block)
        self.assertEqual((row["pane_name"], row["block_id"]), ("agent-lead", self.pane("a", "agent-lead").block))
        self.pane("a", "agent-codex", app="codex")
        self.assertIn("Run mesh join first", self.project("agent-codex", "create", "Whose", error=True))
        self.assertIn("REX_BLOCK", self.project("agent-other", "list", REX_BLOCK="", error=True))

    def test_a_failure_after_creating_names_the_new_item(self):
        project, lane = self.staffed()
        (self.root / "refuse").write_text("scope")
        message = self.project("agent-lead", "task", lane, "Build", "--path", "search:src", "--ready", error=True)
        (self.root / "refuse").unlink()
        [task] = self.project("agent-lead", "tasks", project)
        self.assertEqual(message, f"Created task #{task['id']}, but then: refused scope")
        self.assertEqual(task["status"], "backlog")
        self.project("agent-lead", "edit", task["id"], "--path", "search:src")
        self.project("agent-lead", "move", task["id"], "todo")
        self.project("agent-lead", "claim", project)
        (self.root / "refuse").write_text("update")
        message = self.project("agent-lead", "submit", task["id"], "abc", "--evidence", "ok", error=True)
        self.assertTrue(message.startswith("Attached abc, but could not submit the task"), message)
        (self.root / "refuse").unlink()
        self.assertEqual(self.project("agent-lead", "submit", task["id"], "abc", "--evidence", "ok")["status"], "in review")

    def test_a_saved_change_is_no_error_when_nobody_can_be_told(self):
        project, lane = self.staffed("agent-builder", "agent-reviewer")
        task = self.project("agent-lead", "task", lane, "Build", "--ready")["id"]
        self.project("agent-builder", "claim", project)
        (self.root / "refuse").write_text("brief")
        self.join("a", "agent-late")
        for agent, *args in (("agent-late", "join", project), ("agent-builder", "ask", task, "Why?"),
                             ("agent-builder", "move", task, "blocked"), ("agent-builder", "move", task, "in-progress"),
                             ("agent-builder", "submit", task, "abc", "--evidence", "ok")):
            reply = self.project(agent, *args)
            if args[-1] != "in-progress":
                self.assertEqual(reply["told"][0]["status"], "not sent")
                self.assertIn("The change is saved", reply["told"][0]["reason"])
        version = reply["version"]
        self.assertIn("refused brief", self.project("agent-reviewer", "review", task, version, "Fine")["told"][0]["reason"])
        (self.root / "refuse").unlink()
        self.assertEqual(self.mail("agent-lead"), [])
        team = self.project("agent-lead", "show", project)["team"]
        self.assertEqual((len(team["questions"]), len(team["active"][0]["reviews"])), (1, 1))

    def test_the_lead_hears_of_a_block_and_the_owner_not_of_integrating(self):
        project, lane = self.staffed("agent-builder", "agent-reviewer")
        task = self.project("agent-lead", "task", lane, "Build", "--ready")["id"]
        self.project("agent-builder", "claim", project)
        self.assertEqual(self.project("agent-builder", "move", task, "blocked")["told"][0]["to"], "agent-lead@a")
        self.assertIn("is now blocked", self.mail("agent-lead")[0][1])
        self.project("agent-lead", "move", task, "in progress")
        self.assertIn("is now in progress", self.mail("agent-builder")[0][1])
        self.project("agent-builder", "ask", task, "Long " * 400)
        self.assertRegex(self.mail("agent-lead")[0][1], r"… Read all of it with project show \d+\. Answer with")
        question = self.project("agent-lead", "show", project)["team"]["questions"][0]["id"]
        self.project("agent-lead", "answer", question, "Yes")
        version = self.project("agent-builder", "submit", task, "abc", "--evidence", "ok")["version"]
        self.project("agent-reviewer", "review", task, version, "Fine")
        self.mail("agent-builder")
        self.assertNotIn("told", self.project("agent-lead", "move", task, "integrating"))
        self.assertEqual(self.mail("agent-builder"), [])

    def test_wait_returns_what_others_changed_and_ack_clears_it(self):
        project, lane = self.staffed()
        self.project("agent-lead", "ack", project, self.project("agent-lead", "wait", project)["items"][-1]["id"])
        quiet = self.project("agent-lead", "wait", project, "--timeout", "0")
        self.assertEqual((quiet["count"], quiet["timed_out"]), (0, True))
        with ThreadPoolExecutor(1) as pool:
            waiting = pool.submit(self.project, "agent-lead", "wait", project)
            time.sleep(1)
            self.assertFalse(waiting.done())
            note = self.project("agent-writer", "comment", project, "News")
            event = waiting.result(timeout=30)["items"][0]
        self.assertEqual((event["item"], event["kind"]), (note["id"], "comment"))
        self.project("agent-lead", "ack", project, event["id"])
        self.assertEqual(self.project("agent-lead", "wait", project, "--timeout", "0")["count"], 0)

    def test_the_board_is_the_one_of_the_working_folder(self):
        self.project("agent-lead", "create", "Search")
        (self.repo / "src").mkdir()
        pane = self.pane("a", "agent-lead")
        listed = pane.run(["sh", "-c", f'cd "{self.repo}/src" && "{sys.executable}" "{PROJECT}" list'],
                          self.env("a", REX_BLOCK=pane.block, STORE=str(BACKEND)))
        self.assertEqual([p["title"] for p in json.loads(listed.stdout)], ["Search"])

    def test_escalations_and_standalone_forms_require_structured_questions(self):
        _, lane = self.staffed()
        lead = "agent-lead"
        task = self.project(lead, "task", lane, "Export", "--description", "Keep the original")
        form = [{"type": "single", "prompt": "Which format?", "options": ["PNG", "SVG", "TIFF"]},
                {"type": "multiple", "prompt": "Which pages?", "options": ["One", "Two"], "allow_other": True},
                {"type": "text", "prompt": "Where?"}]
        for args, message in ((("What now?",), "--questions"), (("--questions", "{"), "Invalid questions JSON"),
                              (("--questions", "[]"), "nonempty"), (("--text", " "), "prompt"),
                              (("--questions", '[{"type":"multiple","prompt":"?"}]'), "options"),
                              (("--questions", "[]", "--text", "?"), "not allowed")):
            self.assertIn(message, self.project(lead, "escalate", task["id"], *args, error=True))
        self.assertIn("questions", self.project(lead, "api", "create", "kind=task", f"parent={lane}", "title=Extra",
                                               "status=needs decision", "description=Choose", error=True))
        self.assertIn("not allowed", self.project(lead, "task", lane, "Pick", "--ready", "--text", "?", error=True))
        result = self.project(lead, "escalate", task["id"], "--questions", "-", text=json.dumps(form))
        self.assertEqual(result["decision_questions"], form)
        self.assertEqual(result["description"], "Keep the original")
        self.assertEqual(result["status"], "needs decision")
        asked = self.project(lead, "task", lane, "Pick", "--text", "-", text="Where?\n")
        self.assertEqual(asked["decision_questions"], [form[2]])
        self.assertEqual(asked["status"], "needs decision")
        asked = self.project(lead, "task", lane, "Create", "--questions", json.dumps(form))
        self.assertEqual(asked["decision_questions"], form)
        other = self.project(lead, "task", lane, "Default")
        asked = self.project(lead, "escalate", other["id"], "--text", "Which one?")
        self.assertEqual(asked["decision_questions"], [{"type": "text", "prompt": "Which one?"}])

    def test_time_limits_are_set_inherited_and_shown(self):
        lead, builder = "agent-lead", "agent-builder"
        project, lane = self.staffed(builder)
        solo = self.project(lead, "create", "Solo", "--review-minutes", "90")
        self.assertEqual((solo["review_minutes"], solo["time_limits"]["review_minutes"]), (90, 90))
        new = self.project(lead, "lane", solo["id"], "Long", "--progress-minutes", "120")
        limits = {"blocked_minutes": 60, "progress_minutes": 120, "review_minutes": 90}
        self.assertEqual(new["time_limits"], limits)
        self.assertEqual(self.project(lead, "show", solo["id"])["lanes"][0]["time_limits"], limits)
        limits["progress_minutes"] = 60
        self.assertEqual(self.project(lead, "edit", new["id"], "--progress-minutes", "0")["time_limits"], limits)
        for value in ("-1", "1.5", "1h", "525601"):
            self.assertIn("--progress-minutes", self.project(lead, "edit", lane, "--progress-minutes", value, error=True))
        self.assertIn("Only the team lead", self.project(builder, "edit", lane, "--progress-minutes", "900", error=True))
        self.project(lead, "edit", lane, "--progress-minutes", "45")
        task = self.project(lead, "task", lane, "Build", "--ready")["id"]
        self.assertIn("projects and lanes", self.project(lead, "edit", task, "--progress-minutes", "5", error=True))
        self.assertEqual(self.project(builder, "claim", project)["task"]["limit_minutes"], 45)
        shown = self.project(lead, "show", task)["item"]
        self.assertAlmostEqual(shown["timeout_due"], time.time() + 45 * 60, delta=30)
        self.assertIn("status_since", self.project(lead, "tasks", project)[0])

    def test_other_operations_and_errors(self):
        project, lane = self.staffed()
        found = self.project("agent-lead", "api", "search", "query=Index", "tab=tree")
        self.assertEqual(found["items"][0]["id"], lane)
        for args, problem in ((("show", "999"), "No matching item #999"), (("claim",), "See project claim --help."),
                              (("move", lane, "reviewed"), "Choose a status"),
                              (("task", lane, "X", "--path", "src"), "use REPO:PATH"),
                              (("edit", lane), "Name something to change")):
            self.assertIn(problem, self.project("agent-lead", *args, error=True))

    def test_a_lane_lead_hears_and_answers_for_its_lane(self):
        lead, builder, dev = "agent-lead", "agent-builder", "agent-dev"
        for agent in (lead, builder, dev):
            self.join("a", agent)
        project = self.project(lead, "create", "Docs", "--wip", "1")["id"]
        lane = self.project(lead, "lane", project, "Guides", "--lead", dev)
        self.assertEqual(lane["lead"], "agent-dev@a")
        self.assertEqual(lane["told"], [{"to": "agent-dev@a", "status": "received"}])
        self.assertIn(f"You lead lane #{lane['id']}", self.mail(dev)[0][1])
        other = self.project(lead, "lane", project, "Other")
        self.assertNotIn("lead", other)
        member = self.project(builder, "join", project)["member"]
        self.project(lead, "assign", project, member, "builder")
        self.mail(lead), self.mail(builder)
        task = self.project(lead, "task", lane["id"], "Write", "--ready")["id"]
        self.project(builder, "claim", project)
        shown = self.project(lead, "show", project)
        self.assertEqual([(row["id"], row.get("lead")) for row in shown["lanes"]],
                         [(lane["id"], "agent-dev@a"), (other["id"], None)])
        self.assertEqual(shown["team"]["lane_leads"], [{"lane": lane["id"], "title": "Guides", "lead": "agent-dev@a"}])
        self.assertEqual(self.project(lead, "show", lane["id"])["item"]["lead"], "agent-dev@a")
        self.assertEqual(self.project(lead, "api", "list", "kind=lane", f"project={project}")["items"][0]["lead"],
                         "agent-dev@a")

        question = self.project(builder, "ask", task, "Which tone?")
        self.assertEqual([t["to"] for t in question["told"]], ["agent-dev@a"])
        self.assertIn("Which tone?", self.mail(dev)[0][1])
        self.assertEqual(self.mail(lead), [])
        answered = self.project(dev, "answer", question["id"], "Plain")
        self.assertEqual(answered["told"][0]["to"], "agent-builder@a")
        self.assertIn("Plain", self.mail(builder)[0][1])
        self.assertIn("Only the team lead", self.project(dev, "assign", project, member, "reviewer", error=True))
        blocked = self.project(builder, "move", task, "blocked")
        self.assertEqual([t["to"] for t in blocked["told"]], ["agent-dev@a", "agent-lead@a"])
        self.assertIn("is now blocked", self.mail(lead)[0][1])
        self.mail(dev)
        self.project(dev, "move", task, "in-progress")
        submitted = self.project(builder, "submit", task, "abc", "--evidence", "ok")
        self.assertEqual([t["to"] for t in submitted["told"]], ["agent-dev@a"])
        self.assertIn("No reply needed", self.mail(dev)[0][1])
        self.assertEqual(self.mail(lead), [])
        self.assertIn("project lead", self.project(dev, "move", task, "integrating", error=True))

        self.assertEqual(self.project(lead, "assign", lane["id"], "--anyone")["kind"], "lane")
        self.assertNotIn("lead", self.project(lead, "show", lane["id"])["item"])
        moved = self.project(lead, "assign", other["id"], "agent-dev")
        self.assertEqual((moved["lead"], moved["told"][0]["to"]), ("agent-dev@a", "agent-dev@a"))

    def test_merge_and_compact_commands(self):
        lead = "agent-lead"
        self.join("a", lead)
        target = self.project(lead, "create", "Target")["id"]
        source = self.project(lead, "create", "Source", "--description", "Why")["id"]
        third = self.project(lead, "create", "Third")["id"]
        build = self.project(lead, "lane", target, "Build")["id"]
        twin = self.project(lead, "lane", source, "build")["id"]
        docs = self.project(lead, "lane", third, "Docs")["id"]
        self.project(lead, "task", build, "One", "--ready")
        moved = self.project(lead, "task", twin, "Two", "--ready")["id"]
        self.project(lead, "task", docs, "Three")
        self.project(lead, "comment", moved, "A remark")
        merged = self.project(lead, "merge", target, source, third, "--join-lanes")
        self.assertEqual(merged["merged"], [{"project": target, "from": source, "lanes": 1, "tasks": 1},
                                            {"project": target, "from": third, "lanes": 1, "tasks": 1}])
        self.assertEqual(merged["item"]["id"], target)
        self.assertEqual(self.project(lead, "show", moved)["item"]["project"], target)
        self.assertEqual([p["id"] for p in self.project(lead, "list")], [target])
        shown = self.project(lead, "show", target)
        self.assertEqual(sorted(row["title"] for row in shown["lanes"]), ["Build", "Docs"])
        notes = self.project(lead, "api", "list", "kind=comment", f"parent={target}")["items"]
        self.assertIn(f"Merged project #{source}", notes[0]["description"] + notes[-1]["description"])
        fresh = self.project(lead, "lane", target, "Spare")["id"]
        self.assertIn("different", self.project(lead, "merge", target, target, error=True))
        self.assertIn("different", self.project(lead, "merge-lanes", build, build, error=True))
        spare = self.project(lead, "lane", target, "Spare two")["id"]
        self.assertEqual(self.project(lead, "merge-lanes", build, fresh, "999", error=True),
                         f"Merged #{fresh}, but then #999: No matching item #999")
        self.assertEqual(self.project(lead, "merge-lanes", build, spare, docs)["merged"],
                         [{"lane": build, "from": spare, "tasks": 0}, {"lane": build, "from": docs, "tasks": 1}])
        self.assertEqual(len(self.project(lead, "tasks", target)), 3)

        plan = self.project(lead, "compact", target, "--dry-run")
        self.assertTrue(plan["dry_run"])
        self.assertEqual(plan["compacted"]["removed"]["comments"], 3)
        self.assertEqual(len(self.project(lead, "show", moved)["comments"]), 1)
        self.project(lead, "api", "coordinate", f"id={target}")
        self.assertIn("registered coordinator", self.project(lead, "compact", target, error=True))
        self.project(lead, "api", "uncoordinate", f"id={target}")
        done = self.project(lead, "compact", target)
        self.assertEqual((done["dry_run"], done["compacted"]["removed"]["comments"]), (False, 3))
        self.assertNotIn("comments", self.project(lead, "show", moved))
        self.assertEqual(len(self.project(lead, "tasks", target)), 3)

    def test_images_are_attached_from_files_standard_input_and_the_clipboard(self):
        self.join("a", "agent-lead")
        lead = "agent-lead"
        task = self.task(lead)
        shot = self.root / "shot.png"
        shot.write_bytes(png(6, 4))
        row = self.project(lead, "attach", task, shot, "--description", "The error")
        self.assertEqual((row["kind"], row["title"], row["description"], row["item"]), ("image", "shot.png", "The error", task))
        self.assertEqual({k: row["attachment"][k] for k in ("size", "mime", "width", "height")},
                         {"size": len(png(6, 4)), "mime": "image/png", "width": 6, "height": 4})
        again = self.project(lead, "attach", task, shot)
        self.assertEqual(again["id"], row["id"])
        other = self.root / "other.png"
        other.write_bytes(png(9, 9))
        many = self.project(lead, "attach", task, other, shot, "--description", "Both")
        self.assertEqual([r["title"] for r in many["attached"]], ["other.png", "shot.png"])
        self.assertIn("--title names one image", self.project(lead, "attach", task, other, shot, "--title", "x", error=True))
        self.assertEqual(self.project(lead, "attach", task, other, "--title", "Renamed")["title"], "Renamed")

        shown = self.project(lead, "show", task)["artifacts"]
        self.assertEqual(sorted(a["attachment"]["size"] for a in shown), sorted([len(png(6, 4)), len(png(9, 9))]))
        self.assertTrue(all(set(a["attachment"]) == {"name", "size", "mime"} for a in shown))
        human = self.pane("a", lead).run([sys.executable, PROJECT, "--repository", self.repo, "show", task, "--human"],
                                         self.env("a", REX_BLOCK=self.pane("a", lead).block, STORE=str(BACKEND)))
        self.assertIn(shown[0]["attachment"]["name"] + " (", human.stdout)

    def run_project(self, agent, *args, data=None, cwd=None, **env):
        """The command run outside the pane, for what has to carry bytes."""
        pane = self.pane("a", agent)
        return subprocess.run([sys.executable, PROJECT, "--repository", self.repo, *map(str, args)], input=data,
                              capture_output=True, cwd=cwd or self.root,
                              env={**self.env("a", REX_BLOCK=pane.block, STORE=str(BACKEND)), **env})

    def task(self, agent):
        project = self.project(agent, "create", "Shots")["id"]
        lane = self.project(agent, "lane", project, "Ui")["id"]
        return self.project(agent, "task", lane, "Fix")["id"]

    def test_image_bytes_come_from_standard_input_and_go_to_a_file(self):
        self.join("a", "agent-lead")
        task = self.task("agent-lead")
        data = png(11, 3)
        done = self.run_project("agent-lead", "attach", task, "-", "--name", "pasted.png", "--title", "Pasted", data=data)
        row = json.loads(done.stdout)
        self.assertEqual((done.returncode, row["title"], row["attachment"]["width"]), (0, "Pasted", 11))
        self.assertTrue(row["attachment"]["name"].endswith("-pasted.png"))
        self.assertEqual(json.loads(self.run_project("agent-lead", "attach", task, "-", data=png(2, 2)).stdout)["title"], "stdin.png")
        bad = self.run_project("agent-lead", "attach", task, "-", data=b"plain text")
        self.assertEqual((bad.returncode, "Not an image" in json.loads(bad.stdout)["error"]), (2, True))
        both = self.run_project("agent-lead", "attach", task, "-", "--description", "-", data=b"x")
        self.assertIn("Only one argument can read from stdin", json.loads(both.stdout)["error"])

        work = self.root / "work"
        work.mkdir()
        saved = json.loads(self.run_project("agent-lead", "attachment", row["id"], cwd=work).stdout)
        self.assertEqual((saved["path"], saved["size"], saved["mime"]), (str(work / row["attachment"]["name"]), len(data), "image/png"))
        self.assertEqual(Path(saved["path"]).read_bytes(), data)
        target = self.root / "seen.png"
        self.assertEqual(json.loads(self.run_project("agent-lead", "attachment", row["id"], "--output", target).stdout)["path"],
                         str(target))
        self.assertEqual(target.read_bytes(), data)
        self.assertEqual(json.loads(self.run_project("agent-lead", "attachment", row["id"], "--output", work / "x.png").stdout)["name"],
                         row["attachment"]["name"])
        self.assertEqual((work / "x.png").read_bytes(), data)
        human = self.run_project("agent-lead", "attachment", row["id"], "--output", target, "--human")
        self.assertIn("saved", human.stdout.decode())
        missing = json.loads(self.run_project("agent-lead", "attachment", 999, "--output", target).stdout)
        self.assertEqual(missing["error"], "No matching artifact")
        link = self.project("agent-lead", "api", "attach", f"id={task}", "location=notes.txt")
        self.assertIn("not an attached image", self.project("agent-lead", "attachment", link["id"], error=True))

    def test_a_big_image_is_sent_in_parts_that_rex_accepts(self):
        self.join("a", "agent-lead")
        task = self.task("agent-lead")
        operations = self.root / "operations"
        before = operations.read_text().split()
        small = self.root / "small.png"
        small.write_bytes(png(5, 5))
        self.project("agent-lead", "attach", task, small)
        self.assertEqual(operations.read_text().split()[len(before):], ["attach_image"])
        big = self.root / "big.png"
        data = png(extra=os.urandom(1_200_000))
        big.write_bytes(data)
        count = len(operations.read_text().split())
        row = self.project("agent-lead", "attach", task, big)
        self.assertEqual(row["attachment"]["size"], len(data))
        made = operations.read_text().split()[count:]
        self.assertEqual(made, ["attachment_part"] * 4 + ["attach_image"])
        count = len(operations.read_text().split())
        saved = self.root / "back.png"
        self.project("agent-lead", "attachment", row["id"], "--output", saved)
        self.assertEqual(saved.read_bytes(), data)
        self.assertEqual(operations.read_text().split()[count:], ["attachment"] * 4)
        stored = self.repo / ".tasks/.attachments"
        self.assertEqual([p.name for p in stored.iterdir() if p.name.startswith(".incoming")], [])

    def test_only_images_are_uploaded_and_problems_are_named_before_anything_is_sent(self):
        self.join("a", "agent-lead")
        task = self.task("agent-lead")
        good = self.root / "good.png"
        good.write_bytes(png())
        notes = self.root / "notes.txt"
        notes.write_text("hello")
        message = self.project("agent-lead", "attach", task, good, notes, error=True)
        self.assertTrue(message.startswith(f"{notes}: Not an image."), message)
        self.assertIn("project submit TASK LOCATION --evidence TEXT", message)
        self.assertEqual(self.project("agent-lead", "show", task).get("artifacts"), None)
        svg = self.root / "a.svg"
        svg.write_text("<svg></svg>")
        self.assertIn("SVG is not accepted", self.project("agent-lead", "attach", task, svg, error=True))
        self.assertIn("No such file", self.project("agent-lead", "attach", task, self.root / "none.png", error=True))
        self.assertIn("Give image files", self.project("agent-lead", "attach", task, error=True))
        self.assertIn("Give image files", self.project("agent-lead", "attach", task, good, "--clipboard", error=True))
        self.assertIn("No matching item #999", self.project("agent-lead", "attach", 999, good, error=True))
        huge = self.root / "huge.png"
        with huge.open("wb") as handle:
            handle.truncate(21 * 2 ** 20)
        self.assertIn("larger than 20 MiB", self.project("agent-lead", "attach", task, huge, error=True))
        self.assertFalse((self.repo / ".tasks/.attachments").exists())

    @unittest.skipIf(sys.platform == "darwin", "the fake clipboard tool is for X11")
    def test_the_clipboard_image_of_this_computer_is_attached(self):
        self.join("a", "agent-lead")
        task = self.task("agent-lead")
        self.executable("xclip", r"""
import os, sys
from pathlib import Path
home = Path(os.environ["HOME"])
held = (home / "clipboard").read_bytes() if (home / "clipboard").exists() else b""
if "TARGETS" in sys.argv:
    sys.stdout.write("TARGETS\nUTF8_STRING\n" + ("image/png\n" if held else ""))
elif held and "image/png" in sys.argv:
    sys.stdout.buffer.write(held)
else:
    sys.exit(1)
""")
        env = {"DISPLAY": ":0"}
        message = self.project("agent-lead", "attach", task, "--clipboard", error=True, **env)
        self.assertIn("holds no image", message)
        (self.root / "clipboard").write_bytes(png(8, 8))
        row = self.project("agent-lead", "attach", task, "--clipboard", "--title", "Paste", **env)
        self.assertEqual((row["title"], row["attachment"]["width"], row["attachment"]["mime"]), ("Paste", 8, "image/png"))
        self.assertTrue(row["attachment"]["name"].endswith("-clipboard.png"))
        self.assertIn("no clipboard tool", self.project("agent-lead", "attach", task, "--clipboard", error=True))


if __name__ == "__main__":
    unittest.main()
