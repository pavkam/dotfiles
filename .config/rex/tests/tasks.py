"""Regression checks for Rex agent task scheduling and audit history."""
import json
import os
import subprocess
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from unittest.mock import patch

from task_cli import STORE, STATUSES, Tracker


class TrackerTests(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        subprocess.run(["git", "init", "-q", home.name], check=True)
        env = patch.dict(os.environ, REX_TASK_REPOSITORY=home.name, XDG_STATE_HOME=home.name)
        env.start()
        self.addCleanup(env.stop)
        self.tracker = Tracker("block:planning", "Planner")
        self.project = self.create("project", "First")
        self.lane = self.create("lane", "Build", self.project)

    def api(self, op, **args):
        return self.tracker.run(dict(op=op, **args))

    def create(self, kind, title, parent=None, **fields):
        if parent:
            fields["parent"] = parent
        return self.api("create", kind=kind, title=title, **fields)["id"]

    def task(self, title, lane=None, **fields):
        return self.create("task", title, lane or self.lane, **fields)

    def state(self, item):
        return self.api("get", id=item)["effective_status"]

    def test_source_search_reaches_unloaded_and_scoped_records(self):
        elsewhere = self.create("lane", "Other", self.project)
        self.task("Only elsewhere", elsewhere, description="needle")
        for i in range(5):
            self.task(f"Unrelated {i}")
        wanted = self.task("Deep work", description="Needle in the description")
        comment = self.api("create", kind="comment", parent=wanted, description="Needle in a comment")["id"]
        result = self.api("search", tab="work", id=self.lane, query="NEEDLE", limit=2)
        self.assertEqual([row["id"] for row in result["items"]], [wanted])
        self.api("watch", id=wanted)
        hit = self.api("search", tab="tree", query="deep work")["items"][0]
        self.assertTrue(hit["watching"])
        self.assertEqual(hit["recent_comments"][0]["body"], "Needle in a comment")
        args = dict(tab="tree", query="needle", limit=1)
        ids = []
        while True:
            result = self.api("search", **args)
            ids.extend(row["id"] for row in result["items"])
            if "next_cursor" not in result:
                break
            args["cursor"] = result["next_cursor"]
        self.assertEqual(ids[-2:], [wanted, comment])
        self.assertEqual(len(ids), 3)

    def test_project_workspace_scopes_pages_search_activity_and_acknowledgements(self):
        other = self.create("project", "Other")
        other_lane = self.create("lane", "Elsewhere", other)
        self.api("watch", id=self.project)
        self.api("watch", id=other)
        outside = self.task("needle outside", other_lane, status="todo")
        inside = self.task("needle inside", status="todo")
        note = self.api("create", kind="comment", parent=inside, description="needle comment")["id"]

        def pages(op, **args):
            rows = []
            while True:
                page = self.api(op, limit=1, **args)
                rows.extend(page["items"])
                if "next_cursor" not in page:
                    return rows
                args["cursor"] = page["next_cursor"]

        finished = self.create("project", "Finished")
        closed_lane = self.create("lane", "Delivered", finished)
        self.task("Closed task", closed_lane, status="done")
        self.assertEqual([r["id"] for r in pages("screen", tab="projects")], [other, self.project, finished])
        self.assertEqual([r["id"] for r in pages("screen", tab="projects", hide_finished=True)], [other, self.project])
        self.assertEqual(pages("search", tab="projects", query="needle"), [])
        view = {"id": self.project}
        self.assertEqual([r["id"] for r in pages("screen", tab="tree", **view)], [self.project, self.lane, inside])
        self.assertEqual([r["id"] for r in pages("screen", tab="tree", folded=str(self.lane), **view)],
                         [self.project, self.lane])
        self.assertEqual([r["id"] for r in pages("search", tab="tree", query="needle", **view)], [inside, note])
        self.assertEqual([r["id"] for r in pages("screen", tab="ready", **view)], [inside])
        for tab in ("timeline", "history", "inbox"):
            events = pages("screen", tab=tab, **view)
            self.assertTrue(events)
            self.assertEqual({e["project"] for e in events}, {self.project})
        with self.assertRaisesRegex(ValueError, "another project"):
            self.api("screen", tab="tree", cursor=outside, **view)
        before = self.api("screen", tab="tree", **view)
        self.task("Outside activity", other_lane)
        self.assertNotIn("activity", self.api("screen", tab="tree", since=before["revision"], **view))
        outside_before = pages("screen", tab="inbox", id=other)
        cursor = pages("screen", tab="inbox", **view)[-1]["id"]
        self.api("ack", project=self.project, cursor=cursor)
        self.assertFalse(pages("screen", tab="inbox", **view))
        self.assertEqual(pages("screen", tab="inbox"), outside_before)
        self.api("ack", cursor=outside_before[-1]["id"])
        self.assertFalse(pages("screen", tab="inbox", id=other))

    def test_timeline_attributes_handoffs_and_contributions_at_the_time_they_happened(self):
        self.tracker.pane_name = "Index build"
        task = self.task("Build index", status="todo")
        self.api("claim", project=self.project)
        self.api("update", id=task, status="todo")
        self.tracker.block, self.tracker.agent = "block:remote@worker", "Planner"
        self.tracker.pane_name = "Worker pane"
        self.api("claim", project=self.project)
        note = self.api("create", kind="comment", parent=task, description="Patch ready\nfor review")["id"]
        self.api("attach", id=task, location="index.patch", title="Index patch")
        self.tracker.block, self.tracker.agent = "block:review", "Reviewer"
        self.tracker.pane_name = "Review queue"
        self.api("update", id=task, title="Rebuild index")
        self.api("update", id=task, status="done")
        rows = self.api("timeline", id=task)["items"]
        self.assertTrue(all(r["subject_id"] == task and r["action"] != "state" for r in rows))
        self.assertEqual(rows[0]["task_owner"], {"agent": "Planner", "block_id": "block:remote@worker", "pane_name": "Worker pane"})
        self.assertEqual(rows[0]["subject_title"], "Rebuild index")
        handoff = next(r for r in rows if r["category"] == "handoff")
        self.assertEqual(handoff["previous_owner"], {"agent": "Planner", "block_id": "block:planning", "pane_name": "Index build"})
        self.assertEqual(handoff["block_id"], "block:remote@worker")
        comment = next(r for r in rows if r["item"] == note)
        self.assertEqual((comment["subject_title"], comment["detail"]), ("Build index", "Patch ready for review"))
        self.assertEqual(self.api("event", id=comment["id"])["changes"]["description"]["after"], "Patch ready\nfor review")
        artifact = next(r for r in rows if r["category"] == "artifact")
        self.assertEqual((artifact["subject_title"], artifact["detail"]), ("Build index", "Index patch · index.patch"))
        args = dict(id=self.project, actor_event=handoff["id"], limit=1)
        first = self.api("screen", tab="timeline", **args)
        self.assertEqual(first["items"][0]["id"], artifact["id"])
        self.api("create", kind="comment", parent=task, description="Newer contribution")
        second = self.api("timeline", cursor=first["next_cursor"], **args)
        self.assertEqual(second["items"][0]["id"], comment["id"])
        scoped = self.api("timeline", id=self.lane, actor_event=handoff["id"])
        self.assertEqual([r["id"] for r in scoped["items"]], [artifact["id"], comment["id"], handoff["id"]])
        with self.assertRaisesRegex(ValueError, "agent event"):
            self.api("timeline", actor_event=99999)

    def test_pane_rename_preserves_claim_and_historical_name(self):
        self.tracker.pane_name = "Parser"
        task = self.task("Fix", status="in progress")
        prior = self.api("event", id=self.api("get", id=task)["version"])
        self.assertEqual(prior["pane_name"], "Parser")
        self.tracker.pane_name = "Release checks"
        item = self.api("update", id=task, title="Fixed")
        self.assertEqual((item["owner_pane_name"], item["pane_name"]), ("Parser", "Release checks"))
        self.assertEqual(self.api("event", id=prior["id"])["pane_name"], "Parser")
        self.api("create", kind="comment", parent=task, description="Ready")
        self.assertEqual(self.api("screen", id=task, tab="details")["item"]["recent_comments"][0]["pane_name"],
                         "Release checks")
        self.assertEqual(self.api("attach", id=task, location="patch")["pane_name"], "Release checks")
        self.assertEqual(self.api("coordinate", id=self.project)["coordinator"]["pane_name"], "Release checks")
        self.assertEqual(self.api("update", id=task, status="todo")["owner_pane_name"], "")

    def test_timeline_coordination_dependency_and_delete(self):
        a, b = self.task("Implement"), self.task("Verify")
        self.api("depend", id=b, requires=a)
        self.api("update", id=a, title="Implement v2")
        self.api("coordinate", id=self.project)
        self.tracker.block, self.tracker.agent = "block:next", "Integrator"
        self.api("coordinate", id=self.project, version=self.api("get", id=self.project)["version"])
        rows = self.api("timeline", id=self.project)["items"]
        link = next(r for r in rows if r["action"] == "depend")
        self.assertEqual(link["detail"], f"#{a} Implement")
        self.assertNotIn("v2", link["detail"])
        takeover = next(r for r in rows if r["category"] == "handoff")
        self.assertEqual(takeover["detail"], "Planner → Integrator")
        revision = self.api("revision")["revision"]
        self.api("delete", id=self.project)
        for tab in ("tree", "history", "timeline", "ready", "inbox"):
            self.assertEqual(self.api("screen", tab=tab)["count"], 0)
        self.assertEqual(self.api("timeline", id=self.project)["items"], [])
        self.assertEqual(self.api("search", tab="history", query="Implement")["count"], 0)
        self.assertTrue(self.api("revision", id=a, since=revision)["deleted"])
        self.assertGreater(self.api("revision")["revision"], revision)
        self.assertGreater(self.create("project", "New"), b)

    def test_dependency_blocking_replacement_and_reopening(self):
        a, b, c = [self.task(t, status="todo") for t in "ABC"]
        self.api("depend", id=a, requires=b)
        self.api("update", id=a, status="blocked")
        self.assertEqual(self.state(a), "unmet prerequisites")
        self.api("update", id=b, status="superseeded", superseded_by=c)
        self.assertEqual(self.state(a), "unmet prerequisites")
        self.api("update", id=c, status="cancelled")
        self.assertEqual(self.state(a), "unmet prerequisites")
        self.api("update", id=c, status="done")
        self.assertEqual(self.state(a), "blocked")
        self.api("update", id=a, status="done")
        self.assertEqual(self.state(self.project), "done")
        self.api("update", id=c, status="todo")
        self.assertEqual(self.state(self.lane), "open")
        self.assertEqual(self.state(self.project), "open")

    def test_status_rules_and_version_conflicts(self):
        a = self.task("A")
        for status in sorted(STATUSES - {"superseded"}):
            self.assertEqual(self.api("update", id=a, status=status)["effective_status"], status)
        version = self.api("get", id=a)["version"]
        for fields in [dict(status="unmet prerequisites"), dict(status="superseded"),
                       dict(status="superseded", superseded_by=a), dict(superseded_by=a),
                       dict(color="red"), dict(title=""), dict(version=version - 1, title="Lost edit")]:
            with self.assertRaises(ValueError):
                self.api("update", id=a, **fields)
            self.assertEqual(self.api("get", id=a)["version"], version)
        self.api("update", id=a, title="New", version=version)
        self.assertEqual(self.api("get", id=a)["title"], "New")

    def test_project_prerequisites_cycles_and_atomic_rollback(self):
        other = self.create("project", "Second")
        lane = self.create("lane", "Ship", other)
        waiting = self.task("Deliver", lane, status="todo")
        root = self.task("Build", status="todo")
        self.api("depend", id=other, requires=self.project)
        revision = self.api("revision")
        for args in [dict(id=root, requires=waiting), dict(id=self.project, requires=other)]:
            with self.assertRaisesRegex(ValueError, "cycle"):
                self.api("depend", **args)
        self.assertEqual(self.api("revision"), revision)
        self.assertFalse(self.api("claim", project=other)["claimed"])
        self.assertEqual(self.api("dependencies", id=waiting)["items"][0]["id"], self.project)
        self.api("update", id=root, status="done")
        self.assertEqual(self.state(waiting), "todo")
        self.api("update", id=root, status="in review")
        self.assertEqual(self.state(waiting), "unmet prerequisites")
        self.api("undepend", id=other, requires=self.project)
        self.assertEqual(self.state(waiting), "todo")

    def test_comments_history_pagination_and_deletion(self):
        task = self.task("Plan", color="#2266aa", icon="◈")
        for parent in [self.project, self.lane, task]:
            comment = self.api("create", kind="comment", parent=parent, description="First line\nSecond line")
            self.tracker.agent, self.tracker.block = "Reviewer", "block:review"
            self.api("update", id=comment["id"], description="Reviewed")
            event = self.api("history", id=parent, limit=1)["items"][0]
            self.assertEqual(event["changes"]["description"]["before"], "First line\nSecond line")
            self.assertEqual((event["agent"], event["block_id"]), ("Reviewer", "block:review"))
        tasks = [task] + [self.task(str(i)) for i in range(7)]
        options = dict(kind="task", project=self.project, lane=self.lane, limit=3)
        ids = []
        while True:
            page = self.api("list", **options)
            ids.extend(item["id"] for item in page["items"])
            if "next_cursor" not in page:
                break
            options["cursor"] = page["next_cursor"]
        self.assertEqual(ids, tasks)
        newest = self.api("history", id=self.project, limit=2)
        older = self.api("history", id=self.project, limit=2, cursor=newest["next_cursor"])
        self.assertGreater(newest["items"][-1]["id"], older["items"][0]["id"])
        other = self.create("project", "Other")
        external = self.task("External", self.create("lane", "Other lane", other), status="todo")
        self.api("depend", id=external, requires=task)
        self.api("delete", id=self.project)
        self.assertEqual(self.state(external), "todo")
        self.assertEqual(self.api("list", kind="task", project=self.project)["count"], 0)
        self.assertEqual(self.api("history", id=task)["items"], [])
        self.assertTrue(all(e["project"] == other for e in self.api("history")["items"]))
        with self.assertRaisesRegex(ValueError, "No matching history entry"):
            self.api("event", id=event["id"])
        with self.assertRaisesRegex(ValueError, "No matching history entry"):
            self.api("event", id=999999)
        self.assertTrue(self.api("screen", id=task)["deleted"])
        with self.assertRaises(ValueError):
            self.api("update", id=task, title="Too late")

    def test_concurrent_claims_and_actor_identity(self):
        task = self.task("Only ready task", status="todo")
        self.task("Backlog")
        blocked = self.task("Waiting", status="todo")
        self.api("depend", id=blocked, requires=task)
        def claim(index):
            response = subprocess.run([*STORE, f"block:{index}", f"Agent {index}"],
                                      input=json.dumps(dict(op="claim", project=self.project, lane=self.lane)),
                                      text=True, check=True, capture_output=True)
            return json.loads(response.stdout)
        with ThreadPoolExecutor(max_workers=8) as pool:
            won = [r["task"] for r in pool.map(claim, range(8)) if r["claimed"]]
        self.assertEqual([r["id"] for r in won], [task])
        row = won[0]
        self.assertEqual((row["owner_agent"], row["owner_block"]), (row["agent"], row["block_id"]))
        self.assertEqual(self.api("update", id=task, status="todo")["owner_block"], "")
        with self.assertRaises(ValueError):
            Tracker().run(dict(op="update", id=task, status="done"))

    def test_live_screen_handles_empty_and_changed_revisions(self):
        first = self.api("screen", id=self.lane)
        self.assertEqual(first["count"], 0)
        self.assertEqual(self.api("screen", id=self.lane, since=first["revision"]), self.api("revision"))
        row = self.task("New", status="done")
        updated = self.api("screen", id=self.lane, since=first["revision"])
        self.assertEqual(updated["item"]["effective_status"], "done")
        self.assertEqual(updated["items"][0]["id"], row)

    def test_tree_pages_follow_hierarchy_and_keep_ancestors(self):
        second = self.create("project", "Second")
        lane2 = self.create("lane", "Design", self.project)
        design = self.task("Mockup", lane2)
        build = self.task("Build it")
        expected = [self.project, self.lane, build, lane2, design, second]
        tree = dict(tab="tree", limit=2)
        first = self.api("screen", **tree)
        middle = self.api("screen", cursor=first["next_cursor"], **tree)
        last = self.api("screen", cursor=middle["next_cursor"], **tree)
        self.assertEqual([r["id"] for page in (first, middle, last) for r in page["items"]], expected)
        self.assertEqual([r["id"] for r in middle["context"]], [self.project, self.lane])
        self.assertEqual([r["id"] for r in last["context"]], [self.project, lane2])
        self.assertNotIn("next_cursor", last)
        def visible(**args):
            return [r["id"] for r in self.api("screen", tab="tree", **args)["items"]]
        self.assertEqual(visible(folded=str(self.lane)), [self.project, self.lane, lane2, design, second])
        self.assertEqual(visible(folded=str(self.project)), [self.project, second])
        self.api("delete", id=self.project)
        self.assertEqual(visible(cursor=build), [second])

    def test_hide_finished_work_before_paging_and_searching(self):
        review = self.task("Check build", status="in review")
        done = self.task("Check release", status="done")
        self.task("Check obsolete build", status="superseded", superseded_by=review)
        closed_lane = self.create("lane", "Check docs", self.project)
        self.task("Check manual", closed_lane, status="cancelled")
        closed_project = self.create("project", "Check archive")
        archive = self.create("lane", "Archive", closed_project)
        self.task("Check archived work", archive, status="done")
        empty = self.create("project", "Check new project")
        for parent in (done, closed_lane, closed_project):
            self.api("create", kind="comment", parent=parent, description="Check closed comment")
        comment = self.api("create", kind="comment", parent=review, description="Check review comment")["id"]

        def pages(op, **args):
            rows = []
            while True:
                page = self.api(op, hide_finished=True, limit=1, **args)
                rows.extend(page["items"])
                if "next_cursor" not in page:
                    return rows
                args["cursor"] = page["next_cursor"]

        tree = pages("screen", tab="tree")
        self.assertEqual([r["id"] for r in tree], [self.project, self.lane, review, empty])
        self.assertTrue(tree[1]["last_child"] and tree[2]["last_child"])
        self.assertEqual((tree[1]["completed"], tree[1]["total"]), (2, 3))
        self.assertEqual([r["id"] for r in pages("screen", tab="tree", folded=str(self.project))],
                         [self.project, empty])
        self.assertEqual([r["id"] for r in pages("screen", tab="work", id=self.lane)], [review])
        self.assertEqual([r["id"] for r in pages("search", tab="tree", query="check")], [review, empty, comment])
        self.assertEqual([r["id"] for r in pages("search", tab="work", id=self.lane, query="check")], [review])
        self.api("update", id=review, status="done")
        self.assertEqual([r["id"] for r in pages("screen", tab="tree")], [empty])
        self.assertEqual(pages("screen", tab="work", id=self.lane), [])
        self.assertIn(done, [r["id"] for r in self.api("screen", tab="tree")["items"]])

    def test_progress_names_current_blockers_and_preserves_the_claim(self):
        upstream = self.create("project", "Upstream")
        lane = self.create("lane", "Build", upstream)
        build = self.task("Build upstream", lane, status="todo")
        design = self.task("Approve mockups", status="todo")
        work = self.task("Publish", status="in progress")
        self.api("depend", id=self.project, requires=upstream)
        self.api("depend", id=work, requires=design)

        def page():
            return self.api("screen", tab="tree", cursor=design, limit=1)

        current = page()
        row = current["items"][0]
        self.assertEqual((row["id"], row["owner_agent"]), (work, "Planner"))
        self.assertEqual(row["blocker"], dict(id=design, kind="task", title="Approve mockups", count=2))
        self.assertEqual(current["context"][0]["blocker"]["id"], upstream)
        self.api("update", id=design, status="done")
        self.assertEqual(page()["items"][0]["blocker"], dict(id=upstream, kind="project", title="Upstream", count=1))
        self.api("update", id=build, status="done")
        active = page()["items"][0]
        self.assertEqual(active["effective_status"], "in progress")
        self.assertNotIn("blocker", active)
        self.api("update", id=work, status="blocked")
        self.assertNotIn("blocker", page()["items"][0])

    def test_project_feed_is_scoped_ordered_and_bounded_while_folded(self):
        task = self.task("Run checks", status="todo")
        other = self.create("project", "Other")
        first = self.api("screen", tab="tree", id=self.project)
        for i in range(5):
            self.api("create", kind="comment", parent=task, description=f"Update {i}\nfrom the runner")
        self.api("create", kind="comment", parent=other, description="Other project")
        self.api("update", id=task, status="done")
        tree = self.api("screen", tab="tree", id=self.project, folded=str(self.project), since=first["revision"])
        self.assertEqual(tree["count"], 1)
        feed = tree["items"][0]["feed"]
        self.assertEqual([e["text"] for e in feed], ["Update 2 from the runner", "Update 3 from the runner",
                                                     "Update 4 from the runner", "Run checks"])
        self.assertTrue(all(e["subject_id"] == task for e in feed))
        self.assertEqual(feed[-1]["category"], "finish")
        self.assertEqual([e["id"] for e in feed], sorted(e["id"] for e in feed))
        rows = self.api("screen", tab="tree")["items"]
        self.assertEqual(next(r for r in rows if r["id"] == other)["feed"][-1]["text"], "Other project")
        self.assertNotIn("feed", self.api("get", id=self.project))

    def test_preview_updates_on_comments_and_history(self):
        task = self.task("Run", status="todo")
        for parent in (self.project, self.lane, task):
            for i in range(3):
                self.api("create", kind="comment", parent=parent, description=f"{parent} note {i}")
        first = self.api("screen", tab="tree")
        self.api("update", id=task, status="done")
        updated = self.api("screen", tab="tree", since=first["revision"])
        self.assertGreater(updated["revision"], first["revision"])
        for item in updated["items"]:
            self.assertEqual([c["body"] for c in item["recent_comments"]],
                             [f'{item["id"]} note {i}' for i in (2, 1)])
            self.assertEqual(item["recent_history"][0]["status"], "done")
            detail = self.api("screen", tab="details", id=item["id"])["item"]
            self.assertEqual(detail["recent_history"], item["recent_history"])
            self.assertEqual(detail["recent_history"][0]["block_id"], self.tracker.block)
        text = "界" * 241
        comment = self.api("create", kind="comment", parent=task, description=text)
        excerpt = self.api("screen", tab="details", id=task)["item"]["recent_comments"][0]
        self.assertEqual(excerpt["body"], text[:240])
        self.assertTrue(excerpt["truncated"])
        self.assertEqual(self.api("get", id=comment["id"])["description"], text)


if __name__ == "__main__":
    unittest.main()
