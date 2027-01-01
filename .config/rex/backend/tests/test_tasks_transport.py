"""A write to the Tasks master is sent once, unless it surely never arrived.

A fake ssh stands for the hosts. It runs this backend with a home of its own
and then ends the way the test asks. Run with
python3 -B -m unittest discover -s backend/tests from .config/rex.
"""
import importlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))
answer = importlib.import_module("rexbackend.tasks").answer
discovery, engine, transport, values = (
    importlib.import_module("rexbackend.tasks." + name)
    for name in ("discovery", "engine", "transport", "values"))
Failure = values.Failure

BLOCK = "block:12345678-1234-1234-1234-123456789abc"
REFUSED = "ssh: connect to host hub port 22: Connection refused"
DENIED = "me@hub: Permission denied (publickey,password)."
CREATE = {"op": "create", "kind": "project", "title": "Once"}
LIST = {"op": "list", "kind": "project"}

# plan.json holds one step per call, by host. "own" goes to ssh's own log,
# "far" to stderr like all that the other computer prints.
SSH = '''#!/usr/bin/env python3
import json, os, subprocess, sys, time
root = os.environ["FAKE"]
args = sys.argv[1:]
log = args[args.index("-E") + 1] if "-E" in args else None
host = args[args.index("--") + 1]
install = args[-1].endswith("--install")
with open(root + "/calls", "a") as calls:
    calls.write(json.dumps([host, "install" if install else "run"]) + "\\n")
with open(root + "/plan.json") as handle:
    plan = json.load(handle)
steps = plan.get(host) or [{}]
step = steps.pop(0) if len(steps) > 1 else steps[0]
with open(root + "/plan.json", "w") as handle:
    json.dump(plan, handle)
data, out = sys.stdin.buffer.read(), b""
if step.get("apply", "code" not in step):
    home = root + "/" + host
    env = dict(os.environ, HOME=home, XDG_STATE_HOME=home + "/state", XDG_DATA_HOME=home + "/data")
    env.pop("REX_TASKS_MASTER", None)
    out = subprocess.run([sys.executable, "-B", os.environ["BACKEND"], "tasks", "--stdio"], input=data,
                         stdout=subprocess.PIPE, env=env).stdout
out = out[:step["keep"]] if "keep" in step else out
sys.stdout.buffer.write(step["out"].encode() if "out" in step else out)
sys.stdout.flush()
sys.stderr.write(step.get("far", ""))
if log and step.get("own"):
    with open(log, "a") as handle:
        handle.write(step["own"] + "\\n")
time.sleep(step.get("sleep", 0))
sys.exit(step.get("code", 0))
'''


class ConfigFileTests(unittest.TestCase):
    """The tasks section of config.yaml: origin, master and what is wrong with them."""

    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.file = Path(tmp.name) / "config.yaml"
        env = patch.dict(os.environ, {"DOTFILES_CONFIG": str(self.file), "HOME": tmp.name})
        env.start()
        self.addCleanup(env.stop)
        os.environ.pop("REX_TASKS_MASTER", None)

    def test_origin_is_the_setting_else_the_short_hostname(self):
        self.assertEqual(transport.settings()["origin"], transport.hostname().lower())
        self.assertEqual(transport.settings("given")["origin"], "given")
        self.file.write_text("tasks:\n  origin: worker\n  ssh_config: ~/.ssh/config\n")
        self.assertEqual(transport.settings("given"), {"origin": "worker", "ssh_config": "~/.ssh/config"})
        self.file.write_text("tasks:\n  master: hub\n")
        self.assertEqual(transport.settings()["origin"], transport.hostname().lower())

    def test_bad_settings_are_refused(self):
        for text in ("tasks: [\n", "tasks: nonsense\n", "tasks:\n  origin: not valid!\n",
                     "tasks:\n  ssh_config: relative/path\n"):
            self.file.write_text(text)
            with self.subTest(text=text), self.assertRaises(values.Failure):
                transport.settings()

    def test_the_environment_beats_the_configured_master(self):
        self.file.write_text("tasks:\n  master: hub\n")
        self.assertEqual({k: v for k, v in transport.master().items() if k != "config"},
                         {"dest": "hub", "label": "hub", "via": "config"})
        with patch.dict(os.environ, REX_TASKS_MASTER="other"):
            self.assertEqual(transport.master(), {"dest": "other", "label": "other", "via": "env"})
        self.file.write_text("tasks:\n  master: not valid!\n")
        with self.assertRaises(values.Failure):
            transport.master()


class MasterWriteTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.checkout = self.root / "home/src/game"
        git = ["git", "-c", "user.name=Test", "-c", "user.email=user@example.invalid", "-c", "commit.gpgsign=false"]
        subprocess.run([*git, "init", "-q", str(self.checkout)], check=True)
        subprocess.run([*git, "-C", str(self.checkout), "commit", "--allow-empty", "-qm", "root"], check=True)
        subprocess.run([*git, "-C", str(self.checkout), "remote", "add", "origin", "git@example.invalid:org/game.git"],
                       check=True)
        (self.root / "config.yaml").write_text("tasks:\n  origin: worker\n")
        for host in ("hub", "hub2"):
            (self.root / host).mkdir()
        (self.root / "bin").mkdir()
        (self.root / "bin/ssh").write_text(SSH)
        (self.root / "bin/ssh").chmod(0o700)
        env = patch.dict(os.environ, {
            "HOME": str(self.root / "home"), "DOTFILES_CONFIG": str(self.root / "config.yaml"),
            "XDG_STATE_HOME": str(self.root / "worker/state"), "XDG_DATA_HOME": str(self.root / "worker/data"),
            "FAKE": str(self.root), "BACKEND": str(BACKEND),
            "PATH": str(self.root / "bin") + os.pathsep + os.environ["PATH"]})
        env.start()
        self.addCleanup(env.stop)
        os.environ.pop("REX_TASKS_MASTER", None)
        self.again, self.probes = None, 0

    def plan(self, **steps):
        (self.root / "plan.json").write_text(json.dumps(steps))
        (self.root / "calls").write_text("")

    def ask(self, request, viewer=False):
        def reprobe():
            self.probes += 1
            return self.again

        self.probes = 0
        with patch.object(transport, "master", lambda: {"dest": "hub", "label": "hub", "via": "hosts"}), \
                patch.object(discovery, "reprobe", reprobe):
            return answer("local", BLOCK, "Writer", dict(request, repository=str(self.checkout)), viewer, "")

    def refused(self, request=CREATE):
        with self.assertRaises(Failure) as caught:
            self.ask(request)
        return str(caught.exception)

    def calls(self):
        return [json.loads(line) for line in (self.root / "calls").read_text().splitlines()]

    def titles(self, host):
        """The titles on the board of a host, read without ssh."""
        found = []
        for path in (self.root / host).glob("data/rex/tasks/boards/*/.tasks/*/project.json"):
            found.append(json.loads(path.read_text())["title"])
        return found

    def places(self):
        return [None, {"dest": "hub", "label": "hub", "via": "hosts"},
                {"dest": "hub2", "label": "hub2", "via": "hosts"},
                {"dest": "self", "label": "this host", "via": "marker"}]

    def assert_unconfirmed(self, text):
        # The words that store.unconfirmed knows, in front of any reason.
        self.assertTrue(text.startswith("The board on hub did not confirm the change. "
                                        "Check the board before you repeat a change. "), text)
        self.assertNotIn("othing was changed", text)

    def test_a_write_whose_reply_is_lost_is_never_sent_again(self):
        ends = {
            "without a word": {"apply": True, "keep": 0, "code": 255},
            "reset": {"apply": True, "keep": 0, "code": 255, "own": "Connection reset by 10.0.0.1 port 22"},
            "closed": {"apply": True, "keep": 0, "code": 255, "own": "Connection to hub closed by remote host."},
            "half a reply": {"apply": True, "keep": 20, "code": 255, "own": REFUSED},
            "an empty reply": {"apply": True, "keep": 0},
            "another program's reply": {"apply": True, "out": '{"hello": 1}'},
            "another protocol": {"apply": True, "out": '{"protocol": 2, "result": {}}'},
            "no result": {"apply": True, "out": '{"protocol": 3}'},
            "killed over there": {"apply": True, "keep": 0, "code": 137},
            "a traceback": {"apply": True, "keep": 0, "code": 1, "far": "Traceback (most recent call last):"},
            "ssh's words from over there": {"apply": True, "keep": 0, "code": 255, "far": REFUSED + "\n"},
            "a refusal from over there": {"apply": True, "keep": 0, "code": 255, "far": DENIED + "\n"},
            "a shared connection": {"apply": True, "keep": 0, "code": 255,
                                    "own": "mux_client_request_session: read from master failed\n" + REFUSED},
            "exit 127": {"apply": True, "keep": 0, "code": 127},
            "exit 127 and the shell's words": {"apply": True, "keep": 0, "code": 127,
                                               "far": "sh: 1: exec: python3: not found\n"},
            "exit 127 and half a reply": {"apply": True, "keep": 20, "code": 127, "far": transport.NO_PYTHON + "\n"},
            "exit 75": {"apply": True, "keep": 0, "code": 75},
            "exit 75 and half a reply": {"apply": True, "keep": 20, "code": 75, "far": "rex-backend-missing\n"},
            "exit 75 and the marker in a sentence": {"apply": True, "keep": 0, "code": 75,
                                                     "far": "note: rex-backend-missing was seen\n"},
            "exit 75 and words after the marker": {"apply": True, "keep": 0, "code": 75,
                                                   "far": "rex-backend-missing\nTraceback\n"},
            "the marker with another exit": {"apply": True, "keep": 0, "code": 1, "far": "rex-backend-missing\n"},
            "only a disconnect": {"apply": True, "keep": 0, "code": 255, "own": "Disconnected from 10.0.0.1 port 22"},
        }
        for number, (name, end) in enumerate(ends.items()):
            for self.again in self.places() if number < 2 else self.places()[3:]:
                with self.subTest(name, again=self.again):
                    title = "%s %s" % (name, (self.again or {}).get("dest"))
                    self.plan(hub=[end])
                    self.assert_unconfirmed(self.refused(dict(CREATE, title=title)))
                    self.assertEqual(self.calls(), [["hub", "run"]])
                    self.assertEqual(self.probes, 0)
                    self.assertEqual(self.titles("hub").count(title), 1)
                    self.assertEqual(self.titles("hub2"), [])
                    self.assertFalse((self.checkout / ".tasks").exists())

    def test_the_largest_image_goes_to_the_master_and_back_in_one_request_each_way(self):
        import base64
        self.plan(hub=[{"apply": True}])
        project = self.ask(CREATE)["id"]
        lane = self.ask({"op": "create", "kind": "lane", "title": "Ui", "parent": project})["id"]
        task = self.ask({"op": "create", "kind": "task", "title": "Fix", "parent": lane})["id"]
        data = b"\x89PNG\r\n\x1a\n" + os.urandom(20 * 2 ** 20 - 8)
        request = {"op": "attach_image", "id": task, "name": "big.png", "data": base64.b64encode(data).decode()}
        self.assertGreater(len(request["data"]), 27_900_000)
        self.assertGreater(transport.ssh_timeout(request), 60)
        row = self.ask(request)
        self.assertEqual(row["attachment"]["size"], len(data))
        shown = self.ask({"op": "artifacts", "id": task})["items"][0]
        self.assertEqual(shown["attachment"], {key: row["attachment"][key] for key in ("name", "size", "mime")})
        calls = len(self.calls())
        back = self.ask({"op": "attachment", "artifact": row["id"]})
        self.assertEqual(base64.b64decode(back["data"]), data)
        self.assertEqual(len(self.calls()), calls + 1)
        self.assertGreater(transport.ssh_timeout({"op": "attachment", "artifact": 1}), 60)
        self.assertEqual(transport.ssh_timeout(LIST), 12)
        self.assertEqual(self.refused({"op": "attach_image", "id": task, "name": "x.png", "data": "aGVsbG8="}),
                         "Not an image. The board accepts PNG, JPEG, GIF, WebP, BMP, TIFF and HEIC")

    def test_a_write_that_ran_out_of_time_is_never_sent_again(self):
        self.again = self.places()[3]
        self.plan(hub=[{"apply": True, "keep": 0, "sleep": 20}])
        with patch.object(transport, "ssh_timeout", lambda request: 3):
            text = self.refused()
        self.assert_unconfirmed(text)
        self.assertIn("Timed out", text)
        self.assertEqual((self.titles("hub"), self.probes, len(self.calls())), (["Once"], 0, 1))

    def test_a_whole_reply_counts_however_the_connection_ended(self):
        for end in ({"apply": True, "code": 255}, {"apply": True, "code": 255, "own": REFUSED},
                    {"apply": True, "code": 75, "far": "rex-backend-missing\n"}):
            self.plan(hub=[end])
            self.assertEqual(self.ask(CREATE)["title"], "Once")
            self.assertEqual((self.probes, len(self.calls())), (0, 1))
        self.plan(hub=[{"apply": True, "code": 255}])
        self.assertNotIn("Check the board", self.refused({"op": "update", "id": 999, "title": "None"}))

    def test_a_write_that_never_arrived_goes_where_the_master_is_now(self):
        ends = [{"code": 255, "own": REFUSED}, {"code": 255, "own": DENIED},
                {"code": 127, "far": transport.NO_PYTHON + "\nsh: 1: exec: python3: not found\n"},
                {"code": 255, "own": "ssh: Could not resolve hostname hub: Name or service not known"},
                {"code": 255, "own": "No ED25519 host key is known for hub and you have requested strict checking.\n"
                                     "Host key verification failed."},
                {"code": 255, "own": "Received disconnect from 10.0.0.1 port 22:2: Too many authentication failures\n"
                                     "Disconnected from 10.0.0.1 port 22"},
                {"code": 255, "own": REFUSED, "far": "Welcome to hub\n"}]
        for number, end in enumerate(ends):
            with self.subTest(end):
                title = "Moved %d" % number
                self.again = self.places()[2]
                self.plan(hub=[end])
                self.assertEqual(self.ask(dict(CREATE, title=title))["title"], title)
                self.assertEqual(self.calls(), [["hub", "run"], ["hub2", "run"]])
                self.assertEqual((self.probes, self.titles("hub"), self.titles("hub2").count(title)), (1, [], 1))
                self.again = None
                self.plan(hub=[end])
                self.assertTrue(self.refused().startswith("Board on hub is unreachable; nothing was changed. "))
                self.assertEqual(self.calls(), [["hub", "run"]])
        self.assertFalse((self.checkout / ".tasks").exists())
        self.again = self.places()[3]
        self.plan(hub=[ends[0]])
        self.assertEqual(self.ask(CREATE)["title"], "Once")
        self.assertEqual(len(list((self.checkout / ".tasks").glob("*/project.json"))), 1)

    def test_a_second_send_can_be_the_uncertain_one(self):
        self.again = self.places()[2]
        self.plan(hub=[{"code": 255, "own": REFUSED}], hub2=[{"apply": True, "keep": 0, "code": 255}])
        text = self.refused()
        self.assertTrue(text.startswith("The board on hub2 did not confirm the change. "), text)
        self.assertEqual((self.calls(), self.titles("hub2")), ([["hub", "run"], ["hub2", "run"]], ["Once"]))
        self.assertFalse((self.checkout / ".tasks").exists())

    def test_the_first_contact_installs_the_backend_and_writes_once(self):
        missing = {"code": 75, "far": "A banner\nrex-backend-missing\n"}
        self.plan(hub=[missing, {"code": 0}, {}])
        self.assertEqual(self.ask(CREATE)["title"], "Once")
        self.assertEqual((self.calls(), self.titles("hub")),
                         ([["hub", "run"], ["hub", "install"], ["hub", "run"]], ["Once"]))
        # The request never ran when the install broke off or did not help.
        for steps in ([missing, {"code": 255}], [missing, {"code": 1, "far": "No space left"}],
                      [missing, {"code": 0}, missing]):
            self.plan(hub=steps)
            self.assertIn("unreachable; nothing was changed", self.refused())
            self.assertEqual((self.probes, self.titles("hub")), (1, ["Once"]))
        self.plan(hub=[missing, {"code": 0}, {"apply": True, "keep": 0, "code": 255}])
        self.assert_unconfirmed(self.refused())

    def test_a_read_is_tried_again_and_then_comes_from_the_copy(self):
        self.plan(hub2=[{}])
        self.again = {"dest": "hub2", "label": "hub2"}
        for end in ({"code": 255}, {"code": 255, "own": REFUSED}, {"apply": True, "keep": 20}):
            self.plan(hub=[end])
            self.assertEqual(self.ask(LIST)["items"], [])
            self.assertEqual((self.probes, self.calls()), (1, [["hub", "run"], ["hub2", "run"]]))
        self.again = None
        self.plan(hub=[{"code": 255}])
        self.assertTrue(self.ask({"op": "screen", "tab": "tree"}, viewer=True)["read_only"])
        self.assertEqual(self.calls(), [["hub", "run"]])

    def test_every_kind_of_write_follows_the_rule(self):
        self.assertGreater(len(engine.WRITES), 20)
        ident = {"key": "repo", "path": str(self.checkout)}
        found = {"dest": "hub", "label": "hub", "config": {}}
        for op in sorted(engine.WRITES):
            lost = ((False, 255, b"", b""), False)
            with self.subTest(op), patch.object(transport, "remote_backend", lambda *_: lost):
                with self.assertRaisesRegex(Failure, "Check the board before you repeat a change"):
                    transport.forward_master(found, ident, BLOCK, "Writer", {"op": op}, False, "")
                lost = ((False, 255, b"", b"refused"), True)
                self.assertEqual(transport.forward_master(found, ident, BLOCK, "Writer", {"op": op}, False, ""),
                                 (None, "refused"))

    def test_an_explicit_retry_of_a_comment_with_its_request_id_makes_one(self):
        self.plan(hub=[{}])
        project = self.ask(CREATE)["id"]
        lane = self.ask({"op": "create", "kind": "lane", "parent": project, "title": "Lane"})["id"]
        task = self.ask({"op": "create", "kind": "task", "parent": lane, "title": "Task"})["id"]
        note = {"op": "create", "kind": "comment", "parent": task, "description": "Once",
                "request_id": "0194-request-of-one-editor"}
        self.plan(hub=[{"apply": True, "keep": 0, "code": 255}, {}])
        self.assert_unconfirmed(self.refused(note))
        self.assertEqual(self.ask(note)["parent"], task)
        self.assertEqual(len(self.ask({"op": "list", "kind": "comment", "parent": task})["items"]), 1)

    def test_a_computer_without_ssh_or_python_says_so(self):
        self.plan(hub=[{}])
        with patch.object(transport.shutil, "which", lambda name: None):
            self.assertIn("unreachable; nothing was changed. ssh is not installed here", self.refused())
        self.assertEqual(self.calls(), [])
        # The real command in a shell that finds no python3, and in one that does.
        shell = shutil.which("sh")
        command = transport.backend_command(["tasks", "--stdio"]).replace(transport.REMOTE_ENV, "")
        run = subprocess.run([shell, "-c", command], capture_output=True, env={"PATH": str(self.root / "nowhere")})
        self.assertEqual(transport.fate(run.returncode, run.stdout, b"", run.stderr), transport.UNSENT)
        run = subprocess.run([shell, "-c", command], capture_output=True)
        self.assertEqual(transport.fate(run.returncode, run.stdout, b"", run.stderr), transport.MISSING)

    def test_the_log_has_every_error_whatever_the_config_says(self):
        self.assertIn("LogLevel=ERROR", transport.ssh_argv("hub", "true", None, "/log"))
        self.assertNotIn("LogLevel=ERROR", transport.ssh_argv("hub", "true"))
        ssh = shutil.which("ssh", path=os.defpath)
        if not ssh:
            self.skipTest("ssh is not installed")
        for level in ("QUIET", "FATAL", "DEBUG3"):
            config = self.root / "ssh_config"
            config.write_text("Host *\n  LogLevel %s\n" % level)
            argv = transport.ssh_argv("hub", "true", {"ssh_config": str(config)}, str(self.root / "log"))
            # -G prints the settings that ssh would use and connects nowhere.
            shown = subprocess.run([ssh, "-G"] + argv[1:], capture_output=True, text=True, check=True).stdout
            self.assertIn("loglevel ERROR", shown.splitlines(), level)

    def test_no_log_of_its_own_leaves_it_open(self):
        self.plan(hub=[{"code": 255, "own": REFUSED}])
        with patch.object(transport.tempfile, "mkdtemp", side_effect=OSError("No space left")):
            self.assert_unconfirmed(self.refused())

    def test_the_log_folder_goes_away(self):
        made = []
        real = transport.tempfile.mkdtemp

        def mkdtemp(**options):
            made.append(real(dir=str(self.root), **options))
            return made[-1]

        self.plan(hub=[{}])
        with patch.object(transport.tempfile, "mkdtemp", mkdtemp):
            self.ask(LIST)
        self.assertEqual([len(made), Path(made[0]).exists()], [1, False])


if __name__ == "__main__":
    unittest.main()
