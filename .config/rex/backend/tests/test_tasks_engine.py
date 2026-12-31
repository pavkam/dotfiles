"""Board logic on sparse historical boards from before pane and priority fields."""
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from rexbackend.tasks import cli, engine, files, jsonx, timeline  # noqa: E402
from rexbackend.tasks.values import Failure  # noqa: E402


class HistoricalBoardTests(unittest.TestCase):
    def setUp(self):
        db = files.Board("")
        db.state = {"item_floor": 75}
        db.revision = 2000
        for item_id, kind, fields in [
            (30, "project", {"title": "Project", "project": 30}),
            (10, "lane", {"title": "Lane", "project": 30, "lane": 10, "parent": 30}),
            (6, "task", {"title": "Straße", "project": 30, "lane": 10, "parent": 10, "status": "todo"}),
            (2, "task", {"title": "Other", "project": 30, "lane": 10, "parent": 10, "status": "todo"}),
        ]:
            db.items[item_id] = dict(fields, id=item_id, kind=kind)
        for event_id, item_id, action, changes in [
            (1500, 6, "updated", {"title": ["Early", "Straße"]}),
            (1000, 6, "attached", {"title": [None, "Artifact"]}),
            (23, 2, "created", {"title": [None, "Other"]}),
            (80, 6, "created", {"title": [None, "Early"]}),
        ]:
            db.events[event_id] = {"id": event_id, "item": item_id, "kind": "task", "project": 30, "lane": 10,
                                   "parent": 10, "at": "2020-01-01T00:00:00.000Z", "action": action,
                                   "changes": changes, "agent": "Builder", "block_id": "block:old"}
        self.db = db
        self.t = engine.new(db, "block:test", "Builder", "⠋  Build")
        self.t.refresh([30, 10, 6, 2])

    def run_op(self, op, **args):
        return self.t.run(dict(args, op=op))

    def test_project_show_takes_one_snapshot_and_continues_only_overflowing_lists(self):
        requests = []
        board = cli.Board.__new__(cli.Board)

        def call(op, **args):
            requests.append(op)
            return self.run_op(op, **{k: v for k, v in args.items() if v is not None})

        board.call = call
        self.run_op("depend", id=6, requires=2)
        self.run_op("scope", id=6, repo="app", path="lib")
        self.run_op("attach", id=6, title="Report", location="report")
        task = cli.show(board, SimpleNamespace(id=6))
        self.assertEqual(requests, ["show"])
        self.assertEqual(task["item"], self.run_op("get", id=6))
        self.assertEqual(task["needs"], self.run_op("dependencies", id=6)["items"])
        self.assertEqual(task["paths"], self.run_op("scopes", id=6)["items"])
        self.assertEqual(task["artifacts"], self.run_op("artifacts", id=6)["items"])
        self.assertEqual(task["comments"], [])
        self.assertEqual(task["conflicts"], [])
        for i in range(101):
            self.run_op("create", kind="comment", parent=6, description=str(i))
        requests.clear()
        task = cli.show(board, SimpleNamespace(id=6))
        self.assertEqual(requests, ["show", "list"])
        self.assertEqual([row["description"] for row in task["comments"]], [str(i) for i in range(101)])
        requests.clear()
        lane = cli.show(board, SimpleNamespace(id=10))
        self.assertEqual(requests, ["show"])
        self.assertEqual(lane["tasks"], self.run_op("list", kind="task", lane=10)["items"])

        for refusal in ("Choose an operation: get, list", "The reply is too large for mesh. Ask for less with limit."):
            def separate(op, **args):
                if op == "show":
                    raise Failure(refusal)
                return call(op, **args)

            board.call = separate
            self.assertEqual(cli.show(board, SimpleNamespace(id=6)), task)
        board.call = Mock(side_effect=Failure("Board unavailable"))
        with self.assertRaisesRegex(Failure, "Board unavailable"):
            cli.show(board, SimpleNamespace(id=6))
        board.call.assert_called_once_with("show", id=6)

    def test_program_type_survives_renames_and_handoffs(self):
        # Both agents have custom labels. A later comment must not replace
        # the program that owns the task, even after its pane has closed.
        writer = engine.new(self.db, "block:test", "Builder", "Work", "codex")
        task = writer.run({"op": "claim", "project": 30})["task"]
        self.assertEqual((task["owner_program"], task["owner_agent"]), ("codex", "Builder"))
        reader = engine.new(self.db, "block:other", "Reviewer", "Work", "claude")
        reader.run({"op": "update", "id": task["id"], "description": "Reviewing"})
        shown = reader.run({"op": "get", "id": task["id"]})
        self.assertEqual((shown["pane_program"], shown["owner_program"]), ("claude", "codex"))
        events = reader.run({"op": "history", "id": task["id"]})["items"]
        self.assertIn("codex", [e.get("pane_program") for e in events])
        self.assertEqual(events[0]["pane_program"], "claude")
        self.assertEqual(events[0]["pane_name"], "Work")
        reader.run({"op": "update", "id": task["id"], "status": "todo"})
        self.assertEqual(reader.run({"op": "get", "id": task["id"]})["owner_program"], "")

    def test_history_titles_and_tree(self):
        db, run = self.db, self.run_op
        self.assertEqual(self.t.pane_name, "Build")
        self.assertTrue(engine.is_write("claim") and not engine.is_write("wait"))
        self.assertEqual(timeline.title_at(db, 6, 1200), "Early")
        self.assertEqual(timeline.title_at(db, 6, 1500), "Straße")
        self.assertEqual(timeline.title_at(db, 6, 79), "")
        old = run("event", id=80)
        self.assertEqual(old["pane_name"], "")
        self.assertIsNone(old["changes"]["title"]["before"])
        project = run("get", id=30)
        self.assertEqual((project["parent"], project["lane"], project["coordinator"]), (None, None, None))
        self.assertFalse({"parent", "lane", "coordinator"} & set(db.items[30]))
        tree = run("screen", tab="tree", limit=2)
        self.assertEqual([r["id"] for r in tree["items"]], [30, 10])
        children = run("screen", tab="tree", cursor=tree["next_cursor"])
        self.assertEqual([r["id"] for r in children["context"]], [30, 10])
        self.assertEqual([r["id"] for r in children["items"]], [2, 6])
        self.assertFalse({"recent_history", "watching"} & set(db.items[6]))
        self.assertEqual(run("search", tab="tree", query="STRASSE")["items"][0]["id"], 6)
        self.assertEqual(run("search", tab="work", id=10, query="STRASSE", limit=1)["items"][0]["id"], 6)
        after = run("search", tab="history", id=6, query="'after': 'STRASSE'", limit=1)
        self.assertEqual(after["items"][0]["id"], 1500)
        self.assertEqual(jsonx.encode(run("search", tab="tree", query="absent")["items"]), "[]")

    def test_tree_previews_match_details_for_ancestors_and_comments(self):
        run = self.run_op
        for parent in (30, 10, 6, 2):
            for n in range(3):
                run("create", kind="comment", parent=parent, description=f"Follow-up {n}")
        run("update", id=6, title="Follow-up task")
        run("update", id=10, title="Follow-up lane")
        with patch.object(self.t, "scoped_events", wraps=self.t.scoped_events) as scan:
            tree = run("screen", tab="tree", cursor=10)
            search = run("search", tab="tree", query="Follow-up")
            scan.assert_not_called()
        for row in tree["context"] + tree["items"] + search["items"]:
            item = run("screen", tab="details", id=row["id"])["item"]
            for field in ("recent_comments", "recent_history"):
                self.assertEqual(row.get(field), item.get(field), (row["id"], field))

    def test_details_list_both_ends_of_links_and_claims_in_one_snapshot(self):
        run = self.run_op
        run("depend", id=6, requires=2)
        for i in range(5):
            run("scope", id=6, repo="app", path=f"lib/{i}")
        run("scope", id=2, repo="app", path="lib")
        run("update", id=2, status="in progress")
        run("attach", id=6, title="Report", location="out/report", description="Long content")
        earlier = run("create", kind="project", title="Platform")["id"]
        run("depend", id=30, requires=earlier)
        dependents = []
        for i in range(5):
            task = run("create", kind="task", parent=10, title=f"Build {i}")["id"]
            run("depend", id=task, requires=6)
            dependents.append(task)
        result = run("screen", id=6, tab="details")
        relations = result["item"]["relations"]
        self.assertEqual({(r["relation"], r["id"]) for r in relations},
                         {("requires", 2), ("project requires", earlier), ("conflict", 2)}
                         | {("required by", task) for task in dependents})
        self.assertEqual({r["id"] for r in relations[:2]}, {2, earlier})
        self.assertTrue(all(r["unmet"] for r in relations[:-1]))
        self.assertEqual(relations[-1]["relation"], "conflict")
        holder = relations[-1]
        self.assertEqual((holder["repo"], holder["path"], holder["owner_agent"]), ("app", "lib", "Builder"))
        self.assertNotIn("related", result["item"])
        scopes = run("screen", id=6, tab="scopes", limit=3)
        self.assertIn("next_cursor", scopes)
        self.assertEqual(run("screen", id=6, tab="artifacts")["items"][0]["description"], "Long content")
        self.assertNotIn("relations", run("get", id=6))
        self.assertNotIn("relations", scopes["item"])
        reverse = run("screen", id=earlier, tab="details")["item"]["relations"]
        self.assertEqual([(r["relation"], r["id"]) for r in reverse], [("required by", 30)])
        self.assertNotIn("item", run("screen", id=6, tab="details", since=result["revision"]))

    def test_replacements_and_unlinked_relations(self):
        run = self.run_op
        run("depend", id=2, requires=6)
        run("update", id=2, status="cancelled")
        for item in (2, 6):
            self.assertFalse(run("screen", id=item, tab="details")["item"]["relations"][0]["unmet"])
        run("undepend", id=2, requires=6)
        self.assertEqual(run("screen", id=6, tab="details")["item"]["relations"], [])
        run("update", id=2, status="superseded", superseded_by=6)
        for item, expected in [(2, ("replacement", 6)), (6, ("replaces", 2))]:
            rows = run("screen", id=item, tab="details")["item"]["relations"]
            self.assertEqual([(r["relation"], r["id"]) for r in rows], [expected])

    def test_recent_activity_uses_the_event_body_once_in_audit_order(self):
        run = self.run_op
        run("update", id=6, status="in progress")
        note = run("create", kind="comment", parent=6, description="Ready for review")
        run("update", id=6, status="blocked")
        run("update", id=note["id"], description="Waiting for review")
        for key in (6, 10, 30):
            item = run("screen", id=key, tab="details")["item"]
            self.assertEqual(item["recent_history"][0]["item"], note["id"])
            if key == 6:
                self.assertEqual(item["recent_comments"][0]["body"], "Waiting for review")
            activity = item["recent_activity"]
            self.assertEqual([e["summary"] for e in activity[:4]],
                             ["Edited a comment", "Marked blocked", "Left a comment", "Started work"])
            self.assertEqual([e["detail"] for e in activity if e["category"] == "comment"],
                             ["Waiting for review", "Ready for review"])
            self.assertFalse(any(e["action"] == "state" for e in activity))
            feed = run("timeline", id=key, limit=6)["items"]
            self.assertEqual([e["id"] for e in activity], [e["id"] for e in feed])
            self.assertEqual(activity[1]["status"], "blocked")
        self.assertNotIn("recent_activity", run("screen", id=note["id"], tab="details")["item"])
        self.assertNotIn("recent_activity", self.db.items[6])

    def test_details_keep_comment_paragraphs_and_indicate_older_activity(self):
        run = self.run_op
        self.assertNotIn("more_activity", run("screen", id=6, tab="details")["item"])
        text = "Review\n\n- First\n- Second\n" + "界" * 220
        for _ in range(7):
            run("create", kind="comment", parent=6, description=text)
        item = run("screen", id=6, tab="details")["item"]
        self.assertTrue(item["more_activity"])
        self.assertEqual(len(item["recent_activity"]), 6)
        self.assertEqual(item["recent_activity"][0]["detail"], text[:240] + "…")
        self.assertNotIn("\n", run("timeline", id=6)["items"][0]["detail"])

    REQUEST = "0194-request-of-one-editor"

    def post(self, text="Ship it", tracker=None, **fields):
        return (tracker or self.t).run({"op": "create", "kind": "comment", "parent": 6, "description": text,
                                        "request_id": self.REQUEST, **fields})

    def test_a_repeated_request_never_posts_a_second_comment(self):
        first = self.post()
        self.assertNotIn("repeated", first)
        revision, count = self.db.revision, len(self.db.items)
        # The answer to the first got lost, and the text may have changed since.
        for text, same in (("Ship it", True), ("Ship it now", False)):
            again = self.post(text)
            self.assertEqual((again["id"], again["description"], again["repeated"], again["same_text"]),
                             (first["id"], "Ship it", True, same))
        # The same pane comes over another route, and somebody else edits the comment.
        for block in ("block:test@laptop", "block:test@laptop.example"):
            again = self.post(tracker=engine.new(self.db, block, "Builder", ""))
            self.assertEqual((again["id"], again["same_text"]), (first["id"], True))
        self.assertEqual((self.db.revision, len(self.db.items)), (revision, count))
        engine.new(self.db, "block:other", "Editor", "").run(
            {"op": "update", "id": first["id"], "description": "Shipped"})
        again = self.post()
        self.assertEqual((again["id"], again["description"], again["same_text"]), (first["id"], "Shipped", True))

    def test_equal_text_with_another_request_is_posted_again(self):
        ids = {self.post("Done")["id"], self.post("Done", request_id=self.REQUEST + "-2")["id"],
               self.run_op("create", kind="comment", parent=6, description="Done")["id"]}
        self.assertEqual(len(ids), 3)

    def test_a_known_request_is_refused_anywhere_else(self):
        self.post()
        revision = self.db.revision
        # Another pane with the same names, and another task.
        for fields in ({"tracker": engine.new(self.db, "block:reused", "Builder", "⠋  Build")}, {"parent": 2}):
            with self.assertRaisesRegex(Failure, "belongs to another comment"):
                self.post(**fields)
        self.assertEqual(self.db.revision, revision)

    def test_request_ids_stay_out_of_every_reply(self):
        note = self.post()
        for reply in (note, self.post(), self.run_op("get", id=note["id"]), self.run_op("show", id=6),
                      self.run_op("list", kind="comment", parent=6), self.run_op("history", id=note["id"]),
                      self.run_op("event", id=note["version"]), self.run_op("screen", id=6, tab="work"),
                      self.run_op("screen", id=6, tab="details"), self.run_op("search", query="request"),
                      self.run_op("timeline", id=6), list(self.db.events.values())):
            self.assertNotIn(self.REQUEST, jsonx.encode(reply))

    def test_only_recent_requests_are_kept(self):
        for n in range(engine.REQUESTS_KEPT + 5):
            if n == 3:
                early = self.db.revision
            if n == 5:
                late = self.db.revision
            self.post(request_id=f"{self.REQUEST}-{n}")
        self.assertEqual(len(self.db.state["comment_requests"]), engine.REQUESTS_KEPT)
        self.assertTrue(self.post(request_id=f"{self.REQUEST}-{n}", request_since=0)["repeated"])
        # The first five were dropped. A repeat that could be one of them is refused, and writes nothing.
        revision = self.db.revision
        for since in (0, early):
            with self.assertRaisesRegex(Failure, "Too many comments since the first try"):
                self.post(request_id=f"{self.REQUEST}-3", request_since=since)
        self.assertEqual(self.db.revision, revision)
        # One that began later surely never came, and a first try needs no check.
        self.assertNotIn("repeated", self.post(request_id=self.REQUEST + "-late", request_since=late))
        self.assertNotIn("repeated", self.post(request_id=self.REQUEST + "-new"))

    def test_request_ids_are_checked(self):
        for fields in ({"request_id": "short"}, {"request_id": 7}, {"request_id": self.REQUEST + "\n"},
                       {"request_id": "a" * 81}, {"request_id": None}, {"description": 7},
                       {"request_since": -1}, {"request_since": "1"}, {"request_since": True},
                       {"kind": "task", "parent": 10, "title": "No"}):
            revision = self.db.revision
            with self.assertRaises(Failure, msg=str(fields)):
                self.post(**fields)
            self.assertEqual(self.db.revision, revision)

    def test_invalid_requests_change_nothing(self):
        for request in [[], {"op": "get", "id": "6"}, {"op": "event", "id": 80, "live": 1},
                        {"op": "screen", "folded": False}, {"op": "screen", "hide_finished": None},
                        {"op": "queue", "project": 30, "limit": 101}, {"op": "list", "kind": "task", "cursor": 1.5},
                        {"op": "claim", "project": 30, "priority": 2},
                        {"op": "prioritize", "id": 2, "priority": 2147483648}]:
            revision = self.db.revision
            with self.assertRaises(Failure, msg=repr(request)):
                self.t.run(request)
            self.assertEqual(self.db.revision, revision)

    def test_cancel_task_and_lane(self):
        run, items = self.run_op, self.db.items
        run("update", id=6, status="done")
        run("cancel", id=2)
        self.assertEqual(items[2]["status"], "cancelled")
        run("update", id=2, status="todo")
        run("cancel", id=10)
        self.assertEqual((items[6]["status"], items[2]["status"]), ("done", "cancelled"))
        revision = self.db.revision
        run("cancel", id=10)
        self.assertEqual(self.db.revision, revision)
        with self.assertRaises(Failure):
            run("cancel", id=30)

    def test_tree_dates_the_current_active_status(self):
        def stamp(minute):
            return "2026-01-02T03:%02d:00.000Z" % minute

        def at(minute, op, **args):
            with patch.object(engine.system, "utc_stamp", return_value=stamp(minute)):
                return self.run_op(op, **args)

        def since(item=6):
            tree = {r["id"]: r for r in self.run_op("screen", tab="tree")["items"]}
            found = {r["id"]: r for r in self.run_op("search", tab="tree", query="#%d" % item)["items"]}
            self.assertEqual(tree[item].get("status_since"), found[item].get("status_since"))
            return tree[item].get("status_since")

        self.assertIsNone(since())
        at(1, "update", id=6, status="in progress")
        self.assertEqual(since(), stamp(1))
        # Later activity keeps the time, however many events follow.
        at(2, "create", kind="comment", parent=6, description="Halfway")
        at(3, "update", id=6, title="Renamed")
        at(4, "update", id=6, description="More")
        at(5, "prioritize", id=6, priority=90)
        self.assertEqual(since(), stamp(1))
        at(6, "update", id=6, status="in review")
        self.assertEqual(since(), stamp(6))
        at(7, "update", id=6, status="in progress")
        self.assertEqual(since(), stamp(7))
        # An unmet prerequisite interrupts the displayed status.
        at(8, "depend", id=6, requires=2)
        self.assertIsNone(since())
        at(9, "update", id=2, status="done")
        self.assertEqual(since(), stamp(9))
        self.assertIsNone(since(2))
        revision = self.db.revision
        since()
        self.assertEqual(self.db.revision, revision)
        self.assertNotIn("status_since", self.db.items[6])
        # An audit that ends in another status, or has none, gives no time.
        self.db.items[2]["effective_status"] = "in review"
        self.assertIsNone(since(2))
        for event in self.db.events.values():
            if event["item"] == 6:
                event["changes"].pop("effective_status", None)
        self.assertIsNone(since())
        at(10, "update", id=6, status="done")
        self.assertIsNone(since())

    def test_queue_supersede_comments_and_file_edits(self):
        db, run = self.db, self.run_op
        page = run("queue", project=30, limit=1)
        self.assertEqual((page["items"][0]["id"], page["next_cursor"]), (2, 23))
        run("prioritize", id=2, priority=-10)
        rest = run("queue", project=30, cursor=page["next_cursor"])
        self.assertEqual([r["id"] for r in rest["items"]], [6, 2])
        run("update", id=2, status="superseded", superseded_by=6)
        run("update", id=2, status="todo")
        self.assertNotIn("superseded_by", db.items[2])
        releases = [e["changes"]["superseded_by"] for e in run("history", id=2)["items"]
                    if (e["changes"].get("superseded_by") or {}).get("before") == 6]
        self.assertEqual(releases, [{"before": 6, "after": None}])
        note = run("create", kind="comment", parent=6, description="界" * 241)
        self.assertEqual(note["id"], 76)
        self.assertEqual(db.events[note["version"]]["pane_name"], "Build")
        excerpt = run("screen", id=6, tab="details")["item"]["recent_comments"][0]
        self.assertTrue(excerpt["truncated"])
        self.assertEqual(len(excerpt["body"]), 240)

        # A record restored outside the tracker compares against its chronological audit.
        db.items[6]["title"] = "Follow-up"
        self.t.record_file_edit(db.items[6], False)
        edit = run("event", id=db.items[6]["version"])
        self.assertEqual(edit["changes"]["title"], {"before": "Straße", "after": "Follow-up"})
        self.t.archive_file(76, ["hash", "comment", 30, 10, 6, ""])
        self.assertIsNone(db.state["removed_files"]["76"]["superseded_by"])
        self.assertNotIn("superseded_by", db.items[76])
        self.assertTrue(run("screen", id=76)["deleted"])


if __name__ == "__main__":
    unittest.main()
