"""Run the shared project entry point with isolated Rex accounts and SSH routes."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from task_cli import STORE
BLOCK = "block:12345678-1234-1234-1234-123456789abc"
OTHER = "block:23456789-1234-1234-1234-123456789abc"


class SharedProjectTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.env = dict(os.environ, PATH=tmp.name + os.pathsep + os.environ["PATH"], ROOT=tmp.name,
                        REX_TASK_REPOSITORY=str(self.root / "desk/game"), PYTHONDONTWRITEBYTECODE="1", MACHINE="desk", HOME=str(self.root / "desk"),
                        XDG_STATE_HOME=str(self.root / "desk/state"), XDG_CONFIG_HOME=str(self.root / "desk/config"))
        self.args = dict(hosts="Builder,Review", instance="desk", title="Review 'quotes' and $HOME",
                         inventory=[{"label": name.title(), "endpoints": ["ssh://" + name]}
                                    for name in ("builder", "review")])
        # Each host gets the backend shipped into its own ~/.cache on first contact.
        for host in ("desk", "builder", "review"):
            subprocess.run(["git", "init", "-q", str(self.root / host / "game")], check=True)
            (self.root / host / "config/rex").mkdir(parents=True)
        self.executable("rex", """#!/bin/sh
case "$1" in
  actions) echo '{"actions":[{"name":"task_tracker"}]}' ;;
  whoami) printf '{"instance_id":"%s"}' "$MACHINE" ;;
  *) exit 1 ;;
esac
""")
        self.executable("ssh", """#!/bin/sh
while [ "$1" != "--" ]; do shift; done
shift
case "$1" in builder|review) ;; *) echo 'unknown host' >&2; exit 1 ;; esac
if [ -f "$ROOT/$MACHINE-no-$1" ]; then echo 'route unavailable' >&2; exit 1; fi
export MACHINE="$1" HOME="$ROOT/$1" XDG_STATE_HOME="$ROOT/$1/state" XDG_CONFIG_HOME="$ROOT/$1/config"
exec /bin/sh -c "$2"
""")

    def executable(self, name, script):
        path = self.root / name
        path.write_text(script)
        path.chmod(0o700)

    def project(self, error=None, **kw):
        run = subprocess.run([*STORE, "--project", BLOCK],
                             env=self.env, input=json.dumps(dict(self.args, **kw)), capture_output=True, text=True)
        if error:
            self.assertNotEqual(run.returncode, 0)
            self.assertIn(error, run.stderr)
        else:
            self.assertEqual(run.returncode, 0, run.stderr)
            return json.loads(run.stdout)

    def api(self, who, op, **kw):
        host = who["host"] if who["host"] != "local" else "desk"
        home = self.root / host.lower()
        env = dict(self.env, MACHINE=home.name, HOME=str(home), REX_TASK_REPOSITORY=str(home / "game"), XDG_STATE_HOME=str(home / "state"),
                   XDG_CONFIG_HOME=str(home / "config"))
        run = subprocess.run([*STORE, BLOCK if host == "desk" else OTHER, host],
                             input=json.dumps(dict(board=who["board"], op=op, **kw)), text=True,
                             capture_output=True, env=env)
        self.assertEqual(run.returncode, 0, run.stderr)
        return json.loads(run.stdout)

    def test_three_servers_one_project(self):
        p = self.project(pane_name="Build coordinator")
        self.assertEqual(p["coordinator"]["pane_name"], "Build coordinator")
        desk, builder, review = p["participants"]
        self.assertTrue(p["created"])
        self.assertEqual(p["authority"], "Builder")
        self.assertEqual([x["board"] for x in p["participants"]], [p["board"], "local", p["board"]])
        self.assertIn("project --board local ", builder["handoff"])
        self.assertIn(f"project --board {p['board']} ", review["handoff"])
        self.assertIn(f"claim {p['id']} --lane {review['lane']}.", review["handoff"])
        self.assertEqual(self.api(review, "brief", project=p["id"])["count"], 3)
        self.api(review, "watch", id=p["id"])
        item = self.api(desk, "create", kind="task", parent=review["lane"], status="todo", title="Check")
        result = self.api(review, "claim", project=p["id"], lane=review["lane"])
        self.assertEqual(result["task"]["id"], item["id"])
        self.assertEqual(result["task"]["owner_block"], OTHER + "@review")
        self.assertFalse(self.api(builder, "claim", project=p["id"])["claimed"])
        self.api(review, "update", id=item["id"], status="done")
        self.assertEqual(self.api(desk, "get", id=item["id"])["effective_status"], "done")
        self.assertGreater(self.api(review, "inbox")["count"], 0)
        again = self.project(hosts="Local, review, BUILDER")
        self.assertFalse(again["created"])
        self.assertEqual(again["lanes"], p["lanes"])
        self.assertEqual(self.api(desk, "list", kind="project")["count"], 1)
        self.assertEqual(self.api(review, "list", kind="project")["items"][0]["title"], self.args["title"])
        authority = self.root / "builder/game/.tasks"
        task_file = authority / str(p["id"]) / str(review["lane"]) / str(item["id"]) / "task.json"
        self.assertEqual(json.loads(task_file.read_text())["status"], "done")
        for host in ("desk", "review"):
            self.assertFalse((self.root / host / "game/.tasks").exists())

    def test_team_roles_across_authority_and_remote_panes(self):
        plan = self.project(pane_name="agent-lead")
        project = plan["id"]
        lead, builder, reviewer = plan["participants"]
        self.assertIn("join", builder["handoff"])
        self.api(lead, "team", project=project, wip=1)
        for participant, role in [(builder, "builder"), (reviewer, "reviewer")]:
            row = self.api(participant, "join", project=project, pane_name="agent-" + role)
            self.api(lead, "assign", project=project, member=row["member"], role=role, lane=builder["lane"])
        # The same block UUID on two hosts must retain two distinct roles.
        team = self.api(lead, "brief", project=project)["team"]
        self.assertEqual([m["block_id"] for m in team["members"]], [OTHER + "@builder", OTHER + "@review"])
        task = self.api(lead, "create", kind="task", parent=builder["lane"], title="Code", status="todo")["id"]
        self.assertFalse(self.api(reviewer, "claim", project=project)["claimed"])
        self.assertTrue(self.api(builder, "claim", project=project)["claimed"])
        question = self.api(builder, "ask", id=task, description="Target?")
        pending = self.api(lead, "wait", project=project, timeout=0)["team"]["questions"]
        self.assertEqual(pending[0]["block_id"], OTHER + "@builder")
        self.api(lead, "answer", id=question["id"], description="Portable")
        self.api(builder, "attach", id=task, location="commit")
        submitted = self.api(builder, "update", id=task, status="in review")
        self.api(reviewer, "review", id=task, version=submitted["version"], description="Checked")
        self.api(lead, "update", id=task, status="integrating")
        self.api(lead, "update", id=task, status="done")
        summary = self.api(builder, "brief", project=project)["team"]
        self.assertEqual(summary["used"], 0)
        self.assertEqual(summary["next"], [{"action": "finish"}])
        self.assertEqual(self.api(lead, "get", id=project)["effective_status"], "done")
        self.api(lead, "uncoordinate", id=project)
        self.assertIsNone(self.api(builder, "brief", project=project)["coordinator"])

    def test_route_selection_and_private_settings(self):
        path = self.root / "desk/config/rex/task-boards.json"
        path.write_text(json.dumps({"boards": {"other": "example"}, "origin": "desktop", "extra": True}))
        (self.root / "review-no-builder").touch()
        p = self.project()
        self.assertEqual(p["authority"], "Review")
        self.assertEqual(json.loads(path.read_text()), dict(boards={"other": "example", p["board"]: "review"},
                            repositories={p["board"]: str(self.root / "review/game")}, origin="desktop", extra=True))
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        (self.root / "review-no-builder").unlink()
        (self.root / "builder-no-review").touch()
        self.project(error="No shared board")
        self.assertEqual(self.api({"host": "Builder", "board": "local"}, "list", kind="project")["count"], 0)

    def test_two_checkouts_on_one_authority(self):
        first = self.project(hosts="Builder")
        subprocess.run(["git", "init", "-q", str(self.root / "builder/another")], check=True)
        other = self.project(hosts="Builder", repository="~/another", title="Second project")
        self.assertNotEqual(first["board"], other["board"])
        for project in (first, other):
            rows = self.api(project["participants"][0], "list", kind="project")["items"]
            self.assertEqual([item["title"] for item in rows], [project["title"]])

    def test_failure_before_create(self):
        self.project(hosts="Missing", error="rex hosts list")
        self.project(hosts="Builder", instance="builder", error="different Rex server")
        (self.root / "review-no-builder").touch()
        (self.root / "builder-no-review").touch()
        self.project(error="No shared board")
        for host in ("desk", "builder", "review"):
            self.assertFalse((self.root / host / "config/rex/task-boards.json").exists())
            self.assertEqual(self.api({"host": host, "board": "local"}, "list", kind="project")["count"], 0)

    def test_conflicting_route_never_repointed(self):
        path = self.root / "desk/config/rex/task-boards.json"
        original = json.dumps({"boards": {"builder": "review"}, "origin": "desk"})
        path.write_text(original)
        self.project(hosts="Builder", error="different Rex server")
        self.assertEqual(path.read_text(), original)


if __name__ == "__main__":
    unittest.main()
