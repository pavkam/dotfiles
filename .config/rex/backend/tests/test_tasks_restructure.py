"""Merging projects and lanes, compacting a project and delegating lanes, on real boards with their files."""
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))
from rexbackend.tasks import engine, files, jsonx, timeouts  # noqa: E402
from rexbackend.tasks.values import Failure  # noqa: E402

LANE_LEAD = "12345678-1234-1234-1234-0000000000a1"
HOST = "hub"


def target(name, pane=LANE_LEAD):
    return {"assignee": name + "@" + HOST, "assignee_endpoint": "rex:block:" + pane,
            "assignee_id": "id-" + name, "assignee_host": HOST}


class Board(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        (self.root / ".git").mkdir()
        self.path = str(self.root / ".tasks")
        env = patch.dict(os.environ, MESH_HOST=HOST)
        env.start()
        self.addCleanup(env.stop)

    def api(self, op, who="lead", **args):
        def run(db):
            return engine.new(db, "block:" + who, "agent", "pane-" + who).run(dict(op=op, **args))
        return files.transaction(self.path, engine.is_write(op), run)

    def make(self, kind, parent=None, **args):
        if parent is not None:
            args["parent"] = parent
        return self.api("create", kind=kind, **args)["id"]

    def files(self):
        return sorted(str(p.relative_to(self.path)) for p in Path(self.path).rglob("*")
                      if p.is_file() and not p.name.startswith(".") and not p.parent.name == ".history")

    def state(self):
        return jsonx.decode((Path(self.path) / ".board.json").read_bytes())

    def history(self, item):
        return self.api("history", id=item, limit=100)["items"]

    def actions(self, item):
        return [e["action"] for e in self.history(item)]

    def reread(self, item):
        """The item as the next process reads it from disk, with no edit to reconcile."""
        before = self.api("revision")["revision"]
        row = self.api("get", id=item)
        self.assertEqual(self.api("revision")["revision"], before, "reading the board invented changes")
        return row


class ViewerTrust(Board):
    """A person at the interactive board restructures a project without being its team lead."""

    def test_only_a_viewer_request_keeps_the_flag(self):
        from rexbackend import tasks
        for op in ("merge_projects", "merge_lanes", "compact", "give"):
            for viewer in (True, False):
                request = {"op": op, "id": 1, "_viewer_action": True}
                with patch.object(tasks, "read_object", return_value=request), \
                        patch.object(tasks, "answer", side_effect=lambda board, block, agent, req, *rest: req):
                    asked = tasks.request(["block:person", "Person"] + ["--viewer"] * viewer)
                self.assertEqual("_viewer_action" in asked, viewer, op)

    def test_a_person_merges_lanes_on_a_team_project(self):
        project = self.make("project", title="Team")
        self.api("team", project=project, wip=1)
        first, second = self.make("lane", project, title="One"), self.make("lane", project, title="Two")
        self.make("task", second, title="Moves")

        def as_person(db):
            tracker = engine.new(db, "block:person", "agent", "pane-person")
            tracker.viewer = True
            return tracker.run(dict(op="merge_lanes", id=first, **{"from": second}))
        result = files.transaction(self.path, True, as_person)
        self.assertEqual(result["merged"], {"lane": first, "from": second, "tasks": 1})

        with self.assertRaisesRegex(Failure, "team lead"):
            self.api("merge_lanes", who="stranger", id=first, **{"from": self.make("lane", project, title="Three")})


class LaneMerge(Board):
    def setUp(self):
        super().setUp()
        self.p = self.make("project", title="Site")
        self.a = self.make("lane", self.p, title="Build", progress_minutes=30)
        self.b = self.make("lane", self.p, title="Other", progress_minutes=5)
        self.ta = self.make("task", self.a, title="Keep", status="todo")
        self.tb = self.make("task", self.b, title="Move", status="todo")
        self.tc = self.make("task", self.b, title="Claimed")

    def test_moves_everything_and_removes_the_source(self):
        self.api("scope", id=self.tb, repo="site", path="src")
        self.api("depend", id=self.tb, requires=self.ta)
        self.api("create", kind="comment", parent=self.b, description="lane note")
        self.api("create", kind="comment", parent=self.tb, description="task note")
        self.api("attach", id=self.b, location="/lane/report", description="lane evidence")
        self.api("attach", id=self.tb, location="/task/report")
        self.api("watch", who="seer", id=self.b)
        self.api("update", id=self.tc, status="todo")
        claimed = self.api("claim", who="worker", project=self.p, lane=self.b)["task"]
        result = self.api("merge_lanes", id=self.a, **{"from": self.b})
        self.assertEqual(result["merged"], {"lane": self.a, "from": self.b, "tasks": 2})
        self.assertEqual(result["item"]["id"], self.a)
        tasks = self.api("list", kind="task", lane=self.a)["items"]
        self.assertEqual(sorted(t["id"] for t in tasks), sorted([self.ta, self.tb, self.tc]))
        kept = self.api("get", id=claimed["id"])
        self.assertEqual((kept["status"], kept["owner_block"], kept["lane"], kept["parent"]),
                         ("in progress", "block:worker", self.a, self.a))
        self.assertEqual(self.api("dependencies", id=self.tb)["items"][0]["id"], self.ta)
        self.assertEqual(self.api("scopes", id=self.tb)["items"][0]["path"], "src")
        self.assertEqual(self.api("artifacts", id=self.a)["count"], 1)
        self.assertEqual(self.api("artifacts", id=self.tb)["count"], 1)
        self.assertEqual([c["description"] for c in self.api("list", kind="comment", parent=self.a)["items"]],
                         ["lane note"])
        self.assertEqual(self.api("watches", who="seer")["items"][0]["id"], self.a)
        self.assertEqual(self.api("get", id=self.a)["time_limits"]["progress_minutes"], 30)
        with self.assertRaisesRegex(Failure, "No matching"):
            self.api("get", id=self.b)
        lanes = self.api("list", kind="lane", project=self.p)["items"]
        self.assertEqual([lane["id"] for lane in lanes], [self.a])
        self.assertEqual(self.api("get", id=self.a)["total"], 3)
        paths = self.files()
        self.assertIn("%d/%d/%d/task.json" % (self.p, self.a, self.tb), paths)
        self.assertIn("%d/%d/lane.json" % (self.p, self.a), paths)
        self.assertEqual(len([p for p in paths if p.endswith(".md")]), 2)
        self.assertFalse([p for p in paths if "/%d/" % self.b in "/" + p + "/"], paths)
        self.assertEqual(self.reread(self.tb)["lane"], self.a)
        self.assertEqual(self.reread(self.a)["kind"], "lane")

    def test_history_follows_the_tasks_and_one_event_explains_it(self):
        self.api("create", kind="comment", parent=self.tb, description="note")
        before = [e["id"] for e in self.api("history", id=self.b, limit=100)["items"] if e["item"] == self.tb]
        self.assertTrue(before)
        self.api("merge_lanes", id=self.a, **{"from": self.b})
        history = self.api("history", id=self.a, limit=100)["items"]
        self.assertTrue(set(before) <= {e["id"] for e in history})
        for event in history:
            self.assertIn(event["lane"], (self.a, None))
        merged = [e for e in history if e["action"] == "merged"]
        self.assertEqual(len(merged), 1)
        self.assertEqual((merged[0]["item"], merged[0]["changes"]["merged"]["before"]), (self.a, self.b))
        self.assertEqual(merged[0]["changes"]["tasks"]["after"], 2)
        summary = [e for e in self.api("timeline", id=self.a, limit=100)["items"] if e["action"] == "merged"][0]
        self.assertIn("Merged lane #%d" % self.b, summary["summary"])
        self.assertEqual(self.api("history", id=self.tb, limit=100)["items"][0]["lane"], self.a)

    def test_lead_is_adopted_only_when_the_target_has_none(self):
        self.api("give", id=self.b, assignee=target("beta"))
        self.api("merge_lanes", id=self.a, **{"from": self.b})
        self.assertEqual(self.api("get", id=self.a)["lead"], "beta@hub")
        other = self.make("lane", self.p, title="Third")
        self.api("give", id=other, assignee=target("gamma", "12345678-1234-1234-1234-0000000000a2"))
        self.api("merge_lanes", id=self.a, **{"from": other})
        self.assertEqual(self.api("get", id=self.a)["lead"], "beta@hub")

    def test_refusals_change_nothing(self):
        other = self.make("project", title="Other")
        foreign = self.make("lane", other, title="Foreign")
        revision = self.api("revision")["revision"]
        for args, message in (({"id": self.a, "from": self.a}, "different"),
                              ({"id": self.a, "from": foreign}, "same project"),
                              ({"id": self.a, "from": self.tb}, "lane"),
                              ({"id": self.ta, "from": self.b}, "lane"),
                              ({"id": self.a, "from": self.p}, "lane"),
                              ({"id": self.a, "from": 9999}, "No matching")):
            with self.assertRaisesRegex(Failure, message, msg=args):
                self.api("merge_lanes", **args)
        with self.assertRaisesRegex(Failure, "Version"):
            self.api("merge_lanes", id=self.a, version=1, **{"from": self.b})
        self.assertEqual(self.api("revision")["revision"], revision)

    def test_team_members_follow_the_lane(self):
        self.api("team", project=self.p, wip=2)
        joined = self.api("join", who="member", project=self.p)
        self.api("assign", project=self.p, member=joined["member"], role="builder", lane=self.b)
        self.api("merge_lanes", id=self.a, **{"from": self.b})
        members = self.api("brief", project=self.p)["team"]["members"]
        self.assertEqual([(m["role"], m["lane"]) for m in members], [("builder", self.a)])
        self.assertEqual(self.api("get", id=self.tb)["ttl"], 3)


class ProjectMerge(Board):
    def setUp(self):
        super().setUp()
        self.t = self.make("project", title="Target", description="Aim")
        self.s = self.make("project", title="Source", description="Why and what")
        self.tl = self.make("lane", self.t, title="Build")
        self.sl = self.make("lane", self.s, title="build")
        self.sd = self.make("lane", self.s, title="Docs")
        self.tt = self.make("task", self.tl, title="Existing", status="todo")
        self.st = self.make("task", self.sl, title="Moved", status="todo")
        self.sdt = self.make("task", self.sd, title="Doc", status="backlog")
        self.api("create", kind="comment", parent=self.s, description="project talk")
        self.api("create", kind="comment", parent=self.st, description="task talk")

    def merge(self, **args):
        return self.api("merge_projects", id=self.t, **{"from": self.s}, **args)

    def test_lanes_move_with_their_ids_and_the_project_is_removed(self):
        result = self.merge()
        self.assertEqual(result["merged"], {"project": self.t, "from": self.s, "lanes": 2, "tasks": 2})
        lanes = self.api("list", kind="lane", project=self.t)["items"]
        self.assertEqual(sorted(lane["id"] for lane in lanes), sorted([self.tl, self.sl, self.sd]))
        moved = self.api("get", id=self.st)
        self.assertEqual((moved["project"], moved["lane"], moved["parent"], moved["status"]),
                         (self.t, self.sl, self.sl, "todo"))
        self.assertEqual(self.api("get", id=self.sl)["parent"], self.t)
        with self.assertRaisesRegex(Failure, "No matching"):
            self.api("get", id=self.s)
        self.assertEqual([p["id"] for p in self.api("list", kind="project")["items"]], [self.t])
        self.assertEqual(self.api("get", id=self.t)["total"], 3)
        paths = self.files()
        self.assertIn("%d/%d/%d/task.json" % (self.t, self.sl, self.st), paths)
        self.assertFalse([p for p in paths if p.startswith("%d/" % self.s)], paths)
        self.assertEqual(self.reread(self.st)["project"], self.t)
        state = self.state()["removed_files"][str(self.s)]
        self.assertEqual((state["kind"], state["deleted"]), ("project", 1))
        next_id = self.make("lane", self.t, title="Later")
        self.assertGreater(next_id, self.s)

    def test_join_lanes_merges_same_titles_case_insensitively(self):
        result = self.merge(join_lanes=True)
        self.assertEqual(result["merged"]["lanes"], 2)
        lanes = self.api("list", kind="lane", project=self.t)["items"]
        self.assertEqual(sorted(lane["id"] for lane in lanes), sorted([self.tl, self.sd]))
        self.assertEqual(self.api("get", id=self.st)["lane"], self.tl)
        self.assertEqual(self.api("get", id=self.sdt)["lane"], self.sd)
        self.assertEqual(self.api("get", id=self.tl)["total"], 2)
        self.assertEqual([c["description"] for c in self.api("list", kind="comment", parent=self.st)["items"]],
                         ["task talk"])

    def test_source_comments_and_description_land_on_the_target(self):
        self.merge()
        comments = [c["description"] for c in self.api("list", kind="comment", parent=self.t)["items"]]
        self.assertEqual(sorted(comments), ["Merged project #%d “Source”: Why and what" % self.s, "project talk"])
        self.assertTrue(all(c["project"] == self.t for c in self.api("list", kind="comment", parent=self.t)["items"]))
        self.assertIn("%d/comments" % self.t, " ".join(self.files()))

    def test_history_events_belong_to_the_target(self):
        events = [e["id"] for e in self.api("history", id=self.s, limit=100)["items"] if e["item"] == self.st]
        self.assertTrue(events)
        self.merge()
        history = self.api("history", id=self.t, limit=100)["items"]
        self.assertTrue(set(events) <= {e["id"] for e in history})
        for event in history:
            self.assertEqual(event["project"], self.t, event)
            self.assertNotEqual(event["parent"], self.s)
        self.assertEqual([e["action"] for e in history].count("merged"), 1)
        timeline = self.api("timeline", id=self.t, limit=100)["items"]
        self.assertTrue(any(e["subject_id"] == self.st for e in timeline))
        self.assertTrue(all(e["subject_title"] for e in timeline if e["subject_id"] in (self.st, self.sl)))
        projects = {e["project"] for e in self.api("history", limit=100)["items"]}
        self.assertEqual(projects, {self.t})
        self.assertEqual(self.reread(self.t)["id"], self.t)

    def test_dependencies_and_watches_move(self):
        third = self.make("project", title="Third")
        fourth = self.make("project", title="Fourth")
        self.api("depend", id=self.s, requires=third)
        self.api("depend", id=self.s, requires=self.t)
        self.api("depend", id=fourth, requires=self.s)
        self.api("depend", id=self.st, requires=self.tt)
        self.api("watch", who="seer", id=self.s)
        self.api("watch", who="both", id=self.s)
        self.api("watch", who="both", id=self.t)
        self.merge()
        self.assertEqual({d["id"] for d in self.api("dependencies", id=self.t)["items"]}, {third})
        self.assertEqual({d["id"] for d in self.api("dependencies", id=fourth)["items"]}, {self.t})
        self.assertEqual(self.api("dependencies", id=self.st)["items"][0]["id"], self.tt)
        self.assertEqual(self.api("watches", who="seer")["items"][0]["id"], self.t)
        self.assertEqual(self.api("watches", who="both")["count"], 1)
        links = self.state()["dependencies"]
        self.assertFalse([d for d in links if self.s in (d["dependent"], d["prerequisite"])])
        self.assertFalse([d for d in links if d["dependent"] == d["prerequisite"]])

    def test_an_edge_from_the_target_to_the_source_is_dropped(self):
        self.api("depend", id=self.t, requires=self.s)
        self.merge()
        self.assertEqual(self.api("dependencies", id=self.t)["count"], 0)
        self.assertEqual(self.api("get", id=self.t)["effective_status"], "open")

    def test_refusals_change_nothing(self):
        other = self.make("project", title="Other")
        lane = self.make("lane", other, title="L")
        revision = self.api("revision")["revision"]
        for args, message in (({"from": self.t}, "different"), ({"from": self.sl}, "lane"),
                              ({"from": 9999}, "No matching")):
            with self.assertRaisesRegex(Failure, message):
                self.api("merge_projects", id=self.t, **args)
        with self.assertRaisesRegex(Failure, "project"):
            self.api("merge_projects", id=lane, **{"from": self.s})
        self.api("remind", project=self.s, delay=3600, description="Later")
        with self.assertRaisesRegex(Failure, "1 open reminder"):
            self.merge()
        self.api("cancel_reminder", id=1)
        self.api("coordinate", id=self.s)
        with self.assertRaisesRegex(Failure, "coordinator"):
            self.merge()
        self.api("uncoordinate", id=self.s)
        self.api("update", id=self.st, status="in progress")
        with self.assertRaisesRegex(Failure, r"claimed tasks \(#%d\)" % self.st):
            self.merge()
        self.api("update", id=self.st, status="todo")
        self.assertEqual(self.api("get", id=self.s)["kind"], "project")
        self.assertEqual(self.api("get", id=self.st)["project"], self.s)
        self.assertEqual(self.merge()["merged"]["tasks"], 2)
        self.assertGreater(self.api("revision")["revision"], revision)

    def test_an_active_team_is_refused(self):
        self.api("team", project=self.s, wip=1)
        with self.assertRaisesRegex(Failure, "active team"):
            self.merge()
        self.assertEqual(self.api("get", id=self.st)["project"], self.s)

    def test_a_dependency_cycle_rolls_the_whole_merge_back(self):
        third = self.make("project", title="Third")
        self.api("depend", id=self.s, requires=third)
        self.api("depend", id=third, requires=self.t)
        with self.assertRaisesRegex(Failure, "cycle"):
            self.merge()
        self.assertEqual(self.api("get", id=self.st)["project"], self.s)
        self.assertEqual(self.api("get", id=self.s)["kind"], "project")

    def test_the_target_may_have_a_team(self):
        self.api("team", project=self.t, wip=1)
        self.merge()
        self.assertEqual(self.api("get", id=self.st)["ttl"], 3)
        self.assertEqual(self.api("get", id=self.sdt)["ttl"], 3)
        self.assertEqual(self.api("brief", project=self.t)["team"]["wip"], 1)

    def test_screens_search_and_brief_keep_working(self):
        self.merge()
        tree = self.api("screen", tab="tree", id=self.t)
        self.assertEqual([r["id"] for r in tree["items"] if r["kind"] == "task"].count(self.st), 1)
        self.assertEqual(self.api("screen", id=self.t, tab="details")["item"]["id"], self.t)
        self.assertEqual(self.api("search", tab="tree", query="moved")["items"][0]["id"], self.st)
        self.assertEqual(self.api("brief", project=self.t)["count"], 3)
        self.assertEqual(self.api("screen", tab="ready")["count"], 2)


class Compaction(Board):
    def setUp(self):
        super().setUp()
        self.p = self.make("project", title="Old", description="What it was", color="#112233")
        self.l = self.make("lane", self.p, title="Work", description="Lane text")
        self.done = self.make("task", self.l, title="Done", description="Did it", status="todo")
        self.api("prioritize", id=self.done, priority=4)
        self.bare = self.make("task", self.l, title="Bare", status="todo")
        self.open = self.make("task", self.l, title="Open", description="Still to do")
        self.needs = self.make("task", self.l, title="Needs", status="todo")
        self.api("depend", id=self.needs, requires=self.done)
        self.api("scope", id=self.done, repo="r", path="p")
        self.api("attach", id=self.done, location="commit:1", description="Tests passed")
        self.api("attach", id=self.done, location="commit:0")
        self.api("detach", id=self.done, artifact=2)
        for task in (self.done, self.bare):
            self.api("create", kind="comment", parent=task, description="chat on %d" % task)
            self.api("create", kind="comment", parent=task, description="final word on %d" % task)
            self.api("update", id=task, status="done")
        self.api("create", kind="comment", parent=self.l, description="lane talk")
        self.api("create", kind="comment", parent=self.p, description="project talk")
        self.api("watch", who="seer", id=self.p)
        self.api("remind", project=self.p, delay=3600, description="Ping")

    def test_dry_run_reports_and_changes_nothing(self):
        before = self.state(), self.files(), self.api("revision")["revision"]
        result = self.api("compact", id=self.p, dry_run=True)
        self.assertTrue(result["dry_run"])
        body = result["compacted"]
        self.assertEqual((body["project"], body["lanes"], body["tasks"]), (self.p, 1, 4))
        self.assertEqual(body["removed"]["comments"], 5)
        self.assertEqual(body["removed"]["artifacts"], 1)
        self.assertEqual(body["removed"]["links"], 1)
        self.assertGreater(body["removed"]["events"], 20)
        self.assertGreater(body["removed"]["other"], 2)
        self.assertEqual((self.state(), self.files(), self.api("revision")["revision"]), before)
        self.assertEqual(self.api("compact", id=self.p)["compacted"], body)

    def test_keeps_the_work_and_its_result_and_drops_the_rest(self):
        self.api("compact", id=self.p)
        project = self.api("get", id=self.p)
        self.assertEqual((project["title"], project["description"], project["color"]), ("Old", "What it was", "#112233"))
        self.assertEqual(self.api("get", id=self.l)["description"], "Lane text")
        done = self.api("get", id=self.done)
        self.assertEqual((done["title"], done["description"], done["status"], done["priority"]),
                         ("Done", "Did it", "done", 4))
        self.assertEqual([a["location"] for a in self.api("artifacts", id=self.done)["items"]], ["commit:1"])
        self.assertEqual(self.api("artifacts", id=self.done)["items"][0]["description"], "Tests passed")
        self.assertEqual(self.api("list", kind="comment", parent=self.done)["count"], 0)
        bare = self.api("list", kind="comment", parent=self.bare)["items"]
        self.assertEqual([c["description"] for c in bare], ["final word on %d" % self.bare])
        self.assertEqual(self.api("list", kind="comment", parent=self.l)["count"], 0)
        self.assertEqual(self.api("list", kind="comment", parent=self.p)["count"], 0)
        open_task = self.api("get", id=self.open)
        self.assertEqual((open_task["description"], open_task["status"]), ("Still to do", "backlog"))
        self.assertEqual(self.api("get", id=self.needs)["effective_status"], "todo")
        self.assertEqual(self.api("dependencies", id=self.needs)["count"], 0)
        self.assertEqual(self.api("scopes", id=self.done)["count"], 0)
        self.assertEqual(self.api("watches", who="seer")["count"], 0)
        self.assertEqual(self.api("reminders", project=self.p)["count"], 0)
        paths = self.files()
        self.assertEqual([p for p in paths if "comments" in p],
                         ["%d/%d/%d/comments/%d.md" % (self.p, self.l, self.bare, int(bare[0]["id"]))])

    def test_history_is_one_event_that_explains_itself(self):
        self.api("compact", id=self.p)
        history = self.api("history", id=self.p, limit=100)["items"]
        self.assertEqual([e["action"] for e in history], ["compacted"])
        changes = history[0]["changes"]
        self.assertEqual(changes["comments"], {"before": 6, "after": 1})
        self.assertEqual(changes["events"]["after"], 1)
        timeline = self.api("timeline", id=self.p, limit=10)["items"]
        self.assertEqual((timeline[0]["summary"], timeline[0]["subject_title"]), ("Compacted project", "Old"))
        self.assertIn("5 comments", timeline[0]["detail"])
        self.assertEqual(self.api("history", limit=100)["count"], 1)

    def test_every_view_still_works_and_versions_are_fresh(self):
        self.api("compact", id=self.p)
        tree = self.api("screen", tab="tree", id=self.p)
        self.assertEqual(sorted(r["title"] for r in tree["items"] if r["kind"] == "task"), ["Bare", "Done", "Needs", "Open"])
        for tab in ("details", "history", "timeline", "work", "comments", "artifacts"):
            for item in (self.p, self.l, self.done):
                if tab == "work" and item == self.done:
                    continue
                self.api("screen", id=item, tab=tab)
        self.assertEqual(self.api("search", tab="tree", query="Still")["items"][0]["id"], self.open)
        self.assertEqual(self.api("search", tab="history", id=self.p, query="compacted")["count"], 1)
        self.assertEqual(self.api("list", kind="task", project=self.p)["count"], 4)
        self.assertEqual(self.api("brief", project=self.p)["items"][0]["statuses"], {"done": 2, "backlog": 1, "todo": 1})
        show = self.api("show", id=self.done)
        self.assertEqual(show["pages"]["artifacts"]["count"], 1)
        self.assertEqual(self.api("get", id=self.done)["version"], self.api("get", id=self.p)["version"])
        with self.assertRaisesRegex(Failure, "Version"):
            self.api("update", id=self.done, title="x", version=1)
        self.assertEqual(self.api("update", id=self.open, title="Renamed")["title"], "Renamed")
        self.assertEqual(self.reread(self.done)["status"], "done")

    def test_refuses_live_coordination_and_changes_nothing(self):
        self.api("coordinate", id=self.p)
        before = self.state(), self.files()
        with self.assertRaisesRegex(Failure, "registered coordinator.*project finish"):
            self.api("compact", id=self.p)
        self.api("uncoordinate", id=self.p)
        self.api("update", id=self.open, status="todo")
        claimed = self.api("claim", who="worker", project=self.p)["task"]["id"]
        before = self.state(), self.files()
        with self.assertRaisesRegex(Failure, r"claimed tasks \(#%d\)" % claimed):
            self.api("compact", id=self.p, dry_run=True)
        with self.assertRaisesRegex(Failure, "claimed"):
            self.api("compact", id=self.p)
        self.assertEqual((self.state(), self.files()), before)
        self.api("update", id=claimed, status="todo")
        self.api("team", project=self.p, wip=1)
        with self.assertRaisesRegex(Failure, "active team"):
            self.api("compact", id=self.p)
        with self.assertRaisesRegex(Failure, "project"):
            self.api("compact", id=self.l)

    def test_only_this_project_is_touched(self):
        other = self.make("project", title="Other")
        lane = self.make("lane", other, title="L")
        task = self.make("task", lane, title="T", status="todo")
        self.api("create", kind="comment", parent=task, description="keep me")
        self.api("depend", id=task, requires=self.done)
        events = len(self.api("history", id=other, limit=100)["items"])
        self.api("compact", id=self.p)
        self.assertEqual(self.api("list", kind="comment", parent=task)["count"], 1)
        self.assertEqual(len(self.api("history", id=other, limit=100)["items"]), events)
        self.assertEqual(self.api("dependencies", id=task)["count"], 1)

    def test_claims_of_unfinished_work_are_cleared(self):
        self.api("give", id=self.open, assignee=target("dev"))
        self.api("compact", id=self.p)
        task = self.api("get", id=self.open)
        self.assertEqual((task.get("assignee"), task["owner_block"]), (None, ""))


class LaneLeads(Board):
    def setUp(self):
        super().setUp()
        self.p = self.make("project", title="Team")
        self.api("team", project=self.p, wip=2)
        self.lane = self.make("lane", self.p, title="Code", lead=target("lane-dev"))
        self.other = self.make("lane", self.p, title="Other")
        self.task = self.make("task", self.lane, title="One", status="todo")
        self.elsewhere = self.make("task", self.other, title="Two", status="todo")

    def test_create_give_and_clear(self):
        lane = self.api("get", id=self.lane)
        self.assertEqual((lane["lead"], lane["lead_id"], lane["lead_host"]), ("lane-dev@hub", "id-lane-dev", "hub"))
        self.assertEqual(self.api("list", kind="lane", project=self.p)["items"][0]["lead"], "lane-dev@hub")
        self.assertEqual(self.api("show", id=self.lane)["item"]["lead"], "lane-dev@hub")
        self.assertNotIn("lead", self.api("get", id=self.other))
        given = self.api("give", id=self.other, assignee=target("second", "12345678-1234-1234-1234-0000000000a2"))
        self.assertEqual(given["lead"], "second@hub")
        self.assertEqual(self.api("give", id=self.other, assignee="")["kind"], "lane")
        self.assertNotIn("lead", self.api("get", id=self.other))
        self.assertEqual(self.api("history", id=self.other, limit=5)["items"][0]["action"], "assigned lane lead")
        leads = self.api("brief", project=self.p)["team"]["lane_leads"]
        self.assertEqual(leads, [{"lane": self.lane, "title": "Code", "lead": "lane-dev@hub"}])
        with self.assertRaisesRegex(Failure, "Only a lane"):
            self.api("create", kind="task", parent=self.lane, title="No", lead=target("x"))
        summary = self.api("timeline", id=self.other, limit=5)["items"][0]
        self.assertEqual((summary["summary"], summary["detail"]), ("Cleared lane lead", "second@hub"))

    def test_only_the_project_lead_names_lane_leads(self):
        with self.assertRaisesRegex(Failure, "team lead"):
            self.api("give", who=LANE_LEAD, id=self.lane, assignee="")
        with self.assertRaisesRegex(Failure, "team lead"):
            self.api("create", who=LANE_LEAD, kind="lane", parent=self.p, title="New")

    def test_lane_lead_acts_for_its_lane_only(self):
        me = LANE_LEAD
        self.api("update", who=me, id=self.task, status="cancelled")
        self.api("update", who=me, id=self.task, status="todo")
        self.assertEqual(self.api("create", who=me, kind="task", parent=self.lane, title="New")["lane"], self.lane)
        with self.assertRaisesRegex(Failure, "team lead|owner or lead"):
            self.api("update", who=me, id=self.elsewhere, status="cancelled")
        with self.assertRaisesRegex(Failure, "team lead"):
            self.api("create", who=me, kind="task", parent=self.other, title="No")
        with self.assertRaisesRegex(Failure, "team lead"):
            self.api("update", who=me, id=self.lane, title="Renamed")
        self.api("give", who=me, id=self.task, assignee=target("lane-dev"))
        with self.assertRaisesRegex(Failure, "team lead"):
            self.api("give", who=me, id=self.elsewhere, assignee=target("lane-dev"))

    def test_lane_lead_answers_questions_and_staffs_its_lane(self):
        me = LANE_LEAD
        joined = self.api("join", who="builder", project=self.p)
        self.api("assign", project=self.p, member=joined["member"], role="builder")
        task = self.api("claim", who="builder", project=self.p, lane=self.lane)["task"]
        question = self.api("ask", who="builder", id=task["id"], description="Which way?")["id"]
        self.api("answer", who=me, id=question, description="That way")
        late = self.api("join", who="late", project=self.p)
        with self.assertRaisesRegex(Failure, "team lead"):
            self.api("assign", who=me, project=self.p, member=late["member"], role="builder")
        with self.assertRaisesRegex(Failure, "team lead"):
            self.api("assign", who=me, project=self.p, member=late["member"], role="builder", lane=self.other)
        row = self.api("assign", who=me, project=self.p, member=late["member"], role="reviewer", lane=self.lane)
        self.assertEqual((row["role"], row["lane"]), ("reviewer", self.lane))
        with self.assertRaisesRegex(Failure, "team lead"):
            self.api("assign", who=me, project=self.p, member=joined["member"], role="remove")
        self.assertTrue(self.api("assign", who=me, project=self.p, member=late["member"], role="remove")["removed"])

    def test_lane_lead_moves_tasks_but_never_integrates(self):
        me = LANE_LEAD
        self.api("join", who="worker", project=self.p)
        joined = self.api("brief", project=self.p)["team"]["members"][0]["member"]
        self.api("assign", project=self.p, member=joined, role="builder", lane=self.lane)
        task = self.api("claim", who="worker", project=self.p, lane=self.lane)["task"]
        self.api("attach", who="worker", id=task["id"], location="commit:1")
        self.api("update", who="worker", id=task["id"], status="in review")
        late = self.api("join", who="checker", project=self.p)
        self.api("assign", project=self.p, member=late["member"], role="reviewer")
        version = self.api("get", id=task["id"])["version"]
        self.api("review", who="checker", id=task["id"], version=version, description="Fine")
        with self.assertRaisesRegex(Failure, "project lead"):
            self.api("update", who=me, id=task["id"], status="integrating")
        self.api("update", id=task["id"], status="integrating")
        with self.assertRaisesRegex(Failure, "project lead"):
            self.api("update", who=me, id=task["id"], status="done")
        with self.assertRaisesRegex(Failure, "project lead"):
            self.api("update", who=me, id=task["id"], status="in progress")
        self.api("update", id=task["id"], status="done")
        self.assertEqual(self.api("update", who=me, id=self.task, status="cancelled")["status"], "cancelled")

    def test_an_agent_outside_rex_holds_no_rights(self):
        away = self.make("lane", self.p, title="Away", lead={"assignee": "editor@hub", "assignee_endpoint": "openclaw:editor",
                                                            "assignee_id": "id-editor", "assignee_host": HOST})
        task = self.make("task", away, title="Theirs", status="todo")
        with self.assertRaisesRegex(Failure, "owner or lead"):
            self.api("update", who=LANE_LEAD, id=task, status="cancelled")

    def test_time_limit_alerts_go_to_the_lane_lead(self):
        lead = "block:" + LANE_LEAD
        db_lead = self.api("get", id=self.p)["coordinator"]["block_id"]
        self.assertEqual(db_lead, "block:lead")

        def plan(task, status):
            def read(db):
                item = db.items[task]
                item["effective_status"] = status
                item["owner_block"] = "block:builder"
                return timeouts.lead_for(db, item)
            return files.transaction(self.path, False, read)
        self.assertEqual(plan(self.task, "in progress"), lead)
        self.assertEqual(plan(self.task, "blocked"), "block:lead")
        self.assertEqual(plan(self.elsewhere, "in progress"), "block:lead")

    def test_merged_lanes_and_a_compacted_project_drop_or_keep_leads(self):
        self.api("give", id=self.other, assignee=target("second", "12345678-1234-1234-1234-0000000000a2"))
        self.api("merge_lanes", id=self.lane, **{"from": self.other})
        self.assertEqual(self.api("get", id=self.lane)["lead"], "lane-dev@hub")


if __name__ == "__main__":
    unittest.main()
