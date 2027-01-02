"""Running interface methods: real tiny tools in a temporary home. The JSON contract, processes, limits, receipts and the audit record."""
import asyncio
import http.server
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.path.insert(0, str(Path(__file__).resolve().parent))
from mesh_tool import write_script, write_tool  # noqa: E402
from rexbackend.mesh import Refused, invoke  # noqa: E402
from rexbackend.mesh.interfaces import load  # noqa: E402
from rexbackend.mesh.invoke import Invoker  # noqa: E402
from rexbackend.mesh.store import Store  # noqa: E402

EXAMPLES = Path(__file__).resolve().parents[2] / "plugins/mesh/interfaces"
HERE = "here"
ME = {"address": "me@here", "host": "here", "agent": "me", "human": False}
OTHER = {"address": "other@laptop", "host": "laptop", "agent": "other", "human": False}
HUMAN = {"human": True}
STUBBORN = """
import signal, subprocess
def m_stubborn():
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    child = subprocess.Popen(["sleep", "300"])
    open(os.path.join(request()["vars"]["dir"], "child.pid"), "w").write(str(child.pid))
    time.sleep(300)
"""
NAP = "def m_nap():\n    time.sleep(30)\ndef m_other():\n    time.sleep(30)\ndef m_nap2():\n    time.sleep(30)\n"
COUNT = ("def m_count():\n    open(os.path.join(request()['vars']['dir'], 'count'), 'a').write('x\\n')\n    print(json.dumps(os.getpid()))\n"
         "def m_nap():\n    open(os.path.join(request()['vars']['dir'], 'count'), 'a').write('x\\n')\n    time.sleep(30)\n"
         "def m_go():\n    print(json.dumps('done'))\n")
KEYS = {"ok", "call", "interface", "method", "seconds"}


def alive(pid):
    try:
        with open(f"/proc/{pid}/stat") as handle:
            return handle.read().rsplit(")", 1)[1].split()[0] != "Z"
    except FileNotFoundError:
        return False
    except OSError:
        try:
            os.kill(pid, 0)
            return True
        except ProcessLookupError:
            return False


async def until(test, seconds=5):
    end = time.monotonic() + seconds
    while not test():
        if time.monotonic() > end:
            raise AssertionError("gave up waiting")
        await asyncio.sleep(0.02)


def methods(**named):
    """Schema methods from keyword arguments: each is a dict of fields."""
    return {name: {"description": name, **spec} for name, spec in named.items()}


class Base(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.home = self.root / "home"
        self.mesh = self.root / "mesh"
        self.dir = self.root / "data"
        self.files = self.root / "files"
        for path in (self.home, self.dir, self.files):
            path.mkdir()
        self.mesh.mkdir(mode=0o700)
        patch = mock.patch.dict(os.environ, {"HOME": str(self.home), "DOTFILES_CONFIG": str(self.root / "config.yaml"),
                                             "DAEMON_SECRET": "leak", "MESH_AGENT": "leak", "REX_SESSION": "leak"})
        patch.start()
        self.addCleanup(patch.stop)
        patch = mock.patch.object(invoke, "TERM_GRACE", 0.3)
        patch.start()
        self.addCleanup(patch.stop)
        self.store = Store(str(self.mesh / "mail.sqlite3"))
        self.addCleanup(self.store.db.close)
        self.lost = []
        self.config = None
        self.catalog = None
        self.invoker = None
        self.bump = 0

    async def asyncTearDown(self):
        if self.invoker:
            await self.invoker.shutdown()

    def told(self, caller, reply):
        self.lost.append((caller, reply))

    def getter(self):
        if not self.catalog.fresh():
            self.catalog = load(self.config)
        return self.catalog

    def offer(self, schema, code="", callers="linked", errors=False, command=None, **entry):
        """The tool of the interface demo, with these schema methods and handlers, offered as config.yaml would."""
        command = command or write_tool(self.files, schema, code, vars=["dir"])
        self.touch(command)
        entry.setdefault("vars", {"dir": str(self.dir)})
        self.config = {"mesh": {"interfaces": [{"command": command, "callers": callers, **entry}]}}
        self.catalog = load(self.config)
        if not errors:
            self.assertEqual(self.catalog.errors, [])
        if not self.invoker:
            self.invoker = Invoker(self.store, self.mesh, HERE, self.getter, self.told)
        return command

    def touch(self, command):
        """A rewritten tool must look changed even inside one clock tick."""
        self.bump += 5
        later = time.time() + self.bump
        os.utime(command[-1] if len(command) > 1 else command[0], (later, later))

    def shaped(self, reply):
        """Every reply is plain JSON with the fields of the design, and only a failure has an error."""
        self.assertEqual(json.loads(json.dumps(reply, allow_nan=False)), reply)
        self.assertTrue(KEYS <= set(reply), reply)
        self.assertEqual("error" in reply, not reply["ok"])
        self.assertEqual("result" in reply, reply["ok"])
        self.assertIsInstance(reply["seconds"], (int, float))
        if not reply["ok"]:
            self.assertEqual({"code", "message"} - set(reply["error"]), set())
            self.assertIsInstance(reply["error"]["message"], str)
        return reply

    async def call(self, method, params=None, caller=ME, **kw):
        return self.shaped(await self.invoker.call(caller, "demo", method, params, **kw))

    def audit(self, **filters):
        return self.invoker.calls(filters)

    def pid(self, reply, caller="me@here"):
        return self.store.job_get(self.store.call_find(caller, reply["call"])["job"])["pid"]

    def log(self, reply, caller="me@here"):
        return self.mesh / "jobs" / self.store.call_find(caller, reply["call"])["job"] / "log"

    def code(self, reply):
        return reply["error"]["code"]


class Running(Base):
    async def test_a_call_answers_with_the_result(self):
        self.offer(methods(echo={"params": {"word": {"type": "string", "required": True}}}),
                   "def m_echo():\n    print(json.dumps({'said': request()['params']['word']}))\n")
        reply = await self.call("echo", {"word": "hi there"})
        self.assertRegex(reply.pop("call"), "^[0-9a-f]{32}$")
        self.assertLess(reply.pop("seconds"), 3)
        self.assertEqual(reply, {"ok": True, "result": {"said": "hi there"}, "interface": "demo", "method": "echo"})
        [row] = self.audit()
        self.assertEqual((row["caller"], row["interface"], row["method"], row["params"], row["verdict"], row["status"], row["exit"]),
                         ("me@here", "demo", "echo", {"word": "hi there"}, "allowed", "done", 0))

    async def test_the_tool_sees_exactly_the_documented_input(self):
        code = "def m_dump():\n    sys.stdout.write(sys.stdin.read())\n"
        command = self.offer(methods(dump={"params": {"a": {"type": "string", "required": True},
                                                      "n": {"type": "integer", "default": 3}}}), code,
                             vars={"dir": str(self.dir), "private": "never shown"})
        reply = await self.call("dump", {"a": "x"}, call_id="try-7")
        self.assertEqual(reply["result"], {"call": "try-7", "method": "dump", "params": {"a": "x", "n": 3},
                                           "vars": {"dir": str(self.dir)},
                                           "caller": {"address": "me@here", "host": "here", "human": False}})
        self.assertNotIn("private", json.dumps(reply))
        user = (await self.call("dump", {"a": "x"}, caller=HUMAN))["result"]
        self.assertEqual(user["caller"], {"address": "human", "host": None, "human": True})
        far = (await self.call("dump", {"a": "x"}, caller={"human": True, "host": "Laptop"}))["result"]
        self.assertEqual(far["caller"], {"address": "human@laptop", "host": "laptop", "human": True})
        self.assertEqual(command[-1], str(self.files / "demo.py"))

    async def test_values_never_reach_a_shell_an_argument_or_the_environment(self):
        code = ("def m_echo():\n    r = request()\n"
                "    print(json.dumps({'argv': sys.argv, 'env': dict(os.environ), 'word': r['params']['word'],\n"
                "                      'files': os.listdir(os.environ['TMPDIR'])}))\n")
        self.offer(methods(echo={"params": {"word": {"type": "string", "required": True}}}), code)
        script = str(self.files / "demo.py")
        for word in ("a; touch PWNED", "$(touch PWNED)", "`touch PWNED`", "a && touch PWNED", "a | touch PWNED", "*", "~", "$HOME",
                     "a > PWNED", "'; touch PWNED; '", "${IFS}", "{{var.dir}}", "x\u00e9"):
            seen = (await self.call("echo", {"word": word}))["result"]
            self.assertEqual(seen["word"], word)
            self.assertEqual(seen["argv"], [script, "--call", "echo"], word)
            self.assertFalse([k for k, v in seen["env"].items() if word in v], word)
            self.assertEqual(seen["files"], [])
        self.assertEqual(list(self.dir.iterdir()), [])
        for word in ("a\ntouch PWNED", "-rf", "--help", "--call", "a\x00b"):
            reply = await self.call("echo", {"word": word})
            self.assertEqual((reply["ok"], self.code(reply)), (False, "refused"), word)
        self.assertEqual(list(self.dir.iterdir()), [])

    async def test_a_refusal_is_a_reply_that_names_the_parameter_and_is_recorded(self):
        self.offer(methods(get={"params": {"url": {"type": "url", "required": True}}}), "def m_get():\n    pass\n")
        for value, text in (("file:///etc/passwd", "Parameter 'url' must use https"), ("", "Parameter 'url'")):
            reply = await self.call("get", {"url": value})
            self.assertEqual((reply["ok"], self.code(reply), reply["seconds"]), (False, "refused", 0))
            self.assertIn(text, reply["error"]["message"])
        reply = await self.call("get", {})
        self.assertIn("Missing required parameter 'url'", reply["error"]["message"])
        rows = self.audit()
        self.assertEqual([r["verdict"].split(":")[0] for r in rows], ["refused"] * 3)
        self.assertIn("invalid: Parameter 'url' must use https", rows[0]["verdict"])
        self.assertEqual(rows[0]["status"], "refused")

    async def test_a_caller_that_keeps_being_refused_cannot_fill_the_audit(self):
        self.offer(methods(get={"params": {"url": {"type": "url", "required": True}}}), "def m_get():\n    pass\n")
        limit = invoke.REFUSALS_PER_HOUR
        with mock.patch.object(invoke, "REFUSALS_PER_HOUR", 5):
            for _ in range(8):
                reply = await self.call("get", {})
                self.assertEqual((reply["ok"], self.code(reply)), (False, "refused"))
            self.assertEqual(len(self.audit()), 5)
        self.assertGreater(limit, 5)

    async def test_paths_stay_inside_their_root_and_reach_the_tool_resolved(self):
        share = self.files / "share"
        outside = self.root / "outside"
        share.mkdir()
        outside.mkdir()
        (outside / "secret").write_text("s")
        (share / "link").symlink_to(outside)
        (share / "ok.txt").write_text("fine")
        self.offer(methods(cat={"params": {"file": {"type": "path", "root": str(share), "must_exist": True, "required": True}}}),
                   "def m_cat():\n    print(json.dumps(open(request()['params']['file']).read()))\n")
        self.assertEqual((await self.call("cat", {"file": "ok.txt"}))["result"], "fine")
        for bad in ("link/secret", "../outside/secret", str(outside / "secret"), "ok.txt/../../outside/secret"):
            self.assertEqual(self.code(await self.call("cat", {"file": bad})), "refused", bad)

    async def test_a_missing_program_is_a_failed_call(self):
        self.offer(methods(go={}), "def m_go():\n    pass\n")
        stale = self.catalog
        stale.interface("demo").command[0] = str(self.files / "vanished")
        self.invoker.catalog = lambda: stale
        reply = await self.call("go")
        self.assertEqual((self.code(reply), reply["error"]["message"], "exit" in reply),
                         ("failed", f"The program {self.files / 'vanished'} was not found.", False))

    async def test_a_tool_that_is_gone_after_the_catalog_was_read_exits_with_its_own_code(self):
        command = self.offer(methods(go={}), "def m_go():\n    pass\n")
        stale = self.catalog
        os.unlink(command[-1])
        self.invoker.catalog = lambda: stale
        reply = await self.call("go")
        self.assertEqual((self.code(reply), reply["exit"]), ("failed", 2))

    async def test_a_tool_that_never_reads_its_input_does_not_hold_the_daemon(self):
        body = {"type": "text", "required": True, "max_length": 600000}
        self.offer(methods(idle={"params": {"body": body}}, sleepy={"timeout": 2, "params": {"body": body}}),
                   "def m_idle():\n    print('true')\ndef m_sleepy():\n    time.sleep(30)\n")
        started = time.monotonic()
        with mock.patch.object(invoke, "PARAMS_MAX", 1 << 20):
            reply = await self.call("idle", {"body": "x" * 500000})
            self.assertEqual((reply["ok"], reply["result"]), (True, True))
            reply = await self.call("sleepy", {"body": "y" * 500000})
        self.assertEqual(self.code(reply), "timeout")
        self.assertLess(time.monotonic() - started, 8)

    async def test_a_tool_that_reads_a_large_input_gets_all_of_it(self):
        self.offer(methods(size={"params": {"body": {"type": "text", "required": True, "max_length": 600000}}}),
                   "def m_size():\n    print(len(request()['params']['body']))\n")
        with mock.patch.object(invoke, "PARAMS_MAX", 1 << 20):
            self.assertEqual((await self.call("size", {"body": "z" * 500000}))["result"], 500000)

    async def test_parameters_are_at_most_64_kib(self):
        self.offer(methods(size={"params": {"body": {"type": "text", "max_length": 600000}}}),
                   "def m_size():\n    print(len(request()['params']['body']))\n")
        self.assertEqual((await self.call("size", {"body": "z" * 60000}))["result"], 60000)
        reply = await self.call("size", {"body": "z" * 70000})
        self.assertEqual((self.code(reply), reply["error"]["message"]), ("refused", "The parameters are larger than 64 KiB."))

    async def test_the_environment_is_exactly_the_documented_seven(self):
        self.offer(methods(env={}, here={}),
                   "def m_env():\n    print(json.dumps(dict(os.environ)))\ndef m_here():\n    print(json.dumps(os.getcwd()))\n")
        values = (await self.call("env", call_id="env-1"))["result"]
        self.assertEqual(sorted(k for k in values if k not in ("PWD", "SHLVL", "_", "OLDPWD", "LC_CTYPE")),
                         ["HOME", "LANG", "MESH_CALL", "MESH_INTERFACE", "MESH_METHOD", "PATH", "TMPDIR"])
        self.assertEqual((values["HOME"], values["MESH_CALL"], values["MESH_METHOD"], values["MESH_INTERFACE"]),
                         (str(self.home), "env-1", "env", "demo"))
        self.assertRegex(values["TMPDIR"], re.escape(str(self.mesh / "jobs")) + "/[0-9a-f]{32}/tmp$")
        self.assertRegex(values["LANG"], r"UTF-?8")
        self.assertTrue(values["PATH"].startswith(os.environ["PATH"].split(os.pathsep)[0]))
        self.assertEqual(len(values["PATH"].split(os.pathsep)), len(set(values["PATH"].split(os.pathsep))))
        for leaked in ("DAEMON_SECRET", "MESH_AGENT", "REX_SESSION"):
            self.assertNotIn(leaked, values)
        self.assertEqual((await self.call("here"))["result"].rsplit("/", 1)[1], "work")

    async def test_the_scratch_folder_is_the_call_own_and_goes_with_it(self):
        self.offer(methods(here={}, tmp={}),
                   "def m_here():\n    print(json.dumps(os.getcwd()))\n"
                   "def m_tmp():\n    open('x', 'w').write('x')\n    open(os.environ['TMPDIR'] + '/y', 'w').write('hi')\n    print('true')\n")
        reply = await self.call("here")
        folder = self.log(reply).parent
        self.assertEqual(reply["result"], str(folder / "work"))
        await self.call("tmp")
        self.assertEqual(sorted(p.name for p in folder.iterdir()), ["log"])
        self.assertEqual(oct(folder.stat().st_mode & 0o777), "0o700")
        self.assertEqual(oct((folder / "log").stat().st_mode & 0o777), "0o600")
        self.assertEqual(json.loads((folder / "log").read_text()), str(folder / "work"))

    async def test_a_timeout_ends_a_program_that_ignores_term_and_its_child(self):
        self.offer(methods(stubborn={"timeout": 1}), STUBBORN)
        started = time.monotonic()
        reply = await self.call("stubborn")
        self.assertLess(time.monotonic() - started, 5)
        self.assertEqual((self.code(reply), reply["error"]["message"], "exit" in reply), ("timeout", "Killed after 1 seconds.", False))
        child = int((self.dir / "child.pid").read_text())
        await until(lambda: not alive(child))
        self.assertFalse(alive(self.pid(reply)))
        self.assertEqual(self.audit()[0]["status"], "timeout")

    async def test_what_a_program_leaves_in_its_group_ends_with_it(self):
        self.offer(methods(leave={}), "import subprocess\n"
                   "def m_leave():\n    child = subprocess.Popen(['sleep', '300'])\n"
                   "    open(os.path.join(request()['vars']['dir'], 'child.pid'), 'w').write(str(child.pid))\n    print('1')\n")
        started = time.monotonic()
        reply = await self.call("leave")
        self.assertLess(time.monotonic() - started, 5)
        self.assertTrue(reply["ok"])
        await until(lambda: not alive(int((self.dir / "child.pid").read_text())))

    async def test_a_method_timeout_defaults_to_sixty_seconds_and_may_be_a_day(self):
        self.offer(methods(plain={}, day={"timeout": 86400}), "def m_plain():\n    pass\ndef m_day():\n    pass\n")
        self.assertEqual((self.catalog.find("demo", "plain").timeout, self.catalog.find("demo", "day").timeout), (60, 86400))

    async def test_the_audit_row_exists_before_the_process_starts(self):
        self.offer(methods(go={}), "def m_go():\n    print('1')\n")
        seen = []
        real = asyncio.create_subprocess_exec

        async def spy(*args, **kw):
            seen.append(self.audit())
            return await real(*args, **kw)

        with mock.patch.object(asyncio, "create_subprocess_exec", spy):
            await self.call("go")
        self.assertEqual([(r["verdict"], r["status"]) for r in seen[0]], [("allowed", "running")])
        self.assertEqual([(r["verdict"], r["status"]) for r in self.audit()], [("allowed", "done")])

    async def test_parameters_in_the_audit_record_are_cut(self):
        self.offer(methods(go={"params": {"s": {"type": "string", "max_length": 400}, "t": {"type": "text"}, "n": {"type": "integer"}}}),
                   "def m_go():\n    print('1')\n")
        await self.call("go", {"s": "x" * 300, "n": 5, "t": "y" * 500})
        [row] = self.audit()
        self.assertEqual(row["params"], {"s": "x" * 200 + "...", "n": 5, "t": "y" * 200 + "..."})

    async def test_a_dry_run_shows_the_validated_parameters_and_runs_nothing(self):
        share = self.files / "share"
        share.mkdir()
        self.offer(methods(go={"timeout": 90, "params": {"n": {"type": "string", "required": True}, "k": {"type": "integer", "default": 4},
                                                         "p": {"type": "path", "root": str(share), "default": "a/b"}}}),
                   "def m_go():\n    open(os.path.join(request()['vars']['dir'], 'ran'), 'w').write('x')\n")
        reply = await self.invoker.call(ME, "demo", "go", {"n": "file"}, dry_run=True)
        self.assertEqual((reply["ok"], reply["status"], reply["params"], reply["timeout"]),
                         (True, "ready", {"n": "file", "k": 4, "p": "a/b"}, 90))
        self.assertNotIn(str(share), json.dumps(reply))
        self.assertNotIn(str(self.dir), json.dumps(reply))
        self.assertEqual(list(self.dir.iterdir()), [])
        self.assertEqual([r["verdict"] for r in self.audit()], ["dry-run"])
        self.assertEqual(self.code(await self.call("go", {"n": "-x"}, dry_run=True)), "refused")
        self.assertEqual(self.code(self.shaped(await self.invoker.call(OTHER, "nothing", "go", {}, dry_run=True))), "refused")
        self.assertEqual(list(self.dir.iterdir()), [])


class Contract(Base):
    """The table of the design: what the tool ends with, and what Mesh sends back."""
    TOOL = r'''
def m_ok():
    print(json.dumps({"a": [1, 2]}))
def m_null():
    print("null")
def m_scalar():
    print("  42 \n")
def m_text():
    print(json.dumps("\u00e9 text"))
def m_garbage():
    print("not json")
def m_silent():
    pass
def m_blank():
    print("   ")
def m_nan():
    print("[NaN]")
def m_inf():
    print("[1e999]")
def m_two():
    print("{}")
    print("{}")
def m_bytes():
    sys.stdout.buffer.write(b"\xff\xfe")
def m_garbage_err():
    print("not json")
    print("it said nothing useful", file=sys.stderr)
def m_json3():
    print(json.dumps({"message": "no disk", "free": 0}))
    print("stderr stays out", file=sys.stderr)
    sys.exit(3)
def m_list3():
    print("[1, 2]")
    sys.exit(3)
def m_nomessage3():
    print(json.dumps({"reason": "none", "x": 1}))
    sys.exit(3)
def m_badmessage3():
    print(json.dumps({"message": 5, "x": 1}))
    print("ignored", file=sys.stderr)
    sys.exit(3)
def m_null1():
    print("null")
    sys.exit(1)
def m_text2():
    print("partial output")
    print("first", file=sys.stderr)
    print("no such database", file=sys.stderr)
    print(file=sys.stderr)
    print("   ", file=sys.stderr)
    sys.exit(2)
def m_silent2():
    sys.exit(2)
def m_long2():
    print("x" * 1000, file=sys.stderr)
    sys.exit(2)
def m_control2():
    sys.stderr.write("bad\x1b[31mred\n")
    sys.exit(2)
def m_signal():
    os.kill(os.getpid(), 9)
def m_crash():
    raise RuntimeError("boom")
def m_big():
    sys.stdout.write(json.dumps("x" * (300 * 1024)))
def m_edge():
    sys.stdout.write(json.dumps("x" * (256 * 1024 - 2)))
def m_over():
    sys.stdout.write(json.dumps("x" * (256 * 1024 - 1)))
def m_bigfail():
    sys.stdout.write("x" * (300 * 1024))
    print("it broke", file=sys.stderr)
    sys.exit(4)
def m_bigtext():
    sys.stdout.write("y" * (300 * 1024))
'''

    def offer_tool(self):
        names = re.findall(r"^def m_(\w+)", self.TOOL, re.M)
        self.offer(methods(**{name.replace("_", "-"): {} for name in names}), self.TOOL)

    async def ask(self, name):
        return await self.call(name.replace("_", "-"))

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.offer_tool()

    async def test_exit_zero_and_valid_json_is_the_result(self):
        for name, result in (("ok", {"a": [1, 2]}), ("null", None), ("scalar", 42), ("text", "\u00e9 text")):
            reply = await self.ask(name)
            self.assertEqual((reply["ok"], reply["result"]), (True, result), name)
            self.assertNotIn("error", reply)
            self.assertNotIn("exit", reply)

    async def test_exit_zero_and_anything_else_is_invalid_output(self):
        for name in ("garbage", "silent", "blank", "nan", "inf", "two", "bytes", "garbage_err"):
            reply = await self.ask(name)
            self.assertEqual((reply["ok"], self.code(reply)), (False, "invalid_output"), name)
            self.assertNotIn("detail", reply["error"])
            self.assertNotIn("exit", reply)
        self.assertEqual((await self.ask("silent"))["error"]["message"], "The tool printed nothing.")
        self.assertEqual((await self.ask("garbage"))["error"]["message"], "The tool's output is not valid JSON.")
        self.assertNotIn("it said nothing useful", json.dumps(await self.ask("garbage_err")))

    async def test_another_exit_and_valid_json_is_failed_with_the_json_as_detail(self):
        reply = await self.ask("json3")
        self.assertEqual(reply["error"], {"code": "failed", "message": "no disk", "detail": {"message": "no disk", "free": 0}})
        self.assertEqual((reply["ok"], reply["exit"]), (False, 3))
        self.assertNotIn("stderr stays out", json.dumps(reply))
        for name, detail in (("list3", [1, 2]), ("nomessage3", {"reason": "none", "x": 1}), ("badmessage3", {"message": 5, "x": 1}),
                             ("null1", None)):
            reply = await self.ask(name)
            code = 1 if name == "null1" else 3
            self.assertEqual(reply["error"], {"code": "failed", "message": f"the tool failed with exit code {code}", "detail": detail}, name)
            self.assertEqual(reply["exit"], code)
        self.assertNotIn("ignored", json.dumps(reply))

    async def test_another_exit_and_no_json_is_failed_with_the_last_line_of_stderr(self):
        reply = await self.ask("text2")
        self.assertEqual(reply["error"], {"code": "failed", "message": "no such database"})
        self.assertEqual((reply["ok"], reply["exit"]), (False, 2))
        self.assertNotIn("partial output", json.dumps(reply))
        reply = await self.ask("silent2")
        self.assertEqual((reply["error"], reply["exit"]), ({"code": "failed", "message": "the tool failed with exit code 2"}, 2))
        reply = await self.ask("long2")
        self.assertEqual(reply["error"]["message"], "x" * 300)
        self.assertEqual((await self.ask("control2"))["error"]["message"], "bad?[31mred")
        reply = await self.ask("crash")
        self.assertEqual((reply["error"]["message"], reply["exit"]), ("RuntimeError: boom", 1))
        self.assertNotIn("Traceback", json.dumps(reply))

    async def test_a_tool_the_system_ended_has_a_negative_exit(self):
        reply = await self.ask("signal")
        self.assertEqual((reply["error"], reply["exit"]), ({"code": "failed", "message": "the tool was ended by signal 9"}, -9))

    async def test_standard_error_is_in_the_log_and_never_in_the_reply(self):
        reply = await self.ask("json3")
        self.assertIn("stderr stays out", self.log(reply).read_text())
        self.assertNotIn("stderr", reply)
        self.assertNotIn("stderr", reply["error"])

    async def test_more_than_256_kib_is_too_large_and_the_log_keeps_the_whole_output(self):
        reply = await self.ask("big")
        self.assertEqual((reply["ok"], self.code(reply)), (False, "result_too_large"))
        self.assertNotIn("result", reply)
        self.assertLess(len(json.dumps(reply)), 1000)
        self.assertEqual(json.loads(self.log(reply).read_text()), "x" * (300 * 1024))
        self.assertEqual(self.audit()[-1]["status"], "result_too_large")
        self.assertEqual(self.code(await self.ask("bigtext")), "result_too_large")

    async def test_exactly_256_kib_is_a_result_and_one_more_byte_is_not(self):
        reply = await self.ask("edge")
        self.assertEqual((reply["ok"], len(reply["result"])), (True, 256 * 1024 - 2))
        self.assertEqual(self.code(await self.ask("over")), "result_too_large")

    async def test_a_failure_with_too_much_output_is_failed_and_says_what_stderr_said(self):
        reply = await self.ask("bigfail")
        self.assertEqual((reply["error"], reply["exit"]), ({"code": "failed", "message": "it broke"}, 4))
        self.assertLess(len(json.dumps(reply)), 1000)

    async def test_every_reply_has_call_interface_method_and_seconds(self):
        for name in re.findall(r"^def m_(\w+)", self.TOOL, re.M):
            reply = await self.ask(name)
            self.assertEqual((reply["interface"], reply["method"]), ("demo", name.replace("_", "-")))
            self.assertRegex(reply["call"], "^[0-9a-f]{32}$")
        self.assertEqual({r["status"] for r in self.audit()},
                         {"done", "invalid_output", "failed", "result_too_large"})

    async def test_the_reply_is_what_the_record_and_result_keep(self):
        reply = await self.ask("json3")
        self.assertEqual(self.invoker.result(ME, reply["call"]), reply)
        self.assertEqual(await self.invoker.wait(ME, reply["call"]), reply)
        self.assertEqual(self.invoker.status(ME, reply["call"])["reply"], reply)
        row = self.store.call_find("me@here", reply["call"])
        self.assertEqual((row["status"], row["code"], json.loads(row["answer"])), ("failed", 3, reply))


class Flood(Base):
    async def test_a_flood_is_killed_with_the_code_limit_and_the_log_keeps_the_newest(self):
        self.offer(methods(flood={"timeout": 60}),
                   "def m_flood():\n    while True:\n        sys.stdout.write('0123456789abcdef\\n' * 4096)\n        sys.stdout.flush()\n")
        with mock.patch.object(invoke, "MAX_OUTPUT", 3 << 20):
            reply = await self.call("flood")
        self.assertEqual(self.code(reply), "limit")
        self.assertIn("more than", reply["error"]["message"])
        log = self.log(reply)
        self.assertLessEqual(log.stat().st_size, invoke.COMPACT + 65536)
        view = self.invoker.status(ME, reply["call"], logs=True)
        self.assertTrue(view["log_truncated"])
        self.assertLessEqual(len(view["log"]), invoke.LOG)
        self.assertEqual(set(view["log"].split("\n")[1:-1]), {"0123456789abcdef"})
        self.assertFalse(alive(self.pid(reply)))
        self.assertEqual(view["reply"], reply)


class Callers(Base):
    async def test_a_local_interface_answers_nobody_else_and_says_nothing_about_why(self):
        self.offer(methods(go={}), "def m_go():\n    print('1')\n", callers="local")
        self.assertTrue((await self.call("go"))["ok"])
        self.assertTrue((await self.call("go", caller=HUMAN))["ok"])
        gone = await self.call("go", caller=OTHER)
        missing = await self.call("nothing")
        nowhere = self.shaped(await self.invoker.call(ME, "nowhere", "go", {}))
        for reply in (gone, missing, nowhere):
            self.assertEqual((reply["ok"], self.code(reply)), (False, "refused"))
        self.assertEqual(gone["error"]["message"], missing["error"]["message"])
        self.assertEqual(gone["error"]["message"], nowhere["error"]["message"])
        self.assertEqual([r["verdict"] for r in self.audit()][2:],
                         ["refused: not allowed: Only callers on this computer may use it.", "refused: no such interface or method",
                          "refused: no such interface or method"])
        self.assertEqual(self.audit()[2]["caller"], "other@laptop")

    async def test_linked_hosts_agents_and_human(self):
        command = self.offer(methods(go={}), "def m_go():\n    print('1')\n")
        cases = [("linked", (True, True, True)), ({"hosts": ["laptop"]}, (False, True, False)),
                 ({"agents": ["oth*"]}, (False, True, False)), ({"hosts": ["laptop"], "agents": ["zzz*"]}, (False, False, False)),
                 ({"human": True}, (False, False, True))]
        for rule, expected in cases:
            self.offer(None, callers=rule, command=command)
            for who, allowed in zip((ME, OTHER, HUMAN), expected):
                reply = await self.call("go", caller=who)
                self.assertEqual(reply["ok"], allowed, (rule, who))
                if not allowed:
                    self.assertEqual(self.code(reply), "refused")

    async def test_the_rule_counts_again_right_before_the_process_starts(self):
        command = self.offer(methods(go={}), "def m_go():\n    open(os.path.join(request()['vars']['dir'], 'started'), 'w')\n")
        strict = load({"mesh": {"interfaces": [{"command": command, "vars": {"dir": str(self.dir)}}]}})
        calls = []

        def getter():
            calls.append(1)
            return self.catalog if len(calls) == 1 else strict

        self.invoker.catalog = getter
        reply = await self.call("go", caller=OTHER)
        self.assertEqual((self.code(reply), reply["error"]["message"]), ("refused", "The caller may not call this method any more."))
        self.assertFalse((self.dir / "started").exists())

    async def test_config_errors_keep_the_other_interfaces_alive_and_reload_follows_the_files(self):
        def tool(name, text, more=""):
            body = f"def m_go():\n    print({json.dumps(text)!r})\n{more}"
            command = write_tool(self.files, {"go": {}, **({"more": {}} if more else {})}, body, name=name, file=f"{name}.py")
            self.touch(command)
            return command

        demo, other = tool("demo", "one"), tool("other", "two")
        self.config = {"mesh": {"interfaces": [{"command": demo, "callers": "linked"},
                                               {"command": [str(self.files / "gone")]}, {"command": other, "callers": "linked"}]}}
        self.catalog = load(self.config)
        self.invoker = Invoker(self.store, self.mesh, HERE, self.getter, self.told)
        self.assertEqual(len(self.catalog.errors), 1)
        self.assertEqual((await self.call("go"))["result"], "one")
        self.assertEqual((await self.invoker.call(ME, "other", "go", {}))["result"], "two")
        tool("demo", "changed", "def m_more():\n    print('1')\n")
        self.assertEqual((await self.call("go"))["result"], "changed")
        self.assertTrue((await self.call("more"))["ok"])
        write_script(self.files, "demo.py", "import sys\nsys.exit(1)\n")
        self.touch(demo)
        self.assertEqual(self.code(await self.call("go")), "refused")
        self.assertEqual((await self.invoker.call(ME, "other", "go", {}))["result"], "two")
        self.assertEqual(len(self.getter().errors), 2)


class Limits(Base):
    async def test_max_running_refuses_and_does_not_queue(self):
        self.offer(methods(nap={"max_running": 2}, other={}), NAP)
        first, second = (self.invoker.accept(ME, "demo", "nap", {}) for _ in range(2))
        self.assertEqual((first["status"], second["status"]), ("running", "running"))
        third = self.invoker.accept(ME, "demo", "nap", {})
        self.assertEqual(third["status"], "refused")
        self.assertIn("demo.nap is running 2 calls already", third["reply"]["error"]["message"])
        self.assertEqual(self.invoker.accept(ME, "demo", "other", {})["status"], "running")
        view = await self.invoker.cancel(ME, first["call"])
        self.assertEqual(view["status"], "cancelled")
        self.assertEqual(self.invoker.accept(ME, "demo", "nap", {})["status"], "running")
        self.assertEqual(self.audit()[2]["verdict"], "refused: method busy")

    async def test_sixteen_calls_per_computer(self):
        self.offer(methods(nap={"max_running": 8}, nap2={"max_running": 8}), NAP)
        with mock.patch.object(invoke, "MAX_JOBS", 3):
            for _ in range(2):
                self.assertEqual(self.invoker.accept(ME, "demo", "nap", {})["status"], "running")
            self.assertEqual(self.invoker.accept(ME, "demo", "nap2", {})["status"], "running")
            fourth = self.invoker.accept(ME, "demo", "nap2", {})
        self.assertEqual(fourth["status"], "refused")
        self.assertIn("3 calls already", fourth["reply"]["error"]["message"])

    async def test_per_hour_rate_limit_counts_allowed_calls_across_callers(self):
        self.offer(methods(go={}), "def m_go():\n    print('1')\n", max_per_hour=3)
        await self.call("go")
        await self.call("go", caller=OTHER)
        self.assertEqual(self.code(await self.call("go", {"x": 1})), "refused")
        await self.call("go", caller=HUMAN)
        reply = await self.call("go")
        self.assertEqual(self.code(reply), "refused")
        self.assertIn("demo has taken 3 calls in the last hour", reply["error"]["message"])
        self.store.db.execute("UPDATE calls SET created=created-3700")
        self.assertTrue((await self.call("go"))["ok"])


class Retries(Base):
    async def test_the_same_id_with_the_same_arguments_returns_the_first_reply(self):
        self.offer(methods(count={"params": {"n": {"type": "integer", "default": 1}}}), COUNT)
        first = await self.call("count", {"n": 1}, call_id="try-1")
        again = await self.call("count", {"n": 1}, call_id="try-1")
        self.assertEqual(first, again)
        self.assertEqual(first["call"], "try-1")
        self.assertEqual((self.dir / "count").read_text(), "x\n")
        other = await self.call("count", {"n": 2}, call_id="try-1")
        self.assertEqual(self.code(other), "refused")
        self.assertIn("belongs to another request", other["error"]["message"])
        other = await self.call("count", {"n": 1}, caller=OTHER, call_id="try-1")
        self.assertNotEqual(other["result"], first["result"])
        self.assertEqual((self.dir / "count").read_text(), "x\nx\n")
        self.assertEqual([r["verdict"] for r in self.audit()],
                         ["allowed", "repeat", "refused: call ID in use", "allowed"])

    async def test_accept_answers_a_repeat_with_the_recorded_state_and_never_starts_a_second_process(self):
        self.offer(methods(nap={}), COUNT)
        first = self.invoker.accept(ME, "demo", "nap", {}, "job-1")
        again = self.invoker.accept(ME, "demo", "nap", {}, "job-1")
        self.assertEqual((first["status"], first["new"], first["call"]), ("running", True, "job-1"))
        self.assertEqual((again["status"], again["new"], again["call"]), ("running", False, "job-1"))
        await until(lambda: (self.dir / "count").exists())
        self.assertEqual((self.dir / "count").read_text(), "x\n")
        view = await self.invoker.cancel(ME, "job-1")
        self.assertEqual(view["status"], "cancelled")
        ended = self.invoker.accept(ME, "demo", "nap", {}, "job-1")
        self.assertEqual((ended["status"], ended["new"], ended["reply"]["error"]["code"]), ("finished", False, "cancelled"))
        self.assertEqual(ended["reply"], view["reply"])
        self.assertEqual((self.dir / "count").read_text(), "x\n")

    async def test_a_repeat_after_the_end_returns_the_final_reply_and_a_revoked_caller_gets_nothing(self):
        command = self.offer(methods(go={}), COUNT)
        first = await self.call("go", call_id="late-1")
        again = self.invoker.accept(ME, "demo", "go", {}, "late-1")
        self.assertEqual((again["status"], again["reply"]), ("finished", first))
        self.offer(None, callers="local", command=command)
        refused = self.invoker.accept(OTHER, "demo", "go", {}, "late-1")
        self.assertEqual(refused["status"], "refused")
        self.assertNotIn("result", refused["reply"])

    async def test_a_waiter_that_gives_up_does_not_stop_the_call_and_another_can_wait_for_the_reply(self):
        self.offer(methods(go={}), "def m_go():\n    time.sleep(0.5)\n    print('7')\n")
        ack = self.invoker.accept(ME, "demo", "go", {}, "wait-1")
        waiter = asyncio.ensure_future(self.invoker.wait(ME, "wait-1"))
        await asyncio.sleep(0.1)
        waiter.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await waiter
        self.assertEqual(ack["status"], "running")
        reply = await self.invoker.wait(ME, "wait-1")
        self.assertEqual((reply["ok"], reply["result"]), (True, 7))
        self.assertEqual(await self.invoker.wait(ME, "wait-1"), reply)

    async def test_call_ids_are_plain(self):
        self.offer(methods(go={}), "def m_go():\n    print('1')\n")
        for bad in ("", "a b", "../x", "-x", "x" * 64, 5, "a\n"):
            reply = await self.call("go", call_id=bad)
            self.assertEqual(self.code(reply), "refused", bad)
            self.assertEqual(reply["call"], "")
        self.assertEqual(list(self.dir.iterdir()), [])

    async def test_the_ids_of_two_callers_do_not_meet(self):
        self.offer(methods(go={}), COUNT)
        mine = await self.call("go", call_id="same")
        theirs = await self.call("go", caller=OTHER, call_id="same")
        self.assertEqual((mine["result"], theirs["result"]), ("done", "done"))
        self.assertEqual(self.invoker.result(OTHER, "same")["call"], "same")
        with self.assertRaises(Refused):
            self.invoker.result({"address": "third@laptop", "host": "laptop", "agent": "third"}, "same")


class Reading(Base):
    async def test_status_shows_the_state_the_tail_and_the_logs_and_result_the_reply(self):
        self.offer(methods(work={}),
                   "def m_work():\n    print('one', flush=True)\n    time.sleep(0.4)\n    print(json.dumps({'two': 2}), flush=True)\n"
                   "    print('three', file=sys.stderr)\n")
        ack = self.invoker.accept(ME, "demo", "work", {})
        call = ack["call"]
        self.assertEqual(self.invoker.result(ME, call), {"call": call, "interface": "demo", "method": "work", "status": "running"})
        view = self.invoker.status(ME, call)
        self.assertEqual((view["status"], view["interface"], view["method"], view["call"], view["host"]), ("running", "demo", "work", call, "here"))
        self.assertNotIn("reply", view)
        reply = await self.invoker.wait(ME, call)
        self.assertEqual(self.code(reply), "invalid_output")
        view = self.invoker.status(ME, call)
        self.assertEqual((view["status"], view["reply"]), ("invalid_output", reply))
        self.assertEqual(sorted(view["tail"]), ['one', 'three', '{"two": 2}'])
        logs = self.invoker.status(ME, call, logs=True)
        self.assertEqual(sorted(logs["log"].split("\n")[:-1]), ['one', 'three', '{"two": 2}'])
        self.assertFalse(logs["log_truncated"])
        self.assertEqual(self.invoker.result(ME, call), reply)

    async def test_only_the_caller_the_user_and_nobody_else_may_read(self):
        self.offer(methods(go={}), "def m_go():\n    print('1')\n")
        reply = await self.call("go")
        call = reply["call"]
        for bad in (OTHER, {"address": "x@here", "host": "here", "agent": "x"}, None, {}):
            for read in (self.invoker.status, self.invoker.result):
                with self.assertRaises(Refused) as caught:
                    read(bad, call)
                self.assertEqual(str(caught.exception), "No such call.")
            with self.assertRaises(Refused):
                await self.invoker.cancel(bad, call)
            with self.assertRaises(Refused):
                await self.invoker.wait(bad, call)
        self.assertEqual(self.invoker.result(HUMAN, call), reply)
        self.assertEqual(self.invoker.status({"human": True, "host": "here"}, call)["call"], call)

    async def test_a_user_of_another_computer_reads_only_what_the_interface_lets_that_user_call(self):
        command = self.offer(methods(go={}), "def m_go():\n    print('1')\n", callers="linked")
        reply = await self.call("go")
        far = {"human": True, "host": "laptop"}
        self.assertEqual(self.invoker.result(far, reply["call"]), reply)
        self.offer(None, callers="local", command=command)
        with self.assertRaises(Refused):
            self.invoker.result(far, reply["call"])
        self.assertEqual(self.invoker.result(HUMAN, reply["call"]), reply)
        own = await self.call("go", caller=far)
        self.assertEqual(self.code(own), "refused")

    async def test_call_ids_are_checked_when_reading(self):
        self.offer(methods(go={}), "def m_go():\n    print('1')\n")
        for bad in ("../x", "", "a" * 70, None, 5, "nothing-here"):
            for read in (self.invoker.status, self.invoker.result):
                with self.assertRaises(Refused):
                    read(HUMAN, bad)
            with self.assertRaises(Refused):
                await self.invoker.cancel(HUMAN, bad)
            with self.assertRaises(Refused):
                await self.invoker.wait(HUMAN, bad)

    async def test_a_refused_call_cannot_be_read_as_a_call(self):
        self.offer(methods(go={}), "def m_go():\n    print('1')\n")
        reply = await self.call("go", {"x": 1}, call_id="no-1")
        self.assertEqual(self.code(reply), "refused")
        with self.assertRaises(Refused):
            self.invoker.status(ME, "no-1")


class Cancelling(Base):
    async def test_cancel_kills_the_group_and_the_reply_says_cancelled(self):
        self.offer(methods(stubborn={}), STUBBORN, max_per_hour=100)
        ack = self.invoker.accept(ME, "demo", "stubborn", {})
        waiter = asyncio.ensure_future(self.invoker.wait(ME, ack["call"]))
        await until(lambda: (self.dir / "child.pid").exists())
        child = int((self.dir / "child.pid").read_text())
        for bad in (OTHER, {"address": "x@here", "host": "here", "agent": "x"}):
            with self.assertRaises(Refused):
                await self.invoker.cancel(bad, ack["call"])
        self.assertTrue(alive(child))
        view = await self.invoker.cancel(ME, ack["call"])
        self.assertEqual(view["status"], "cancelled")
        self.assertEqual(view["reply"]["error"], {"code": "cancelled", "message": "Cancelled."})
        self.assertEqual(self.shaped(await waiter), view["reply"])
        await until(lambda: not alive(child))
        again = await self.invoker.cancel(ME, ack["call"])
        self.assertEqual(again["status"], "cancelled")
        second = self.invoker.accept(ME, "demo", "stubborn", {})
        view = await self.invoker.cancel(HUMAN, second["call"])
        self.assertEqual(view["status"], "cancelled")
        self.assertEqual(self.invoker.status({"human": True, "host": "laptop"}, second["call"])["status"], "cancelled")

    async def test_a_timeout_is_a_state(self):
        self.offer(methods(nap={"timeout": 1}), "def m_nap():\n    time.sleep(30)\n")
        ack = self.invoker.accept(ME, "demo", "nap", {})
        reply = await self.invoker.wait(ME, ack["call"])
        self.assertEqual(self.code(reply), "timeout")
        self.assertEqual(self.invoker.status(ME, ack["call"])["status"], "timeout")


class Restarts(Base):
    def orphan(self, argv, recorded=None):
        proc = subprocess.Popen(argv, start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(lambda: (proc.poll() is None) and (proc.kill(), proc.wait()))
        ident = "%032x" % (proc.pid + 1)
        seq = self.store.call_add("me@here", "orphan-1", "d", "demo", "go", "{}", "allowed", ident, "running")
        self.store.job_add(ident, seq, "orphan-1", "me@here", ME, "demo", "go", recorded or argv, True)
        self.store.job_set(ident, pid=proc.pid)
        (self.mesh / "jobs" / ident).mkdir(parents=True)
        (self.mesh / "jobs" / ident / "log").write_text("before the crash\n")
        return proc, ident

    async def test_a_call_that_was_running_is_lost_and_its_caller_is_told_once(self):
        self.offer(methods(go={}), "def m_go():\n    pass\n")
        proc, ident = self.orphan(["sleep", "300"])
        restarted = Invoker(self.store, self.mesh, HERE, self.getter, self.told)
        self.assertEqual(proc.wait(timeout=5), -9)
        view = restarted.status(ME, "orphan-1")
        self.assertEqual((view["status"], view["tail"]), ("lost", ["before the crash"]))
        self.assertEqual(self.lost, [])
        await restarted.housekeeping()
        await restarted.housekeeping()
        [(who, reply)] = self.lost
        self.assertEqual(who["address"], "me@here")
        self.assertEqual((reply["ok"], reply["error"]["code"], reply["call"], reply["interface"], reply["method"]),
                         (False, "lost", "orphan-1", "demo", "go"))
        self.shaped(reply)
        self.assertEqual(restarted.result(ME, "orphan-1"), reply)
        self.assertEqual(view["reply"], reply)
        self.assertEqual(self.audit()[0]["status"], "lost")

    async def test_a_broken_hook_does_not_hurt(self):
        self.offer(methods(go={}), "def m_go():\n    pass\n")
        self.orphan(["sleep", "300"])

        def broken(who, reply):
            raise RuntimeError("no mail today")

        restarted = Invoker(self.store, self.mesh, HERE, self.getter, broken)
        with self.assertLogs(level="ERROR") as logged:
            await restarted.housekeeping()
        self.assertIn("notification failed", logged.output[0])
        await Invoker(self.store, self.mesh, HERE, self.getter, None).housekeeping()

    async def test_a_clean_stop_leaves_the_call_recorded_and_the_next_start_reports_it_lost(self):
        self.offer(methods(nap={}), "def m_nap():\n    time.sleep(30)\n")
        ack = self.invoker.accept(ME, "demo", "nap", {}, "stop-1")
        await until(lambda: self.pid(ack))
        pid = self.pid(ack)
        waiter = asyncio.ensure_future(self.invoker.wait(ME, "stop-1"))
        await self.invoker.shutdown()
        await until(lambda: not alive(pid))
        self.assertEqual(self.code(await waiter), "lost")
        self.assertEqual(self.store.job_get(self.store.call_find("me@here", "stop-1")["job"])["status"], "running")
        restarted = Invoker(self.store, self.mesh, HERE, self.getter, self.told)
        await restarted.housekeeping()
        [(_, reply)] = self.lost
        self.assertEqual((reply["call"], reply["error"]["code"]), ("stop-1", "lost"))
        self.assertEqual(restarted.result(ME, "stop-1"), reply)

    async def test_a_script_tool_is_recognised_after_a_crash_by_the_command_line_it_really_had(self):
        body = ("#!%s\nimport sys, time\nif sys.argv[1:] == ['--schema']:\n    import json\n"
                "    print(json.dumps({'protocol': 1, 'interface': 'demo', 'methods': {'nap': {}}}))\nelse:\n    time.sleep(60)\n"
                % sys.executable)
        path = Path(write_script(self.files, "napper", body))
        path.chmod(0o755)
        self.offer(None, command=[str(path)])
        ack = self.invoker.accept(ME, "demo", "nap", {})
        await until(lambda: self.pid(ack))
        row = self.store.job_get(self.store.call_find("me@here", ack["call"])["job"])
        recorded = json.loads(row["argv"])
        self.assertEqual(recorded[-3:], [str(path), "--call", "nap"])
        self.assertNotEqual(recorded, [str(path), "--call", "nap"])
        self.assertEqual(recorded, [os.fsdecode(p) for p in Path(f"/proc/{row['pid']}/cmdline").read_bytes().split(b"\0")[:-1]])
        invoke.sweep_orphan(row["pid"], recorded)
        await until(lambda: not alive(row["pid"]))

    async def test_a_repeat_after_a_crash_never_starts_a_second_process(self):
        self.offer(methods(go={}), "def m_go():\n    open(os.path.join(request()['vars']['dir'], 'count'), 'a').write('x')\n    print('1')\n")
        digest = invoke.digest(["demo", "go", {}])
        seq = self.store.call_add("me@here", "crash-1", digest, "demo", "go", "{}", "allowed", "f" * 32, "running")
        self.store.job_add("f" * 32, seq, "crash-1", "me@here", ME, "demo", "go", ["sh"], True)
        restarted = Invoker(self.store, self.mesh, HERE, self.getter, self.told)
        ack = restarted.accept(ME, "demo", "go", {}, "crash-1")
        self.assertEqual((ack["status"], ack["new"], ack["reply"]["error"]["code"], ack["reply"]["call"]),
                         ("finished", False, "lost", "crash-1"))
        self.assertIn("daemon stopped", ack["reply"]["error"]["message"])
        self.assertEqual((await restarted.call(ME, "demo", "go", {}, "crash-1"))["error"]["code"], "lost")
        self.assertFalse((self.dir / "count").exists())

    async def test_a_process_that_is_not_the_recorded_program_is_left_alone(self):
        self.offer(methods(go={}), "def m_go():\n    pass\n")
        proc, ident = self.orphan(["sleep", "301"], recorded=["sleep", "300"])
        Invoker(self.store, self.mesh, HERE, self.getter, self.told)
        await asyncio.sleep(0.2)
        self.assertIsNone(proc.poll())
        self.assertEqual(self.store.job_get(ident)["status"], "lost")

    async def test_a_process_that_is_not_its_own_group_leader_is_left_alone(self):
        proc = subprocess.Popen(["sleep", "302"])
        self.addCleanup(lambda: (proc.kill(), proc.wait()))
        invoke.sweep_orphan(proc.pid, ["sleep", "302"])
        await asyncio.sleep(0.2)
        self.assertIsNone(proc.poll())
        for odd in (0, 1, -5, None, "7"):
            invoke.sweep_orphan(odd, ["x"])

    async def test_housekeeping_forgets_after_seven_days_and_clears_what_a_crash_left(self):
        self.offer(methods(go={}), "def m_go():\n    print('1')\n")
        old = await self.call("go")
        new = await self.call("go")
        old_job = self.store.call_find("me@here", old["call"])["job"]
        new_job = self.store.call_find("me@here", new["call"])["job"]
        with self.store.db:
            self.store.db.execute("UPDATE calls SET created=created-?", (8 * 86400,))
            self.store.db.execute("UPDATE jobs SET created=created-8*86400 WHERE id=?", (old_job,))
            self.store.db.execute("UPDATE calls SET created=created+8*86400 WHERE job=?", (new_job,))
        stray = self.mesh / "jobs" / ("a" * 32)
        stray.mkdir()
        os.utime(stray, (time.time() - 7200,) * 2)
        fresh = self.mesh / "jobs" / ("b" * 32)
        fresh.mkdir()
        (self.mesh / "jobs" / "notes").mkdir()
        await self.invoker.housekeeping()
        self.assertEqual([r["job"] for r in self.audit()], [new_job])
        self.assertFalse((self.mesh / "jobs" / old_job).exists())
        self.assertTrue((self.mesh / "jobs" / new_job).exists())
        self.assertFalse(stray.exists())
        self.assertTrue(fresh.exists() and (self.mesh / "jobs" / "notes").exists())
        with self.assertRaises(Refused):
            self.invoker.status(ME, old["call"])


class Records(Base):
    async def test_calls_can_be_narrowed(self):
        self.offer(methods(go={}), "def m_go():\n    print('1')\n")
        await self.call("go")
        middle = time.time()
        await asyncio.sleep(0.02)
        await self.call("go", caller=OTHER)
        await self.call("nothing", caller=HUMAN)
        self.assertEqual([r["caller"] for r in self.audit()], ["me@here", "other@laptop", "human"])
        self.assertEqual([r["caller"] for r in self.audit(since=middle)], ["other@laptop", "human"])
        self.assertEqual([r["caller"] for r in self.audit(caller="me@here")], ["me@here"])
        self.assertEqual(len(self.audit(interface="demo")), 3)
        self.assertEqual(self.audit(interface="nothing"), [])
        self.assertEqual([r["caller"] for r in self.audit(interface="demo", limit=2)], ["other@laptop", "human"])

    async def test_only_the_last_two_hundred_are_listed(self):
        self.offer(methods(go={}), "def m_go():\n    pass\n")
        for n in range(203):
            self.store.call_add("me@here", f"r{n}", "d", "demo", "go", "{}", "repeat")
        rows = self.audit()
        self.assertEqual((len(rows), rows[0]["id"], rows[-1]["id"]), (200, "r3", "r202"))
        self.assertEqual(len(self.audit(limit=5000)), 200)

    async def test_a_human_from_another_computer_is_named_with_its_computer(self):
        self.offer(methods(go={}), "def m_go():\n    print(json.dumps(request()['caller']))\n", callers={"human": True})
        reply = await self.call("go", caller={"human": True, "host": "Laptop"})
        self.assertEqual(self.audit()[0]["caller"], "human@laptop")
        self.assertEqual(reply["result"], {"address": "human@laptop", "host": "laptop", "human": True})

    async def test_the_caller_is_kept_as_plain_json_for_the_lost_hook(self):
        self.offer(methods(go={}), "def m_go():\n    pass\n")
        ack = self.invoker.accept({**ME, "token": "never kept"}, "demo", "go", {})
        job = self.store.job_get(self.store.call_find("me@here", ack["call"])["job"])
        self.assertEqual(json.loads(job["who"]), {"address": "me@here", "host": "here", "agent": "me", "human": False})


class Examples(Base):
    """The example tools of plugins/mesh/interfaces, run for real through the invoker."""

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.share = self.root / "share"
        (self.share / "sub").mkdir(parents=True)
        (self.share / "a.txt").write_text("hello")
        (self.root / "outside").mkdir()
        (self.share / "link").symlink_to(self.root / "outside")
        self.config = {"mesh": {"interfaces": [
            {"command": str(EXAMPLES / "files"), "callers": "linked", "vars": {"dir": str(self.share)}},
            {"command": str(EXAMPLES / "downloads"), "callers": "linked", "vars": {"dir": str(self.dir / "dl")}}]}}
        self.catalog = load(self.config)
        self.assertEqual(self.catalog.errors, [])
        self.invoker = Invoker(self.store, self.mesh, HERE, self.getter, self.told)

    async def run_tool(self, interface, method, params=None):
        return self.shaped(await self.invoker.call(ME, interface, method, params or {}))

    async def test_files_speaks_the_json_contract(self):
        reply = await self.run_tool("files", "list")
        self.assertEqual((reply["ok"], reply["result"]), (True, ["a.txt", "link/", "sub/"]))
        reply = await self.run_tool("files", "stat", {"file": "a.txt"})
        self.assertEqual((reply["result"]["name"], reply["result"]["size"], reply["result"]["type"]), ("a.txt", 5, "file"))
        self.assertEqual((await self.run_tool("files", "list", {"folder": "sub"}))["result"], [])

    async def test_files_fails_with_exit_1_and_a_json_message(self):
        for bad in ("../outside", "link", "nothing.txt", "a.txt/../../outside"):
            reply = await self.run_tool("files", "stat", {"file": bad})
            self.assertEqual((reply["ok"], self.code(reply), reply["exit"]), (False, "failed", 1), bad)
            self.assertEqual(reply["error"]["detail"], {"message": reply["error"]["message"]})
            self.assertTrue(reply["error"]["message"])
            self.assertIn("error:", self.log(reply).read_text())
        self.assertEqual((await self.run_tool("files", "stat", {"file": "a.txt/../../outside"}))["error"]["message"],
                         "the path leaves the shared folder")

    async def test_downloads_lists_and_refuses_what_the_schema_refuses(self):
        self.assertEqual((await self.run_tool("downloads", "list"))["result"], [])
        for params in ({"url": "ftp://example.org/x", "name": "x"}, {"url": "https://example.org/x", "name": "../x"},
                       {"url": "https://example.org/x", "name": "-rf"}):
            self.assertEqual(self.code(await self.run_tool("downloads", "fetch", params)), "refused", params)

    async def test_downloads_fetches_and_says_what_it_saved(self):
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.send_header("Content-Length", "11")
                self.end_headers()
                self.wfile.write(b"hello world")

            def log_message(self, *args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        url = f"http://127.0.0.1:{server.server_address[1]}/a.bin"
        reply = await self.run_tool("downloads", "fetch", {"url": url, "name": "a.bin"})
        self.assertEqual((reply["ok"], reply["result"]), (True, {"saved": "a.bin", "bytes": 11}))
        self.assertEqual((self.dir / "dl" / "a.bin").read_bytes(), b"hello world")
        self.assertEqual((await self.run_tool("downloads", "list"))["result"], ["a.bin"])
        reply = await self.run_tool("downloads", "fetch", {"url": url, "name": "a.bin"})
        self.assertEqual((reply["ok"], self.code(reply), reply["exit"]), (False, "failed", 1))
        self.assertEqual(reply["error"]["message"], "a.bin exists already")
        self.assertEqual(reply["error"]["detail"], {"message": "a.bin exists already"})
        self.assertEqual([p.name for p in (self.dir / "dl").iterdir()], ["a.bin"])

    async def test_downloads_refuses_a_fetch_that_cannot_connect_with_a_message(self):
        reply = await self.run_tool("downloads", "fetch", {"url": "http://127.0.0.1:9/x", "name": "x"})
        self.assertEqual((reply["ok"], self.code(reply), reply["exit"]), (False, "failed", 1))
        self.assertIn("download failed", reply["error"]["message"])
        self.assertEqual(list((self.dir / "dl").iterdir()), [])


if __name__ == "__main__":
    unittest.main()
