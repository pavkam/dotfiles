"""Starting Mesh at login. The files are checked as text and applied through fake launchctl, systemctl and loginctl,
so nothing touches this computer's services. The login entry runs for real, with a fake rex and a private home."""
import contextlib
import importlib
import io
import json
import os
import plistlib
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))
autostart = importlib.import_module("rexbackend.mesh.autostart")
cli = importlib.import_module("rexbackend.mesh.cli")
human = importlib.import_module("rexbackend.mesh.human")
MeshError = importlib.import_module("rexbackend.mesh").MeshError
Result = autostart.Result

COMMAND = ["/usr/bin/python3", "/opt/dot files/backend", "mesh", "daemon", "--login"]
PATH = "/home/me/.local/bin:/usr/bin:/bin"


class FakeSystemd:
    """systemctl --user and loginctl for one user. It knows only what the tests asked it to do."""

    def __init__(self, home, reachable=True, owner=None):
        self.home, self.reachable, self.owner = home, reachable, owner or str(home)
        self.enabled = self.active = self.linger = False
        self.calls = []

    def __call__(self, argv):
        self.calls.append(list(argv))
        program, rest = argv[0], argv[1:]
        if program == "loginctl":
            if rest[0] == "show-user":
                return Result(0, "Linger=" + ("yes" if self.linger else "no") + "\n", "")
            self.linger = rest[0] == "enable-linger"
            return Result(0, "", "")
        assert program == "systemctl" and rest[0] == "--user", argv
        verb = rest[1:]
        if not self.reachable:
            return Result(1, "", "Failed to connect to bus: No medium found")
        if verb == ["show-environment"]:
            return Result(0, f"LANG=C\nHOME={self.owner}\n", "")
        if verb == ["daemon-reload"]:
            return Result(0, "", "")
        if verb == ["enable", "--now", "mesh.service"]:
            if not (self.home / ".config/systemd/user/mesh.service").is_file():
                return Result(1, "", "Failed to enable unit: Unit file mesh.service does not exist.")
            self.enabled = self.active = True
            return Result(0, "", "")
        if verb == ["disable", "--now", "mesh.service"]:
            self.enabled = self.active = False
            return Result(0, "", "")
        if verb == ["is-enabled", "mesh.service"]:
            return Result(0 if self.enabled else 1, "enabled\n" if self.enabled else "disabled\n", "")
        if verb == ["is-active", "mesh.service"]:
            return Result(0 if self.active else 3, "active\n" if self.active else "inactive\n", "")
        raise AssertionError(argv)

    def verbs(self):
        return [" ".join(call[2:]) if call[0] == "systemctl" else " ".join(call) for call in self.calls]


class FakeLaunchd:
    def __init__(self, home, uid=501, session=True, bootstrap=True):
        self.home, self.uid, self.session, self.bootstrap = home, uid, session, bootstrap
        self.loaded = self.running = False
        self.calls = []

    def __call__(self, argv):
        self.calls.append(list(argv))
        assert argv[0] == "launchctl", argv
        verb, rest = argv[1], argv[2:]
        domain, target = f"gui/{self.uid}", f"gui/{self.uid}/org.dotfiles.mesh"
        plist = str(self.home / "Library/LaunchAgents/org.dotfiles.mesh.plist")
        if verb == "print" and rest == [domain]:
            return Result(0 if self.session else 113, "", "")
        if verb == "print" and rest == [target]:
            return Result(0, "state = running\n" if self.running else "state = waiting\n", "") if self.loaded \
                else Result(113, "", "Could not find service")
        if verb == "bootstrap" and rest == [domain, plist]:
            assert Path(plist).is_file()
            if not self.bootstrap:
                return Result(5, "", "Bootstrap failed: 5: Input/output error")
            self.loaded = True
            return Result(0, "", "")
        if verb == "load" and rest == [plist]:
            self.loaded = True
            return Result(0, "", "")
        if verb == "bootout" and rest == [target]:
            self.loaded = self.running = False
            return Result(0, "", "")
        if verb == "unload" and rest == [plist]:
            self.loaded = self.running = False
            return Result(0, "", "")
        raise AssertionError(argv)

    def verbs(self):
        return [" ".join(call[1:]).replace(str(self.home), "~") for call in self.calls]


class Files(unittest.TestCase):
    def test_the_plist_says_what_launchd_should_do(self):
        data = plistlib.loads(autostart.plist_bytes(COMMAND, PATH, "/state/mesh"))
        self.assertEqual(data, {
            "Label": "org.dotfiles.mesh", "ProgramArguments": COMMAND, "RunAtLoad": True,
            "KeepAlive": {"SuccessfulExit": False}, "ThrottleInterval": 30, "ProcessType": "Background",
            "AbandonProcessGroup": True, "EnvironmentVariables": {"PATH": PATH},
            "StandardOutPath": "/state/mesh/login.log", "StandardErrorPath": "/state/mesh/login.log"})

    def test_the_unit_is_exactly_this(self):
        self.assertEqual(autostart.unit_text(COMMAND, PATH).decode(), """[Unit]
Description=Mesh: messages and interfaces between agents and computers

[Service]
Type=simple
ExecStart=/usr/bin/python3 "/opt/dot files/backend" mesh daemon --login
Environment=PATH=/home/me/.local/bin:/usr/bin:/bin
Restart=on-failure
RestartSec=30
KillMode=process

[Install]
WantedBy=default.target
""")

    def test_systemd_never_expands_a_path(self):
        unit = autostart.unit_text(["/bin/py", "/a b/100%/$HOME/\"q\"", "daemon"], "/x y:/100%").decode()
        self.assertIn('ExecStart=/bin/py "/a b/100%%/$$HOME/\\"q\\"" daemon\n', unit)
        self.assertIn('Environment="PATH=/x y:/100%%"\n', unit)
        with self.assertRaises(MeshError):
            autostart.unit_text(["/bin/py", "a\nExecStartPost=/bin/evil"], PATH)

    def test_a_file_is_replaced_in_one_step_and_a_link_is_not_followed(self):
        with tempfile.TemporaryDirectory() as root:
            root = Path(root)
            target, path = root / "elsewhere", root / "in/deeper/file"
            target.write_text("keep")
            self.assertTrue(autostart.write(path, b"one"))
            self.assertEqual((path.read_bytes(), path.stat().st_mode & 0o777), (b"one", 0o644))
            self.assertFalse(autostart.write(path, b"one"))
            path.unlink()
            path.symlink_to(target)
            self.assertTrue(autostart.write(path, b"two"))
            self.assertEqual((target.read_text(), path.read_bytes(), path.is_symlink()), ("keep", b"two", False))
            self.assertEqual(sorted(p.name for p in path.parent.iterdir()), ["file"])


class Systemd(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve()
        self.manager = FakeSystemd(self.home)
        self.item = autostart.Systemd(home=self.home, run=self.manager, command=COMMAND, path_env=PATH)
        self.unit = self.home / ".config/systemd/user/mesh.service"

    def test_on_writes_the_unit_and_enables_it(self):
        self.assertEqual(self.item.status()["state"], "disabled")
        done = autostart.run("on", item=self.item)
        self.assertEqual(self.unit.read_bytes(), autostart.unit_text(COMMAND, PATH))
        self.assertIn("daemon-reload", self.manager.verbs())
        self.assertLess(self.manager.verbs().index("daemon-reload"), self.manager.verbs().index("enable --now mesh.service"))
        self.assertEqual((done["state"], done["changed"], done["installed"], done["enabled"], done["running"]),
                         ("enabled", True, True, True, True))
        self.assertEqual(done["file"], "~/.config/systemd/user/mesh.service")
        self.assertEqual(done["did"], ["wrote ~/.config/systemd/user/mesh.service", "enabled mesh.service"])
        self.assertTrue(done["current"])

    def test_on_twice_changes_nothing(self):
        autostart.run("on", item=self.item)
        before = len(self.manager.calls)
        again = autostart.run("on", item=self.item)
        self.assertEqual((again["changed"], again["did"], again["summary"]), (False, [], "Mesh already starts at login."))
        names = self.manager.verbs()[before:]
        for verb in ("daemon-reload", "enable --now mesh.service", "disable --now mesh.service"):
            self.assertNotIn(verb, names)

    def test_a_running_unit_is_never_stopped_or_restarted_by_on(self):
        autostart.run("on", item=self.item)
        self.unit.write_text("[Service]\nOld=1\n")
        done = autostart.run("on", item=self.item)
        self.assertTrue(done["changed"])
        self.assertTrue(self.manager.active)
        everything = " ".join(self.manager.verbs())
        self.assertNotIn("restart", everything)
        self.assertNotIn("stop", everything)
        self.assertNotIn("disable", everything)
        self.assertEqual(done["did"][-1], "a running unit picks it up at the next start")

    def test_an_enabled_unit_that_is_not_running_is_left_alone(self):
        # The login entry exits at once when a daemon runs that nobody supervises.
        autostart.run("on", item=self.item)
        self.manager.active = False
        done = autostart.run("on", item=self.item)
        self.assertEqual((done["changed"], done["state"], done["running"]), (False, "enabled", False))

    def test_off_disables_and_removes_and_is_repeatable(self):
        autostart.run("on", item=self.item)
        done = autostart.run("off", item=self.item)
        self.assertFalse(self.unit.exists())
        self.assertEqual((done["state"], done["changed"], self.manager.enabled, self.manager.active),
                         ("disabled", True, False, False))
        verbs = self.manager.verbs()
        self.assertLess(verbs.index("disable --now mesh.service"), len(verbs) - 1 - verbs[::-1].index("daemon-reload"))
        before = len(self.manager.calls)
        again = autostart.run("off", item=self.item)
        self.assertEqual((again["changed"], again["summary"]), (False, "Mesh did not start at login."))
        self.assertNotIn("disable --now mesh.service", self.manager.verbs()[before:])

    def test_linger_is_on_request_only(self):
        autostart.run("on", item=self.item)
        self.assertFalse(self.manager.linger)
        self.assertFalse(autostart.run("status", item=self.item)["linger"])
        done = autostart.run("on", linger=True, item=self.item)
        self.assertEqual((self.manager.linger, done["linger"], done["did"]), (True, True, ["enabled lingering, so it starts at boot"]))
        self.assertFalse(autostart.run("on", linger=True, item=self.item)["changed"])
        done = autostart.run("off", linger=True, item=self.item)
        self.assertEqual((self.manager.linger, done["did"][-1]), (False, "disabled lingering"))

    def test_no_user_session_is_unsupported_and_nothing_is_written(self):
        item = autostart.Systemd(home=self.home, run=FakeSystemd(self.home, reachable=False), command=COMMAND, path_env=PATH)
        status = autostart.run("status", item=item)
        self.assertEqual((status["supported"], status["state"]), (False, "unsupported"))
        self.assertIn("no user session", status["reason"])
        with self.assertRaisesRegex(MeshError, "cannot start at login here"):
            autostart.run("on", item=item)
        self.assertFalse(self.unit.exists())
        self.assertEqual(autostart.run("off", item=item)["changed"], False)

    def test_a_session_of_another_home_is_never_touched(self):
        # This is what a test or a script with a borrowed HOME would meet on a real computer.
        manager = FakeSystemd(self.home, owner="/home/somebody-else")
        item = autostart.Systemd(home=self.home, run=manager, command=COMMAND, path_env=PATH)
        self.assertEqual(autostart.run("status", item=item)["state"], "unsupported")
        with self.assertRaisesRegex(MeshError, "another home"):
            autostart.run("on", item=item)
        self.unit.parent.mkdir(parents=True)
        self.unit.write_text("x")
        with self.assertRaises(MeshError):
            autostart.run("off", item=item)
        self.assertTrue(self.unit.exists())
        self.assertFalse([v for v in manager.verbs() if v not in ("show-environment",)])

    def test_a_failed_command_is_an_error_with_its_message(self):
        class Broken(FakeSystemd):
            def __call__(self, argv):
                if argv[-2:] == ["--now", "mesh.service"]:
                    return Result(1, "", "Failed to enable unit: Access denied\n")
                return super().__call__(argv)
        item = autostart.Systemd(home=self.home, run=Broken(self.home), command=COMMAND, path_env=PATH)
        with self.assertRaisesRegex(MeshError, "Access denied"):
            autostart.run("on", item=item)

    def test_a_unit_that_is_stale_is_reported(self):
        autostart.run("on", item=self.item)
        self.assertTrue(autostart.run("status", item=self.item)["current"])
        self.unit.write_text("old")
        self.assertFalse(autostart.run("status", item=self.item)["current"])


class Launchd(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve()
        self.manager = FakeLaunchd(self.home)
        self.item = self.make(self.manager)
        self.plist = self.home / "Library/LaunchAgents/org.dotfiles.mesh.plist"

    def make(self, manager, account=None):
        return autostart.Launchd(home=self.home, run=manager, command=COMMAND, path_env=PATH, logs=self.home / "state",
                                 uid=501, account=account or self.home)

    def test_on_writes_the_plist_and_loads_it(self):
        self.assertEqual(self.item.status()["state"], "disabled")
        done = autostart.run("on", item=self.item)
        self.assertEqual(self.plist.read_bytes(), autostart.plist_bytes(COMMAND, PATH, self.home / "state"))
        self.assertEqual(self.plist.stat().st_mode & 0o777, 0o644)
        self.assertIn("bootstrap gui/501 ~/Library/LaunchAgents/org.dotfiles.mesh.plist", self.manager.verbs())
        self.assertEqual((done["state"], done["changed"], done["platform"]), ("enabled", True, "macos"))
        self.assertEqual(done["did"], ["wrote ~/Library/LaunchAgents/org.dotfiles.mesh.plist", "loaded it into launchd"])

    def test_on_twice_changes_nothing_and_never_unloads(self):
        autostart.run("on", item=self.item)
        self.manager.running = True
        again = autostart.run("on", item=self.item)
        self.assertEqual((again["changed"], again["running"]), (False, True))
        self.plist.write_bytes(b"old")
        done = autostart.run("on", item=self.item)
        self.assertEqual(done["did"][-1], "a running login item picks it up at the next login")
        everything = " ".join(self.manager.verbs())
        for verb in ("bootout", "unload", "kickstart", "stop"):
            self.assertNotIn(verb, everything)
        self.assertTrue(self.manager.running)

    def test_the_old_load_is_the_fallback(self):
        manager = FakeLaunchd(self.home, bootstrap=False)
        done = autostart.run("on", item=self.make(manager))
        self.assertTrue(manager.loaded)
        self.assertEqual(done["state"], "enabled")
        self.assertEqual([v.split()[0] for v in manager.verbs() if v.split()[0] in ("bootstrap", "load")], ["bootstrap", "load"])

    def test_a_load_that_fails_everywhere_is_an_error(self):
        class Refusing(FakeLaunchd):
            def __call__(self, argv):
                if argv[1] == "load":
                    return Result(1, "", "nope")
                return super().__call__(argv)
        with self.assertRaisesRegex(MeshError, "Input/output error"):
            autostart.run("on", item=self.make(Refusing(self.home, bootstrap=False)))

    def test_off_unloads_and_removes(self):
        autostart.run("on", item=self.item)
        done = autostart.run("off", item=self.item)
        self.assertEqual((self.plist.exists(), self.manager.loaded, done["state"], done["changed"]), (False, False, "disabled", True))
        self.assertIn("bootout gui/501/org.dotfiles.mesh", self.manager.verbs())
        self.assertFalse(autostart.run("off", item=self.item)["changed"])

    def test_off_falls_back_to_unload(self):
        class Old(FakeLaunchd):
            def __call__(self, argv):
                if argv[1] == "bootout":
                    return Result(1, "", "unknown subcommand")
                return super().__call__(argv)
        manager = Old(self.home)
        item = self.make(manager)
        autostart.run("on", item=item)
        autostart.run("off", item=item)
        self.assertFalse(manager.loaded)

    def test_a_borrowed_home_and_a_missing_session_are_unsupported(self):
        status = autostart.run("status", item=self.make(self.manager, account=Path("/Users/somebody")))
        self.assertEqual(status["state"], "unsupported")
        with self.assertRaisesRegex(MeshError, "another one"):
            autostart.run("on", item=self.make(self.manager, account=Path("/Users/somebody")))
        self.assertFalse(self.plist.exists())
        self.assertEqual(self.manager.calls, [])
        quiet = self.make(FakeLaunchd(self.home, session=False))
        self.assertIn("no login session", autostart.run("status", item=quiet)["reason"])

    def test_linger_is_for_linux(self):
        for action in ("on", "off"):
            with self.assertRaisesRegex(MeshError, "Linux"):
                autostart.run(action, linger=True, item=self.item)
        self.assertEqual(self.manager.calls, [])


class Other(unittest.TestCase):
    def test_another_platform_is_unsupported(self):
        self.assertIsNone(autostart.choose("win32"))
        status = autostart.run("status", platform="win32")
        self.assertEqual((status["supported"], status["state"], status["installed"]), (False, "unsupported", False))
        with self.assertRaises(MeshError):
            autostart.run("on", platform="win32")

    def test_the_default_entry_runs_the_login_command_of_this_checkout(self):
        command = autostart.launch_command()
        self.assertEqual(command[0], sys.executable)
        self.assertEqual(command[-3:], ["mesh", "daemon", "--login"])
        self.assertTrue(Path(command[1]).is_absolute())
        self.assertIs(type(command[1]), str)

    def test_the_login_path_comes_from_no_session(self):
        """The file must be the same whoever writes it, and hold no folder that only one session had."""
        with mock.patch.dict(os.environ, {"PATH": "/session/only:/weird/app.bundle/MacOS"}):
            one = autostart.search()
        with mock.patch.dict(os.environ, {"PATH": "/another/session"}):
            two = autostart.search()
        self.assertEqual(one, two)
        self.assertTrue(one.startswith(autostart.SYSTEM_PATH + ":"))
        for folder in ("/session/only", "/weird", "/another"):
            self.assertNotIn(folder, one)

    def test_the_config_default_is_on(self):
        with mock.patch.dict(os.environ, {"DOTFILES_CONFIG": "/nonexistent/config.yaml"}):
            self.assertTrue(autostart.configured())
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "config.yaml"
            for text, want in (("mesh:\n  autostart: false\n", False), ("mesh:\n  autostart: true\n", True),
                               ("mesh:\n  autostart: maybe\n", True)):
                path.write_text(text)
                with mock.patch.dict(os.environ, {"DOTFILES_CONFIG": str(path)}):
                    self.assertIs(autostart.configured(), want, text)


class Waiting(unittest.TestCase):
    def setUp(self):
        self.now = 0.0
        self.tries = []

    def clock(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds

    def start(self, ready_after):
        def start(argv, **options):
            self.tries.append((argv, self.now, options["timeout"]))
            self.now += 0.5
            return subprocess.CompletedProcess(argv, 0 if len(self.tries) > ready_after else 1)
        return start

    def test_rex_is_brought_up_with_a_plain_whoami(self):
        autostart.wait_for_rex(self.start(0), self.sleep, self.clock)
        argv, _, timeout = self.tries[0]
        self.assertEqual(argv, ["rex", "--timeout", "10s", "whoami", "--json"])
        self.assertNotIn("--autostart=false", argv)
        self.assertLessEqual(timeout, 30)

    def test_it_retries_every_two_seconds_until_rex_answers(self):
        autostart.wait_for_rex(self.start(3), self.sleep, self.clock)
        self.assertEqual([round(t, 1) for _, t, _ in self.tries], [0, 2.5, 5.0, 7.5])

    def test_it_gives_up_after_two_minutes(self):
        with self.assertRaisesRegex(MeshError, "120 seconds"):
            autostart.wait_for_rex(self.start(10 ** 6), self.sleep, self.clock)
        self.assertLessEqual(self.now, 125)
        self.assertGreaterEqual(self.now, 115)

    def test_a_missing_or_hanging_rex_counts_as_not_yet(self):
        calls = []

        def start(argv, **options):
            calls.append(argv)
            if len(calls) == 1:
                raise FileNotFoundError("rex")
            if len(calls) == 2:
                raise subprocess.TimeoutExpired(argv, 30)
            return subprocess.CompletedProcess(argv, 0)
        autostart.wait_for_rex(start, self.sleep, self.clock)
        self.assertEqual(len(calls), 3)


class Commands(unittest.TestCase):
    """mesh autostart through the command line, with the way to start at login replaced."""

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve()
        self.manager = FakeSystemd(self.home)
        self.item = autostart.Systemd(home=self.home, run=self.manager, command=COMMAND, path_env=PATH)

    def main(self, *args):
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(autostart, "choose", return_value=self.item), \
                mock.patch.dict(os.environ, {"TERM": "dumb", "DOTFILES_CONFIG": str(self.home / "none.yaml")}), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = cli.main(list(args))
        return code, out.getvalue(), err.getvalue()

    def test_json_by_default(self):
        self.assertEqual(self.main("autostart")[0], 0)
        code, out, _ = self.main("autostart", "status")
        status = json.loads(out)
        self.assertEqual((code, status["state"], status["installed"], status["configured"]), (0, "disabled", False, True))
        code, out, _ = self.main("autostart", "on", "--linger")
        done = json.loads(out)
        self.assertEqual((code, done["state"], done["linger"], done["changed"]), (0, "enabled", True, True))
        self.assertEqual(json.loads(self.main("autostart", "off")[1])["state"], "disabled")

    def test_it_never_asks_or_starts_the_daemon(self):
        with mock.patch.object(cli, "request", side_effect=AssertionError("asked the daemon")):
            for args in (("autostart",), ("autostart", "on"), ("autostart", "off")):
                self.assertEqual(self.main(*args)[0], 0, args)

    def test_human_views(self):
        _, out, _ = self.main("autostart", "status", "--human")
        for part in ("autostart", "disabled", "platform linux", "installed no", "mesh.service"):
            self.assertIn(part, out)
        _, out, _ = self.main("--human", "autostart", "on")
        self.assertEqual(out.splitlines()[0], "Mesh starts at login.")
        self.assertIn("  enabled mesh.service", out)
        _, out, _ = self.main("autostart", "on", "--human")
        self.assertEqual(out.strip(), "Mesh already starts at login.")
        _, out, _ = self.main("autostart", "status", "--human")
        self.assertIn("autostart enabled", out)
        self.assertIn("running under the login item yes", out)

    def test_errors_exit_with_two(self):
        self.item = autostart.Systemd(home=self.home, run=FakeSystemd(self.home, reachable=False), command=COMMAND)
        code, out, _ = self.main("autostart", "on")
        self.assertEqual(code, 2)
        self.assertIn("cannot start at login here", json.loads(out)["error"])
        code, out, err = self.main("autostart", "on", "--human")
        self.assertEqual((code, out), (2, ""))
        self.assertIn("mesh: error:", err)
        self.assertEqual(self.main("autostart", "sideways")[0], 2)

    def test_status_shows_the_state_only_where_it_applies(self):
        with mock.patch.object(autostart, "brief", return_value="enabled"), mock.patch.object(
                cli, "request", return_value={"running": False}):
            code, out, _ = self.main("status")
            self.assertEqual((code, json.loads(out)), (0, {"running": False, "autostart": "enabled"}))
            self.assertIn("autostart enabled", self.main("status", "--human")[1])
        with mock.patch.object(autostart, "brief", return_value=None), mock.patch.object(
                cli, "request", return_value={"running": False}):
            self.assertEqual(json.loads(self.main("status")[1]), {"running": False})
            self.assertNotIn("autostart", self.main("status", "--human")[1])

    def test_brief(self):
        self.assertEqual(autostart.brief(self.item), "disabled")
        autostart.run("on", item=self.item)
        self.assertEqual(autostart.brief(self.item), "enabled")
        self.item.run = FakeSystemd(self.home, reachable=False)
        self.assertIsNone(autostart.brief(self.item))

    def test_the_login_option_of_the_daemon_is_hidden(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), self.assertRaises(SystemExit):
            cli.parse(["daemon", "--help"])
        self.assertNotIn("--login", out.getvalue())
        self.assertIn("autostart", subprocess.run([sys.executable, str(BACKEND), "mesh", "--help"], capture_output=True,
                                                   text=True, timeout=20).stdout)
        args, _ = cli.parse(["daemon", "--login"])
        self.assertEqual(args, {"op": "daemon", "login": True})


REX = """
import os, sys
from pathlib import Path
home = Path(os.environ["HOME"])
args = sys.argv[1:]
if "whoami" in args:
    with (home / "whoami").open("a") as out:
        print(os.getpid(), file=out)
    failing = int((home / "rex.fail").read_text() or 0) if (home / "rex.fail").exists() else 0
    if failing < 0 or len((home / "whoami").read_text().split()) <= failing:
        sys.exit("cannot connect to the server")
    sys.exit(0)
if "hosts" in args:
    print('{"hosts": []}')
    sys.exit(0)
sys.exit(1)
"""

# The login entry, with a short wait for Rex.
SHIM = """
import sys
sys.path.insert(0, sys.argv[1])
from rexbackend.mesh import autostart, main
autostart.WAIT, autostart.RETRY = float(sys.argv[2]), 0.2
sys.exit(main(["daemon", "--login"]))
"""


class Login(unittest.TestCase):
    """The login entry as a real process around a fake rex, in a private home. The real mesh is never touched."""

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.processes = []
        self.addCleanup(self.cleanup)
        self.home = self.folder("one")

    def folder(self, name):
        """A computer of its own: home, state folder and a fake rex."""
        home = self.root / name
        (home / "bin").mkdir(parents=True, mode=0o700)
        rex = home / "bin/rex"
        rex.write_text("#!" + sys.executable + "\n" + REX)
        rex.chmod(0o700)
        (home / "config.yaml").write_text("mesh:\n  host: station\n  hosts: []\n")
        (home / "state").mkdir(mode=0o700)
        return home

    def env(self, home=None):
        home = home or self.home
        return {"HOME": str(home), "MESH_HOME": str(home / "state"), "MESH_HOST": "station", "MESH_HOSTS": "",
                "DOTFILES_CONFIG": str(home / "config.yaml"), "PATH": str(home / "bin"), "PYTHONDONTWRITEBYTECODE": "1",
                "TERM": "dumb"}

    def mesh(self, *args, home=None):
        done = subprocess.run([sys.executable, str(BACKEND), "mesh", *args], env=self.env(home), stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=30)
        return done

    def status(self, home=None):
        return json.loads(self.mesh("status", home=home).stdout)

    def entry(self, wait=30, home=None):
        home = home or self.home
        process = subprocess.Popen([sys.executable, "-c", SHIM, str(BACKEND), str(wait)], env=self.env(home),
                                   stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                   start_new_session=True)
        self.processes.append((process, home))
        return process

    def cleanup(self):
        for process, home in self.processes:
            with contextlib.suppress(Exception):
                self.mesh("stop", home=home)
            if process.poll() is None:
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(process.pid, signal.SIGKILL)
            process.wait()
            process.stdout.close()
            process.stderr.close()

    def up(self, process=None, home=None, seconds=20):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            status = self.status(home)
            if status["running"]:
                return status
            if process is not None and process.poll() is not None:
                self.fail((process.returncode, process.stdout.read(), process.stderr.read()))
            time.sleep(0.1)
        self.fail("the daemon did not come up")

    def whoami(self, home=None):
        path = (home or self.home) / "whoami"
        return len(path.read_text().split()) if path.exists() else 0

    def test_the_entry_is_the_daemon_and_a_clean_stop_exits_zero(self):
        entry = self.entry()
        status = self.up(entry)
        self.assertEqual(status["pid"], entry.pid)
        self.assertEqual(self.whoami(), 1)
        self.assertEqual(json.loads(self.mesh("stop").stdout), {"running": False})
        self.assertEqual(entry.wait(20), 0)
        self.assertTrue((self.home / "state/stopped").exists())
        self.assertFalse(self.status()["running"])

    def test_sigterm_is_a_clean_stop(self):
        entry = self.entry()
        self.up(entry)
        entry.send_signal(signal.SIGTERM)
        self.assertEqual(entry.wait(20), 0)
        self.assertFalse(self.status()["running"])

    def test_sigterm_while_waiting_for_rex_is_clean_too(self):
        (self.home / "rex.fail").write_text("-1")
        entry = self.entry(wait=60)
        end = time.monotonic() + 20
        while not self.whoami() and time.monotonic() < end:
            time.sleep(0.05)
        entry.send_signal(signal.SIGTERM)
        self.assertEqual(entry.wait(20), 0)

    def test_a_crash_is_a_failure_so_that_the_service_manager_restarts_it(self):
        entry = self.entry()
        self.up(entry)
        os.kill(entry.pid, signal.SIGKILL)
        self.assertNotEqual(entry.wait(20), 0)

    def test_starting_at_login_clears_the_stopped_marker(self):
        self.mesh("stop")
        self.assertTrue((self.home / "state/stopped").exists())
        entry = self.entry()
        self.up(entry)
        self.assertFalse((self.home / "state/stopped").exists())
        self.assertTrue(self.status()["running"])
        self.mesh("stop")
        entry.wait(20)

    def test_it_waits_for_rex_and_retries(self):
        (self.home / "rex.fail").write_text("3")
        entry = self.entry(wait=30)
        self.up(entry)
        self.assertEqual(self.whoami(), 4)

    def test_without_rex_it_fails_and_leaves_the_marker(self):
        (self.home / "rex.fail").write_text("-1")
        self.mesh("stop")
        entry = self.entry(wait=1)
        out, _ = entry.communicate(timeout=30)
        self.assertEqual(entry.returncode, 2)
        self.assertIn("Rex did not come up", json.loads(out)["error"])
        self.assertGreaterEqual(self.whoami(), 2)
        self.assertFalse(self.status()["running"])
        self.assertTrue((self.home / "state/stopped").exists())

    def test_a_daemon_that_runs_is_left_alone(self):
        self.assertEqual(self.mesh("start").returncode, 0)
        before = self.up()
        entry = self.entry(wait=30)
        self.assertEqual(entry.wait(20), 0)
        self.assertEqual(self.status()["pid"], before["pid"])
        # It did not even wait for Rex.
        self.assertEqual(self.whoami(), 0)

    def test_the_daemon_started_on_demand_and_the_supervised_one_never_both_run(self):
        for number in range(4):
            home = self.folder(f"race{number}")
            start = subprocess.Popen([sys.executable, str(BACKEND), "mesh", "start"], env=self.env(home),
                                     stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            self.addCleanup(start.stdout.close)
            self.addCleanup(start.stderr.close)
            entry = self.entry(home=home)
            if number % 2:
                time.sleep(0.05)
            status = self.up(home=home)
            self.assertEqual(start.wait(30), 0, start.stderr.read())
            # One holds the lock. The loser leaves without an error, and only the winner is the daemon.
            if status["pid"] == entry.pid:
                self.assertIsNone(entry.poll())
            else:
                self.assertEqual(entry.wait(30), 0)
            self.assertEqual(self.status(home)["pid"], status["pid"])
            self.mesh("stop", home=home)
            deadline = time.monotonic() + 20
            while self.status(home)["running"] and time.monotonic() < deadline:
                time.sleep(0.1)
            self.assertFalse(self.status(home)["running"])
            entry.wait(20)

    def test_a_lost_race_after_rex_is_waited_for_is_not_an_error(self):
        # The on-demand daemon comes up while the entry waits for Rex.
        (self.home / "rex.fail").write_text("8")
        entry = self.entry(wait=30)
        end = time.monotonic() + 20
        while not self.whoami() and time.monotonic() < end:
            time.sleep(0.05)
        self.assertEqual(self.mesh("start").returncode, 0)
        before = self.status()
        self.assertTrue(before["running"])
        self.assertEqual(entry.wait(30), 0)
        self.assertEqual(self.status()["pid"], before["pid"])


# systemctl and loginctl of a user whose manager keeps its state in one file of the home folder.
SYSTEMD = """
import json, os, sys
from pathlib import Path
home = Path(os.environ["HOME"])
path = home / "fake-systemd.json"
data = json.loads(path.read_text()) if path.exists() else {"enabled": False, "active": False, "calls": []}
args = sys.argv[1:]
data["calls"].append([os.path.basename(sys.argv[0]), *args])
path.write_text(json.dumps(data))
if os.path.basename(sys.argv[0]) == "loginctl":
    print("Linger=no")
    sys.exit(0)
verb = args[1:]
unit = home / ".config/systemd/user/mesh.service"
if verb == ["show-environment"]:
    print("HOME=" + os.environ.get("FAKE_OWNER", str(home)))
elif verb == ["enable", "--now", "mesh.service"]:
    if not unit.is_file():
        sys.exit("Unit file mesh.service does not exist.")
    data.update(enabled=True, active=True)
elif verb == ["disable", "--now", "mesh.service"]:
    data.update(enabled=False, active=False)
elif verb == ["is-enabled", "mesh.service"]:
    print("enabled" if data["enabled"] else "disabled")
    sys.exit(0 if data["enabled"] else 1)
elif verb == ["is-active", "mesh.service"]:
    print("active" if data["active"] else "inactive")
    sys.exit(0 if data["active"] else 3)
elif verb != ["daemon-reload"]:
    sys.exit("unexpected " + " ".join(args))
path.write_text(json.dumps(data))
"""

REPO = BACKEND.parents[2]


@unittest.skipUnless(sys.platform.startswith("linux"), "the installer is checked here with a fake systemd")
class Installer(unittest.TestCase):
    """install.sh applies mesh.autostart in an isolated home. The real systemd is never asked to change anything."""

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve()
        fake = self.home / "fakebin"
        fake.mkdir()
        for name in ("systemctl", "loginctl"):
            (fake / name).write_text("#!" + sys.executable + "\n" + SYSTEMD)
            (fake / name).chmod(0o700)
        self.env = {"HOME": str(self.home), "SHELL": "/bin/zsh", "TERM": "dumb", "PYTHONDONTWRITEBYTECODE": "1",
                    "PATH": os.pathsep.join((str(fake), str(self.home / ".local/bin"), str(Path(sys.executable).parent),
                                             os.defpath)),
                    "DOTFILES_CONFIG": str(self.home / "config.yaml"), "MESH_HOSTS": "",
                    "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull}
        for directory in (".codex", ".config/opencode"):
            (self.home / directory).mkdir(parents=True)
        self.unit = self.home / ".config/systemd/user/mesh.service"

    def config(self, text):
        (self.home / "config.yaml").write_text("mesh:\n  host: station\n  hosts: []\n" + text)

    def install(self, **env):
        done = subprocess.run(["bash", str(REPO / "install.sh"), "--sections", "skills"], env={**self.env, **env},
                              cwd=self.home, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, (done.stderr, done.stdout))
        return done.stdout

    def calls(self):
        path = self.home / "fake-systemd.json"
        return json.loads(path.read_text())["calls"] if path.exists() else []

    def count(self, *verb):
        return [c[2:] for c in self.calls() if c[0] == "systemctl"].count(list(verb))

    def test_on_by_default_and_a_rerun_says_nothing(self):
        self.config("")
        said = self.install()
        self.assertIn("Mesh starts at login.", said)
        text = self.unit.read_text()
        self.assertIn("Restart=on-failure", text)
        self.assertIn("daemon --login", text)
        self.assertIn(str(REPO / ".config/rex/backend"), text)
        self.assertEqual(self.count("enable", "--now", "mesh.service"), 1)
        status = json.loads(subprocess.run([str(self.home / ".local/bin/mesh"), "status"], env=self.env, capture_output=True,
                                           text=True, timeout=30, stdin=subprocess.DEVNULL).stdout)
        self.assertEqual(status, {"running": False, "autostart": "enabled"})
        inode = self.unit.stat().st_ino
        self.assertNotIn("starts at login", self.install())
        self.assertEqual((self.unit.stat().st_ino, self.count("enable", "--now", "mesh.service")), (inode, 1))
        self.assertEqual(self.count("daemon-reload"), 1)

    def test_false_turns_it_off_and_a_fresh_false_does_nothing(self):
        self.config("  autostart: false\n")
        self.assertNotIn("login", self.install())
        self.assertFalse(self.unit.exists())
        self.assertEqual(self.count("disable", "--now", "mesh.service"), 0)
        self.config("")
        self.install()
        self.assertTrue(self.unit.exists())
        self.config("  autostart: false\n")
        self.assertIn("Mesh no longer starts at login.", self.install())
        self.assertFalse(self.unit.exists())
        self.assertEqual(self.count("disable", "--now", "mesh.service"), 1)
        self.assertNotIn("login", self.install())

    def test_a_session_of_another_home_is_left_alone(self):
        self.config("")
        said = self.install(FAKE_OWNER="/home/somebody-else")
        self.assertNotIn("starts at login", said)
        self.assertFalse(self.unit.exists())
        self.assertEqual([c for c in self.calls() if c[-1] != "show-environment"], [])

    def test_a_wrong_value_is_reported_and_changes_nothing(self):
        self.config("  autostart: sometimes\n")
        self.assertIn("mesh.autostart", self.install())
        self.assertFalse(self.unit.exists())


if __name__ == "__main__":
    unittest.main()
