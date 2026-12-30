#!/usr/bin/env python3
"""Cross-host boards end to end on the rig: rigmac routes to the master rigrex.

Both sandboxes run this checkout's Tasks store over the rig's real sshd, each
with its own home, state and clone of one repository (same origin and root
commit at different paths). rigmac names rigrex as its master; rigrex has no
setting, so it serves its own clone's board.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import uuid

# A private rig instance, so this never stops sandboxes other rig users rely on.
os.environ.setdefault("REX_SSH_RIG", os.path.join(os.path.dirname(os.path.realpath(__file__)), "..", "..", "..", ".tmp", "sshrig-master-e2e"))
os.environ.setdefault("REX_SSH_RIG_PORT", "2480")
os.environ.setdefault("REX_SSH_RIG_ORIGIN", "plain")  # block owners read …@rigmac; ssh aliases carry the port
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import ssh_rig  # noqa: E402


def alias(name):
    """The ssh alias of a sandbox on this rig instance (rigrex-2480); others pass through."""
    return ssh_rig.sandbox(name)["alias"] if name in ssh_rig.SANDBOXES else name

ORIGIN = "git@github.com:Example/Shared.git"
STORE = 'cd "$HOME/src/shared" && exec python3 -B "$XDG_CONFIG_HOME/rex/backend" tasks'


class MasterEndToEnd(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.owns_rig = not ssh_rig.pid()  # a parent run (crosshost_qa.py) may share it
        ssh_rig.acquire()
        for name in ("rigrex", "rigmac"):
            ssh_rig.rex_start(name)
        cls.config = os.path.join(ssh_rig.sandbox("rigmac")["home"], ".config/rex/task-boards.json")
        with open(cls.config) as f:
            cls.saved = f.read()
        git = ["git", "-c", "user.name=Test", "-c", "user.email=user@example.invalid", "-c", "commit.gpgsign=false"]
        cls.tmp = tempfile.mkdtemp()
        seed = os.path.join(cls.tmp, "seed")
        subprocess.run([*git, "init", "-q", seed], check=True)
        subprocess.run([*git, "-C", seed, "commit", "--allow-empty", "-qm", "root"], check=True)
        cls.clones = []
        for name in ("rigrex", "rigmac"):
            clone = os.path.join(ssh_rig.sandbox(name)["home"], "src/shared")
            shutil.rmtree(clone, ignore_errors=True)
            subprocess.run([*git, "clone", "-q", seed, clone], check=True)
            subprocess.run(["git", "-C", clone, "remote", "set-url", "origin", ORIGIN], check=True)
            cls.clones.append(clone)
        cls.set_master("rigrex")

    @classmethod
    def tearDownClass(cls):
        with open(cls.config, "w") as f:
            f.write(cls.saved)
        for clone in cls.clones:
            shutil.rmtree(clone, ignore_errors=True)
        registry = os.path.join(ssh_rig.sandbox("rigrex")["home"], ".local/state/rex/tasks/boards.json")
        if os.path.exists(registry):
            os.remove(registry)
        shutil.rmtree(cls.tmp, ignore_errors=True)
        ssh_rig.rex_stop(quiet=True)
        ssh_rig.release()
        if cls.owns_rig:
            ssh_rig.stop(quiet=True)

    @classmethod
    def set_master(cls, master):
        data = json.loads(cls.saved)
        data["master"] = alias(master)
        with open(cls.config, "w") as f:
            json.dump(data, f)

    def store(self, host, request, block, viewer=False, check=True):
        command = STORE + f" {block} Agent" + (" --viewer" if viewer else "")
        run = subprocess.run(["ssh", "-F", ssh_rig.CONFIG, alias(host), command], input=json.dumps(request),
                             capture_output=True, text=True, timeout=60)
        if check:
            self.assertEqual(run.returncode, 0, run.stderr)
            return json.loads(run.stdout)
        return run

    def test_decide_from_client_for_authority_lead(self):
        lead, viewer = f"block:{uuid.uuid4()}", f"block:{uuid.uuid4()}"
        project = self.store("rigrex", dict(op="create", kind="project", title="Question"), lead)["id"]
        self.store("rigrex", dict(op="team", project=project, wip=1), lead)
        lane = self.store("rigrex", dict(op="create", kind="lane", parent=project, title="Work"), lead)["id"]
        task = self.store("rigrex", dict(op="create", kind="task", parent=lane, title="Scope",
                                         status="needs decision", questions=[{"type": "single", "prompt": "Include migration?",
                                                                              "options": ["Yes", "Defer"]}]), lead)
        question = self.store("rigmac", dict(op="screen", tab="decisions", id=project), viewer, viewer=True)["items"][0]
        self.assertEqual(question["id"], task["id"])
        decision = dict(op="decide", id=task["id"], version=question["version"],
                        recipient_version=question["recipient_version"], answers=[{"choices": ["Defer"]}])
        denied = self.store("rigmac", dict(decision, _viewer_action=True), viewer, check=False)
        self.assertNotEqual(denied.returncode, 0)
        self.assertIn("interactive board", denied.stderr)
        result = self.store("rigmac", decision, viewer, viewer=True)
        self.assertEqual(result["status"], "in progress")
        self.assertEqual(result["owner_block"], question["coordinator"]["block_id"])
        local = self.store("rigrex", dict(op="get", id=task["id"]), lead)
        self.assertEqual(local["owner_block"], lead)
        self.assertEqual(local["block_id"], viewer + "@rigmac")
        note = self.store("rigrex", dict(op="list", kind="comment", parent=task["id"]), lead)["items"][0]
        self.assertEqual(note["decision_answers"][0]["choices"], ["Defer"])
        self.store("rigrex", dict(op="cancel", id=task["id"]), lead)
        self.store("rigrex", dict(op="uncoordinate", id=project), lead)

    def test_one_board_across_hosts(self):
        mac, rex = f"block:{uuid.uuid4()}", f"block:{uuid.uuid4()}"
        title = f"E2E {uuid.uuid4().hex[:8]}"
        project = self.store("rigmac", {"op": "create", "kind": "project", "title": title}, mac)["id"]
        self.assertFalse(os.path.exists(os.path.join(self.clones[1], ".tasks")), "rigmac keeps no local board")
        seen = self.store("rigrex", {"op": "list", "kind": "project"}, rex)["items"]
        self.assertIn(title, [p["title"] for p in seen], "the master's clone serves the board rigmac wrote to")
        lane = self.store("rigrex", {"op": "create", "kind": "lane", "parent": project, "title": "Work"}, rex)["id"]
        self.store("rigrex", {"op": "create", "kind": "task", "parent": lane, "title": "Claim me", "status": "todo"}, rex)
        self.assertTrue(self.store("rigmac", {"op": "claim", "project": project}, mac)["claimed"])
        self.assertFalse(self.store("rigrex", {"op": "claim", "project": project}, rex)["claimed"],
                         "a claim on the client blocks the same claim on the master")
        task = self.store("rigrex", {"op": "list", "kind": "task", "project": project}, rex)["items"][0]
        self.assertEqual(task["owner_block"], mac + "@rigmac")
        route = self.store("rigmac", {"op": "screen", "tab": "tree"}, mac, viewer=True)["route"]
        self.assertIn(route["master"], ("rigrex", alias("rigrex")))

        # Master unreachable: rigmac reads its clone's copy read-only and refuses writes.
        self.set_master("rigdown")
        try:
            screen = self.store("rigmac", {"op": "screen", "tab": "tree"}, mac, viewer=True)
            self.assertTrue(screen["read_only"] and screen["route"]["read_only"])
            failed = self.store("rigmac", {"op": "create", "kind": "project", "title": "Lost"}, mac, check=False)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("unreachable; nothing was changed", failed.stderr)
        finally:
            self.set_master("rigrex")


if __name__ == "__main__":
    unittest.main()
