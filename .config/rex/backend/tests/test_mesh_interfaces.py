"""Mesh interfaces: the tools and their schemas, the config.yaml entries, caller rules, parameters and the payload of a call."""
import json
import os
import stat
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.path.insert(0, str(Path(__file__).resolve().parent))
from mesh_tool import write_script, write_tool  # noqa: E402
from rexbackend import settings  # noqa: E402
from rexbackend.mesh import Refused, interfaces  # noqa: E402
from rexbackend.mesh.interfaces import InterfaceError, caller_key, check_tool, load  # noqa: E402

EXAMPLES = Path(__file__).resolve().parents[2] / "plugins/mesh/interfaces"
HERE = "here"
GO = {"go": {"description": "Go"}}


def agent(name, host="laptop"):
    return {"address": f"{name}@{host}", "host": host, "agent": name, "human": False}


HUMAN = {"human": True}


class Base(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.home = Path(folder.name).resolve()
        patch = mock.patch.dict(os.environ, {"HOME": str(self.home), "DOTFILES_CONFIG": str(self.home / "config.yaml"),
                                             "DAEMON_SECRET": "leak"})
        patch.start()
        self.addCleanup(patch.stop)
        self.files = self.home / "files"
        self.files.mkdir()

    def tool(self, methods=None, **fields):
        return write_tool(self.files, GO if methods is None else methods, **fields)

    def script(self, body, name="evil.py"):
        return [sys.executable, write_script(self.files, name, body)]

    def entries(self, *entries):
        return load({"mesh": {"interfaces": list(entries)}})

    def catalog(self, command=None, **entry):
        found = self.entries({"command": command or self.tool(), **entry})
        self.assertEqual(found.errors, [])
        return found

    def go(self, entry=None, **spec):
        spec.setdefault("description", "Go")
        return self.catalog(self.tool({"go": spec}), **(entry or {})).find("demo", "go")

    def problem(self, command, **entry):
        [error] = self.entries({"command": command, **entry}).errors
        return error["error"]


class Examples(Base):
    def test_the_example_tools_are_executable_and_load_and_describe_themselves(self):
        for name in ("downloads", "files"):
            self.assertTrue(os.stat(EXAMPLES / name).st_mode & stat.S_IXUSR, name)
        config = {"mesh": {"interfaces": [
            {"command": str(EXAMPLES / "downloads"), "callers": "linked", "vars": {"dir": "~/Downloads/mesh"}},
            {"command": [str(EXAMPLES / "files")], "vars": {"dir": "/tmp"}}]}}
        catalog = load(config)
        self.assertEqual(catalog.errors, [])
        self.assertEqual(catalog.names(), ["downloads", "files"])
        self.assertEqual(catalog.summary(), [{"name": "downloads", "description": "Download files onto this computer", "methods": 2}])
        self.assertEqual([i["name"] for i in catalog.summary(remote=False)], ["downloads", "files"])
        fetch = catalog.find("downloads", "fetch")
        self.assertEqual((fetch.timeout, fetch.max_running), (3600, 1))
        self.assertEqual(catalog.find("downloads", "list").timeout, 10)
        for method in (fetch, catalog.find("downloads", "list"), catalog.find("files", "stat")):
            self.assertFalse({"mode", "result", "ok_codes", "notify"} & set(method.public(local=True)))
        self.assertEqual(fetch.validate({"url": "https://example.org/a.iso", "name": "a.iso"}),
                         {"url": "https://example.org/a.iso", "name": "a.iso"})
        self.assertEqual(catalog.interface("downloads").vars["dir"], str(self.home / "Downloads/mesh"))
        self.assertEqual(check_tool(str(EXAMPLES / "files"))["interface"]["vars"], ["dir"])

    def test_the_public_catalog_holds_no_command_no_variable_no_folder_and_no_rule(self):
        catalog = load({"mesh": {"interfaces": [
            {"command": str(EXAMPLES / "downloads"), "callers": "linked", "vars": {"dir": "/secret/place"}},
            {"command": str(EXAMPLES / "files"), "callers": "linked", "vars": {"dir": "/secret/other"}}]}})
        text = json.dumps(catalog.public())
        for hidden in ("/secret", "linked", "command", '"vars"', str(EXAMPLES), "callers", "ok_codes", "notify", "plugins",
                       "direct", '"mode"', '"result"'):
            self.assertNotIn(hidden, text, hidden)
        local = json.dumps(catalog.describe_local())
        for shown in (str(EXAMPLES / "downloads"), "linked", '"direct": false', '"vars": ["dir"]'):
            self.assertIn(shown, local)
        self.assertNotIn("/secret", local)

    def test_a_local_interface_is_not_in_what_others_see(self):
        catalog = load({"mesh": {"interfaces": [{"command": str(EXAMPLES / "files"), "vars": {"dir": "/tmp"}}]}})
        self.assertEqual((catalog.summary(), catalog.public()), ([], []))
        [local] = catalog.describe_local()
        self.assertEqual((local["command"], local["callers"], local["vars"]), ([str(EXAMPLES / "files")], "local", ["dir"]))


class Tools(Base):
    def test_a_bad_entry_is_left_out_and_the_others_stay(self):
        good = self.tool()
        odd = self.script('import json\nprint(json.dumps({"protocol": 1, "interface": "odd", "methods": {"go": {"surprise": 1}}}))\n')
        catalog = self.entries({"command": good}, {"command": str(self.files / "missing")}, {"command": odd}, "text",
                               {"callers": "linked"}, {"command": good, "colour": "red"}, {"command": 7}, {"command": []},
                               {"path": "old.yaml"})
        self.assertEqual(catalog.names(), ["demo"])
        self.assertEqual([e["entry"] for e in catalog.errors],
                         [str(self.files / "missing"), " ".join(odd), "mesh.interfaces[3]", "mesh.interfaces[4]",
                          " ".join(good), "mesh.interfaces[6]", "mesh.interfaces[7]", "mesh.interfaces[8]"])
        text = " | ".join(e["error"] for e in catalog.errors)
        for wanted in ("was not found", "method 'go': unknown field 'surprise'", "entry is a mapping", "needs a command",
                       "unknown field 'colour'", "up to 63 arguments"):
            self.assertIn(wanted, text)

    def test_the_tool_fails_in_every_way(self):
        cases = {
            "exit 1": ("import sys\nprint('partial')\nprint('no such database', file=sys.stderr)\nsys.exit(3)\n",
                       "--schema exited with code 3: no such database"),
            "crash": ("raise RuntimeError('boom')\n", "--schema exited with code 1: RuntimeError: boom"),
            "signal": ("import os, signal\nos.kill(os.getpid(), signal.SIGKILL)\n", "was ended by signal 9"),
            "silent": ("", "did not print one JSON object"),
            "text": ("print('hello')\n", "did not print one JSON object"),
            "list": ("print('[1, 2]')\n", "schema must be a JSON object"),
            "two": ('print("{}")\nprint("{}")\n', "did not print one JSON object"),
            "nan": ('print(\'{"protocol": 1, "interface": "x", "version": NaN}\')\n', "NaN is not JSON"),
            "duplicate": ('print(\'{"protocol": 1, "interface": "x", "interface": "y"}\')\n', "appears twice"),
            "bytes": ("import sys\nsys.stdout.buffer.write(b'\\xff\\xfe')\n", "did not print one JSON object"),
            "deep": ("print('[' * 100000)\n", "did not print one JSON object"),
        }
        for label, (body, wanted) in cases.items():
            self.assertIn(wanted, self.problem(self.script(body, f"case-{label.replace(' ', '')}.py")), label)

    def test_a_tool_that_hangs_is_killed_with_its_children(self):
        body = ("import os, subprocess, sys, time\n"
                "child = subprocess.Popen(['sleep', '300'])\n"
                "open(sys.argv[1], 'w').write(str(child.pid))\n"
                "time.sleep(300)\n")
        pidfile = self.files / "child.pid"
        command = self.script(body) + [str(pidfile)]
        started = time.monotonic()
        with mock.patch.object(interfaces, "SCHEMA_TIMEOUT", 0.7):
            message = self.problem(command)
        self.assertLess(time.monotonic() - started, 5)
        self.assertEqual(message, "--schema did not answer within 0.7 seconds")
        child = int(pidfile.read_text())
        for _ in range(100):
            try:
                os.kill(child, 0)
                state = Path(f"/proc/{child}/stat").read_text().rsplit(")", 1)[1].split()[0]
                if state == "Z":
                    break
            except (ProcessLookupError, FileNotFoundError):
                break
            time.sleep(0.05)
        else:
            self.fail("the child of the tool was left running")

    def test_a_tool_that_closes_its_output_and_then_exits_with_an_error_is_judged_by_its_exit(self):
        body = "import os, sys\nos.close(1)\nos.close(2)\nsys.exit(5)\n"
        self.assertEqual(self.problem(self.script(body)), "--schema exited with code 5")
        body = "import os, time\nos.close(1)\nos.close(2)\ntime.sleep(300)\n"
        started = time.monotonic()
        with mock.patch.object(interfaces, "SCHEMA_TIMEOUT", 0.5):
            self.assertEqual(self.problem(self.script(body, "quiet.py")), "--schema did not answer within 0.5 seconds")
        self.assertLess(time.monotonic() - started, 5)

    def test_a_tool_that_leaves_a_child_holding_the_pipe_does_not_hold_the_load(self):
        body = ("import json, os, subprocess, sys\n"
                "subprocess.Popen(['sleep', '300'])\n"
                "print(json.dumps({'protocol': 1, 'interface': 'demo', 'methods': {'go': {}}}))\n")
        started = time.monotonic()
        catalog = self.entries({"command": self.script(body)})
        self.assertLess(time.monotonic() - started, 5)
        self.assertEqual((catalog.names(), catalog.errors), (["demo"], []))

    def test_a_flood_of_output_is_cut_at_256_kib(self):
        body = "import sys\nwhile True:\n    sys.stdout.write('x' * 65536)\n    sys.stdout.flush()\n"
        started = time.monotonic()
        self.assertEqual(self.problem(self.script(body)), "--schema printed more than 256 KiB")
        self.assertLess(time.monotonic() - started, 5)
        pad = "x" * 300000
        body = f"import json\nprint(json.dumps({{'protocol': 1, 'interface': 'demo', 'description': '{pad}', 'methods': {{'go': {{}}}}}}))\n"
        self.assertIn("256 KiB", self.problem(self.script(body, "big.py")))

    def test_the_tool_gets_no_input_a_scratch_folder_and_a_minimal_environment(self):
        dump = self.files / "dump.json"
        body = ("import json, os, sys\n"
                "stdin = sys.stdin.read()\n"
                "open(sys.argv[1], 'w').write(json.dumps({'env': dict(os.environ), 'cwd': os.getcwd(), 'stdin': stdin,\n"
                "    'argv': sys.argv, 'files': os.listdir('.'), 'session': os.getsid(0) == os.getpid()}))\n"
                "print(json.dumps({'protocol': 1, 'interface': 'demo', 'methods': {'go': {}}}))\n")
        command = self.script(body) + [str(dump)]
        self.assertEqual(self.entries({"command": command}).errors, [])
        seen = json.loads(dump.read_text())
        self.assertEqual(sorted(k for k in seen["env"] if k not in ("PWD", "SHLVL", "_", "LC_CTYPE")),
                         ["HOME", "LANG", "PATH", "TMPDIR"])
        self.assertEqual(seen["env"]["HOME"], str(self.home))
        self.assertEqual((seen["stdin"], seen["files"], seen["session"]), ("", [], True))
        self.assertEqual(seen["argv"][-1], "--schema")
        self.assertNotEqual(seen["cwd"], os.getcwd())
        self.assertFalse(os.path.exists(seen["cwd"]))
        self.assertEqual(seen["env"]["TMPDIR"], seen["cwd"])

    def test_errors_name_the_method_and_the_parameter(self):
        command = self.tool({"go": {"params": {"n": {"type": "integer", "pattern": "x"}}}})
        self.assertEqual(self.problem(command), "interface 'demo', method 'go', parameter 'n': unknown field 'pattern' "
                                                "(expected default, description, max, min, required, type)")
        self.assertIn("parameter 'n': type must be one of", self.problem(self.tool({"go": {"params": {"n": {"type": "color"}}}})))
        self.assertIn("parameter 'n': expected an object", self.problem(self.tool({"go": {"params": {"n": "integer"}}})))

    def test_the_schema_itself_is_checked(self):
        fields = {"protocol": 1, "interface": "demo", "methods": GO}
        bad = [{"protocol": 2}, {"protocol": "1"}, {"protocol": True}, {"protocol": 1.0}, {"protocol": None},
               {"surprise": 1}, {"version": 0}, {"version": "1"}, {"vars": "dir"}, {"vars": ["a b"]}, {"vars": [5]},
               {"methods": []}, {"methods": {}}, {"methods": "go"}, {"interface": None}, {"description": "a\nb"},
               {"description": 5}]
        for change in bad:
            body = "import json\nprint(json.dumps(json.loads(%r)))\n" % json.dumps({**fields, **change})
            self.assertEqual(len(self.entries({"command": self.script(body)}).errors), 1, change)
        body = "import json\nprint(json.dumps(json.loads(%r)))\n" % json.dumps({k: v for k, v in fields.items() if k != "protocol"})
        self.assertIn("protocol must be 1", self.problem(self.script(body)))
        ok = "import json\nprint(json.dumps(json.loads(%r)))\n" % json.dumps({**fields, "vars": [], "description": "fine", "version": 3})
        self.assertEqual(self.entries({"command": self.script(ok)}).errors, [])

    def test_the_same_interface_twice_and_more_than_sixteen_are_refused(self):
        one, two = self.tool(file="one.py"), self.tool(file="two.py")
        catalog = self.entries({"command": one}, {"command": two})
        self.assertEqual(catalog.names(), ["demo"])
        self.assertEqual(catalog.errors, [{"entry": " ".join(two), "error": "the interface 'demo' is offered twice"}])
        commands = [write_tool(self.files, GO, name=f"n{n}", file=f"n{n}.py") for n in range(18)]
        catalog = self.entries(*({"command": c} for c in commands))
        self.assertEqual(len(catalog.names()), 16)
        self.assertEqual(len(catalog.errors), 2)
        self.assertIn("more than 16", catalog.errors[0]["error"])

    def test_a_variable_the_config_lacks_keeps_the_interface_out(self):
        command = self.tool(vars=["dir", "other"])
        self.assertEqual(self.problem(command, vars={"dir": "/x"}), "config.yaml entry: variable other is not set: add it under vars")
        self.assertEqual(self.entries({"command": command, "vars": {"dir": "/x", "other": 3}}).errors, [])
        self.assertIn("variable dir, other", self.problem(command))
        extra = self.entries({"command": command, "vars": {"dir": "/x", "other": 1, "spare": 2}})
        self.assertEqual(extra.errors, [])

    def test_the_offered_methods_can_be_a_subset(self):
        command = self.tool({"a": {}, "b": {}})
        catalog = self.entries({"command": command, "methods": ["b"]})
        self.assertEqual(catalog.summary(remote=False)[0]["methods"], 1)
        self.assertEqual(catalog.find("demo", "b").name, "b")
        with self.assertRaises(InterfaceError):
            catalog.find("demo", "a")
        self.assertIn("names c, which demo does not have", self.problem(command, methods=["c"]))

    def test_name_rules(self):
        for bad in ("Demo", "-demo", "de mo", "d" * 33, "", "d\u00e9mo", "de.mo"):
            self.assertEqual(len(self.entries({"command": self.tool(name=bad)}).errors), 1, bad)
        self.assertEqual(self.entries({"command": self.tool({"g-o_1": {}}, name="d" * 32)}).errors, [])
        self.assertEqual(len(self.entries({"command": self.tool({"Go": {}})}).errors), 1)
        self.assertEqual(len(self.entries({"command": self.tool({f"m{n}": {} for n in range(33)})}).errors), 1)
        self.assertEqual(self.entries({"command": self.tool({f"m{n}": {} for n in range(32)})}).errors, [])
        self.assertIn("description", self.problem(self.tool(description="long " * 60)))

    def test_limits_of_the_method(self):
        for change in ({"timeout": 0}, {"timeout": 86401}, {"max_running": 9}, {"max_running": 0},
                       {"timeout": "ten"}, {"timeout": 1.5}, {"timeout": True}, {"run": ["true"]}, {"env": {"A": "b"}},
                       {"stdin": "x"}, {"cwd": "/"}, {"params": []}, {"params": {"A": {"type": "string"}}}):
            self.assertEqual(len(self.entries({"command": self.tool({"go": change})}).errors), 1, change)
        method = self.go()
        self.assertEqual((method.timeout, method.max_running), (60, 1))
        method = self.go(timeout=86400, max_running=8)
        self.assertEqual((method.timeout, method.max_running), (86400, 8))

    def test_the_fields_of_the_old_contract_are_unknown_fields(self):
        for field, value in (("mode", "job"), ("mode", "call"), ("result", "json"), ("result", "lines"), ("ok_codes", [0, 3]),
                             ("notify", False)):
            problem = self.problem(self.tool({"go": {field: value}}))
            self.assertEqual(problem.split(" (expected")[0], f"interface 'demo', method 'go': unknown field '{field}'")
            self.assertIn("max_running", problem)

    def test_entry_fields(self):
        command = self.tool()
        for entry in ({"callers": "everybody"}, {"callers": {}}, {"callers": {"hosts": "laptop"}}, {"callers": {"humans": True}},
                      {"callers": {"agents": ["a b"]}}, {"callers": {"hosts": ["Lap top"]}}, {"max_per_hour": 0}, {"max_per_hour": "many"},
                      {"vars": ["a"]}, {"vars": {"a b": "c"}}, {"vars": {"a": "x\ny"}}, {"methods": []},
                      {"direct": "yes"}, {"direct": 1}, {"direct": "true"}):
            self.assertEqual(len(self.entries({"command": command, **entry}).errors), 1, entry)
        found = self.entries({"command": command, "max_per_hour": 5, "callers": {"hosts": ["laptop"], "human": True}})
        self.assertEqual((found.errors, found.interface("demo").limit), ([], 5))
        self.assertEqual(self.entries({"command": command}).interface("demo").limit, 60)

    def test_direct_is_a_flag_of_the_entry_and_false_by_default(self):
        command = self.tool()
        plain, strict = self.catalog(command), self.catalog(command, direct=True)
        self.assertEqual((plain.direct("demo"), strict.direct("demo")), (False, True))
        self.assertIs(strict.direct("nothing"), False)
        self.assertIs(strict.direct(None), False)
        self.assertEqual((plain.describe_local()[0]["direct"], strict.describe_local()[0]["direct"]), (False, True))
        self.assertEqual(self.catalog(command, direct=False).direct("demo"), False)
        self.assertNotIn("direct", json.dumps(self.catalog(command, callers="linked", direct=True).public()))
        self.assertIn("direct must be true or false", self.problem(command, direct="yes"))

    def test_the_command_is_a_program_or_a_list_and_never_a_shell_line(self):
        python = sys.executable
        for command in (["-rm"], ["bin/tool"], [], "", [""], 5, True, {"a": 1}, [python, True], [python, {"a": 1}],
                        ["x"] * 65, [python, "a\x00b"], [python, "a\nb"], ["./tool"], "-x"):
            self.assertEqual(len(self.entries({"command": command}).errors), 1, command)
        self.assertIn("was not found", self.problem(f"{python} -c 1"))
        self.assertIn("was not found", self.problem("no-such-program-anywhere"))
        found = self.entries({"command": [python, write_tool(self.files, GO)[1], "-1", 2]})
        self.assertEqual(found.names(), ["demo"])
        self.assertEqual(found.interface("demo").command[-2:], ["-1", "2"])

    def test_the_program_is_found_on_the_path_and_home_is_expanded(self):
        tool = self.home / "bin" / "mytool"
        tool.parent.mkdir()
        body = ("#!%s\nimport json, sys\nif sys.argv[1:] == ['--schema']:\n"
                "    print(json.dumps({'protocol': 1, 'interface': 'demo', 'methods': {'go': {}}, 'vars': ['d']}))\n" % sys.executable)
        tool.write_text(body)
        tool.chmod(0o755)
        found = self.entries({"command": "~/bin/mytool", "vars": {"d": "~"}})
        self.assertEqual((found.errors, found.interface("demo").vars["d"], found.interface("demo").command),
                         ([], str(self.home), [str(tool)]))
        self.assertIn("was not found", self.problem("mytool", vars={"d": "x"}))
        with mock.patch.dict(os.environ, {"PATH": f"{tool.parent}:{os.environ['PATH']}"}):
            found = self.entries({"command": "mytool", "vars": {"d": "x"}})
        self.assertEqual((found.errors, found.names()), ([], ["demo"]))
        tool.chmod(0o644)
        self.assertIn("was not found or cannot be run", self.problem("~/bin/mytool", vars={"d": "x"}))

    def test_a_tool_that_cannot_start_is_reported(self):
        plain = self.files / "plain"
        plain.write_text("no shebang, not a program\n")
        plain.chmod(0o755)
        self.assertIn("could not start", self.problem(str(plain)))


class Reloading(Base):
    def counted(self, description="one"):
        """A tool that writes a line to a file each time it is asked for its schema."""
        count = self.files / "count"
        body = ("import json\nopen(%r, 'a').write('x')\n"
                "print(json.dumps({'protocol': 1, 'interface': 'demo', 'description': %r, 'methods': {'go': {}}}))\n" % (str(count), description))
        return self.script(body), count

    def asked(self, count):
        return len(count.read_text()) if count.exists() else 0

    def test_the_stamp_changes_with_a_file_and_with_the_config(self):
        command = self.tool(description="first")
        config = {"mesh": {"interfaces": [{"command": command}]}}
        catalog = load(config)
        self.assertTrue(catalog.fresh())
        first = catalog.stamp
        self.tool(description="changed")
        self.assertFalse(catalog.fresh())
        again = load(config)
        self.assertTrue(again.fresh())
        self.assertNotEqual(again.stamp, first)
        self.assertEqual(again.interface("demo").description, "changed")
        self.assertEqual(load(config).stamp, again.stamp)
        self.assertNotEqual(load({"mesh": {"interfaces": [{"command": command, "callers": "linked"}]}}).stamp, again.stamp)

    def test_an_unchanged_tool_is_asked_once_and_fresh_never_runs_it(self):
        command, count = self.counted()
        config = {"mesh": {"interfaces": [{"command": command}]}}
        catalog = load(config)
        self.assertEqual(self.asked(count), 1)
        for _ in range(3):
            self.assertTrue(catalog.fresh())
        load(config)
        load({"mesh": {"interfaces": [{"command": command, "callers": "linked"}]}})
        self.assertEqual(self.asked(count), 1)
        later = Path(command[1]).stat().st_mtime + 5
        os.utime(command[1], (later, later))
        self.assertFalse(catalog.fresh())
        load(config)
        self.assertEqual(self.asked(count), 2)
        Path(command[1]).write_text(Path(command[1]).read_text() + "\n# edited\n")
        self.assertEqual(load(config).interface("demo").description, "one")
        self.assertEqual(self.asked(count), 3)

    def test_a_failure_is_asked_again_and_a_check_never_uses_the_cache(self):
        command, count = self.counted()
        load({"mesh": {"interfaces": [{"command": command}]}})
        self.assertTrue(check_tool(command)["ok"])
        self.assertTrue(check_tool(command)["ok"])
        self.assertEqual(self.asked(count), 3)
        body = "import sys\nopen(%r, 'a').write('x')\nsys.exit(1)\n" % str(self.files / "count2")
        broken = self.script(body, "broken.py")
        for _ in range(2):
            self.assertEqual(len(load({"mesh": {"interfaces": [{"command": broken}]}}).errors), 1)
        self.assertEqual(len((self.files / "count2").read_text()), 2)

    def test_a_file_that_appears_is_noticed(self):
        path = self.files / "late"
        catalog = self.entries({"command": str(path)})
        self.assertEqual(len(catalog.errors), 1)
        self.assertTrue(catalog.fresh())
        shutil_copy = write_tool(self.files, GO, file="late.py")[1]
        os.rename(shutil_copy, path)
        path.chmod(0o755)
        path.write_text("#!%s\n" % sys.executable + path.read_text())
        self.assertFalse(catalog.fresh())
        self.assertEqual(self.entries({"command": str(path)}).errors, [])

    def test_a_program_that_appears_on_the_path_and_an_argument_that_is_a_file_are_watched(self):
        folder = self.home / "bin"
        folder.mkdir()
        with mock.patch.dict(os.environ, {"PATH": f"{folder}:{os.environ['PATH']}"}):
            catalog = self.entries({"command": ["lateprog"]})
            self.assertEqual(len(catalog.errors), 1)
            self.assertTrue(catalog.fresh())
            program = folder / "lateprog"
            program.write_text("#!%s\nimport json\nprint(json.dumps({'protocol': 1, 'interface': 'demo', 'methods': {'go': {}}}))\n" % sys.executable)
            program.chmod(0o755)
            self.assertFalse(catalog.fresh())
            self.assertEqual(self.entries({"command": ["lateprog"]}).names(), ["demo"])
        command = self.tool()
        catalog = self.entries({"command": command})
        self.assertTrue(catalog.fresh())
        later = Path(command[1]).stat().st_mtime + 7
        os.utime(command[1], (later, later))
        self.assertFalse(catalog.fresh())

    def test_the_config_file_is_the_default_source(self):
        config = self.home / "config.yaml"
        self.assertEqual(load().names(), [])
        command = self.tool()
        config.write_text(f"mesh:\n  interfaces:\n    - command: [{command[0]}, {command[1]}]\n")
        catalog = load()
        self.assertEqual((catalog.names(), catalog.errors), (["demo"], []))
        self.assertTrue(catalog.fresh())
        later = config.stat().st_mtime + 5
        config.write_text("mesh:\n  hosts: []\n")
        os.utime(config, (later, later))
        self.assertFalse(catalog.fresh())
        self.assertEqual(load().names(), [])
        config.write_text("mesh:\n\tbad: 1\n")
        self.assertEqual(load().errors[0]["entry"], "config.yaml")

    def test_the_example_entry_of_config_example_yaml_parses(self):
        text = (Path(__file__).resolve().parents[4] / "config.example.yaml").read_text()
        block = text[text.index("#   interfaces:"):text.index("#   openclaw:")]
        lines = ["mesh:"] + [line[1:] for line in block.splitlines()]
        entries = settings.parse_yaml("\n".join(lines) + "\n")["mesh"]["interfaces"]
        self.assertEqual(list(entries[0]), ["command", "callers", "direct", "vars", "methods", "max_per_hour"])
        self.assertIs(entries[0]["direct"], False)
        self.assertEqual(entries[0]["vars"], {"dir": "~/Downloads/mesh"})
        self.assertEqual(entries[0]["methods"], ["fetch", "list"])
        parsed = settings.parse_yaml("mesh:\n  interfaces:\n    - command: [python3, ~/Work/tools/build.py]\n"
                                     "      callers: {hosts: [laptop], agents: ['release-*']}\n      methods: [run, status]\n")
        self.assertEqual(parsed["mesh"]["interfaces"][0]["command"], ["python3", "~/Work/tools/build.py"])

    def test_interfaces_must_be_a_list(self):
        found = load({"mesh": {"interfaces": {"command": "x"}}})
        self.assertEqual(found.errors, [{"entry": "mesh.interfaces", "error": "must be a list of entries with a command"}])
        self.assertEqual(load({}).errors, [])
        self.assertEqual(load({"mesh": {"interfaces": None}}).errors, [])

    def test_load_is_safe_in_a_thread_and_does_not_need_an_event_loop(self):
        import concurrent.futures
        command, count = self.counted()
        config = {"mesh": {"interfaces": [{"command": command}]}}
        with concurrent.futures.ThreadPoolExecutor(6) as pool:
            found = list(pool.map(lambda _: load(config), range(12)))
        self.assertTrue(all(c.names() == ["demo"] and c.errors == [] for c in found))
        self.assertLessEqual(self.asked(count), 12)
        import asyncio
        self.assertEqual(asyncio.run(asyncio.to_thread(load, config)).names(), ["demo"])

    def test_settings_check_reports_the_entry_and_the_tool(self):
        command = self.tool({"go": {"params": {"n": {"type": "integer", "min": "x"}}}})
        problems = settings.problems({"mesh": {"interfaces": [{"command": command}]}})
        self.assertEqual(len(problems), 1)
        self.assertIn(f"mesh.interfaces {' '.join(command)}: interface 'demo', method 'go', parameter 'n': min must be a whole number",
                      problems[0])
        self.assertEqual(interfaces.check({"mesh": {"interfaces": [{"command": command}]}}), problems)
        failing = self.script("import sys\nprint('no database', file=sys.stderr)\nsys.exit(4)\n")
        [problem] = settings.problems({"mesh": {"interfaces": [{"command": failing}]}})
        self.assertEqual(problem, f"mesh.interfaces {' '.join(failing)}: --schema exited with code 4: no database")
        self.assertEqual(settings.problems({"mesh": {"interfaces": "x"}}), ["mesh.interfaces must be a list of entries"])
        self.assertEqual(settings.problems({"mesh": {"autostart": "yes please"}}), ["mesh.autostart must be true or false"])
        self.assertEqual(settings.problems({"mesh": {"autostart": False, "interfaces": []}}), [])

    def test_importing_and_loading_settings_never_runs_a_tool(self):
        command, count = self.counted()
        (self.home / "config.yaml").write_text(f"mesh:\n  interfaces:\n    - command: [{command[0]}, {command[1]}]\n")
        self.assertEqual(settings.load()["mesh"]["interfaces"][0]["command"][1], command[1])
        self.assertEqual(self.asked(count), 0)
        self.assertEqual(interfaces.check(settings.load()), [])
        self.assertEqual(self.asked(count), 1)


class CheckTool(Base):
    def test_a_good_tool_shows_what_it_offers(self):
        command = self.tool({"go": {"description": "Go", "params": {"n": {"type": "integer", "default": 2}}, "timeout": 90}}, vars=["dir"])
        result = check_tool(command)
        self.assertEqual((result["ok"], result["problems"]), (True, []))
        shown = result["interface"]
        self.assertEqual((shown["name"], shown["vars"], shown["methods"][0]["name"], shown["methods"][0]["timeout"]),
                         ("demo", ["dir"], "go", 90))
        self.assertEqual(shown["methods"][0]["params"][0]["default"], 2)
        self.assertEqual(check_tool(command[1:] and [command[0], command[1]]), result)

    def test_a_bad_tool_says_what_is_wrong(self):
        [problem] = check_tool(self.tool({"go": {"mode": "fast"}}))["problems"]
        self.assertTrue(problem.startswith("interface 'demo', method 'go': unknown field 'mode' (expected "), problem)
        for command in ("nothing-here", ["-x"], [], 5, [sys.executable, "/nonexistent/x.py"]):
            result = check_tool(command)
            self.assertEqual((result["ok"], len(result["problems"]), result["interface"]), (False, 1, None), command)
        self.assertIn("exited with code 2", check_tool([sys.executable, "/nonexistent/x.py"])["problems"][0])


class Parameters(Base):
    def params(self, **specs):
        return self.go(params=specs)

    def refuses(self, method, values, text):
        with self.assertRaises(InterfaceError) as caught:
            method.validate(values)
        self.assertIn(text, str(caught.exception))
        self.assertIsInstance(caught.exception, Refused)

    def test_required_unknown_and_defaults(self):
        method = self.params(a={"type": "string", "required": True}, b={"type": "integer", "default": 5},
                             c={"type": "boolean"})
        self.assertEqual(method.validate({"a": "x"}), {"a": "x", "b": 5})
        self.assertEqual(method.validate({"a": "x", "b": "7", "c": "true"}), {"a": "x", "b": 7, "c": True})
        self.assertEqual(method.validate({"a": "x", "b": None}), {"a": "x", "b": 5})
        self.refuses(method, {}, "Missing required parameter 'a'")
        self.refuses(method, {"a": "x", "d": 1}, "Unknown parameter 'd'. demo.go takes: a, b, c.")
        self.refuses(method, "a=b", "mapping")
        self.refuses(method, {"a": "x", "b": "seven"}, "Parameter 'b' must be a whole number")
        self.assertEqual(self.go().validate(None), {})
        self.refuses(self.go(), {"x": 1}, "takes: none")

    def test_a_required_parameter_takes_no_default(self):
        self.assertIn("takes no default", self.problem(self.tool({"go": {"params": {"a": {"type": "string", "required": True, "default": "x"}}}})))
        self.assertIn("default: Parameter 'a' must be a whole number",
                      self.problem(self.tool({"go": {"params": {"a": {"type": "integer", "default": "x"}}}})))

    def test_strings_never_start_with_a_dash_and_are_one_line(self):
        method = self.params(s={"type": "string", "max_length": 10}, d={"type": "string", "allow_dash": True},
                             free={"type": "string"},
                             p={"type": "string", "pattern": "^[a-z]+$", "min_length": 2})
        for bad in ("-rf", "--help", "-", "a\nb", "a\x00b", "a\tb", "x" * 11, 5, ["a"], {"a": 1}):
            self.refuses(method, {"s": bad}, "Parameter 's'")
        self.assertEqual(method.validate({"d": "--ok"}), {"d": "--ok"})
        nasty = "a;b $(id) `id` | & > < '\" \\ *"
        self.assertEqual(method.validate({"free": nasty}), {"free": nasty})
        self.refuses(method, {"p": "AB"}, "does not match")
        self.refuses(method, {"p": "a"}, "2 to 1024")
        self.refuses(method, {"p": "ab\n"}, "one line")
        self.assertEqual(method.validate({"p": "ab"}), {"p": "ab"})
        method = self.params(p={"type": "string", "pattern": "^[a-z]+$"})
        self.refuses(method, {"p": "abc\n"}, "one line")

    def test_text(self):
        method = self.params(t={"type": "text", "max_length": 20})
        self.assertEqual(method.validate({"t": "a\nb\tc\r\n"}), {"t": "a\nb\tc\r\n"})
        self.assertEqual(method.validate({"t": "-starts with a dash"}), {"t": "-starts with a dash"})
        self.refuses(method, {"t": "a\x00b"}, "control characters")
        self.refuses(method, {"t": "a\x1b[31m"}, "control characters")
        self.refuses(method, {"t": "x" * 21}, "longer than 20")
        self.refuses(method, {"t": 5}, "must be text")

    def test_numbers(self):
        method = self.params(i={"type": "integer", "min": 1, "max": 10}, f={"type": "number", "max": 2.5},
                             z={"type": "integer", "min": -5, "max": 5}, u={"type": "integer"})
        self.assertEqual(method.validate({"i": "10"}), {"i": 10})
        self.assertEqual(method.validate({"i": 3, "f": "2.5"}), {"i": 3, "f": 2.5})
        self.assertEqual(method.validate({"f": 2})["f"], 2)
        for bad in (0, 11, True, "1.5", "1e3", "0x10", "+5", "", " 5", "5 ", "1\n", 2.0, "9" * 30, 10 ** 30, 10 ** 5000, []):
            self.refuses(method, {"i": bad}, "Parameter 'i'")
        self.refuses(method, {"f": "2.6"}, "at most 2.5")
        self.refuses(method, {"f": "nan"}, "must be a number")
        self.refuses(method, {"f": float("inf")}, "must be a number")
        self.refuses(method, {"f": 10 ** 5000}, "must be a number")
        self.refuses(method, {"u": "-1"}, "must not be negative")
        self.refuses(method, {"f": "-0.5"}, "must not be negative")
        self.assertEqual(method.validate({"z": "-5"}), {"z": -5})
        self.refuses(method, {"z": "-6"}, "at least -5")
        self.assertEqual(str(method.validate({"f": "-0.0"})["f"]), "0.0")

    def test_the_limits_of_a_number_are_json_numbers(self):
        for spec in ({"type": "integer", "min": "1"}, {"type": "integer", "min": 1.5}, {"type": "integer", "max": True},
                     {"type": "number", "max": "2.5"}, {"type": "integer", "min": 10 ** 30}):
            self.assertEqual(len(self.entries({"command": self.tool({"go": {"params": {"n": spec}}})}).errors), 1, spec)
        self.assertEqual(self.entries({"command": self.tool({"go": {"params": {"n": {"type": "number", "min": 0.5, "max": 2}}}})}).errors, [])

    def test_booleans(self):
        method = self.params(b={"type": "boolean", "default": True}, c={"type": "boolean", "default": False})
        self.assertEqual(method.validate({}), {"b": True, "c": False})
        self.assertEqual(method.validate({"b": "False", "c": True}), {"b": False, "c": True})
        for bad in ("yes", 1, 0, "on", "", "truthy"):
            self.refuses(method, {"b": bad}, "true or false")
        self.assertEqual(len(self.entries({"command": self.tool({"go": {"params": {"b": {"type": "boolean", "true_as": "--x"}}}})}).errors), 1)

    def test_enums(self):
        method = self.params(e={"type": "enum", "values": ["debug", "release", 3]})
        self.assertEqual(method.validate({"e": "release"}), {"e": "release"})
        self.assertEqual(method.validate({"e": 3}), {"e": "3"})
        for bad in ("Release", "", "release ", "-x", True, ["debug"], "debug\n"):
            self.refuses(method, {"e": bad}, "must be one of debug, release, 3")
        self.assertEqual(len(self.entries({"command": self.tool({"go": {"params": {"e": {"type": "enum"}}}})}).errors), 1)

    def test_urls_keep_to_their_scheme_and_host(self):
        method = self.params(u={"type": "url"}, w={"type": "url", "schemes": ["https", "http"], "hosts": ["Example.org", "cdn.example.org"]})
        self.assertEqual(method.validate({"u": "https://example.org/a.iso?x=1#y"})["u"], "https://example.org/a.iso?x=1#y")
        self.assertEqual(method.validate({"u": "HTTPS://[::1]:8443/"})["u"], "HTTPS://[::1]:8443/")
        bad = ["http://example.org/", "file:///etc/passwd", "ftp://example.org/", "javascript:alert(1)", "//example.org/",
               "/etc/passwd", "example.org", "https:///etc", "https://", "https://user@example.org/", "https://user:pw@example.org/",
               "https://exa mple.org/", "https://example.org/a b", "https://example.org\\@evil.test/", "https://example.org/\n",
               "https://example.org:99999/", "https://example.org:0/", "https://ex\u00e4mple.org/", "https://example.org/\u00e9",
               "https://ex%61mple.org/", "-o https://example.org/", "https://example.org:abc/", "https://[::1/", "https://x" + "a" * 2100]
        for value in bad:
            self.refuses(method, {"u": value}, "Parameter 'u'")
        self.assertEqual(method.validate({"w": "http://EXAMPLE.org/x"})["w"], "http://EXAMPLE.org/x")
        self.assertEqual(method.validate({"w": "https://cdn.example.org:444/x"})["w"], "https://cdn.example.org:444/x")
        for value in ("https://evil.test/", "https://example.org.evil.test/", "https://evil.test/example.org",
                      "https://sub.example.org/", "ftp://example.org/"):
            self.refuses(method, {"w": value}, "Parameter 'w'")

    def test_paths_stay_inside_their_root_also_through_links(self):
        root = self.home / "share"
        (root / "sub").mkdir(parents=True)
        (root / "sub/file.txt").write_text("x")
        (self.home / "outside").mkdir()
        (self.home / "outside/secret").write_text("s")
        (root / "link").symlink_to(self.home / "outside")
        (root / "inner").symlink_to(root / "sub")
        (root / "dead").symlink_to(self.home / "nowhere")
        method = self.params(p={"type": "path", "root": str(root)}, m={"type": "path", "root": str(root), "must_exist": True})
        real = str(root.resolve())
        self.assertEqual(method.validate({"p": "sub/file.txt"})["p"], f"{real}/sub/file.txt")
        self.assertEqual(method.validate({"p": "."})["p"], real)
        self.assertEqual(method.validate({"p": "sub/../sub/./file.txt"})["p"], f"{real}/sub/file.txt")
        self.assertEqual(method.validate({"p": str(root / "sub")})["p"], f"{real}/sub")
        self.assertEqual(method.validate({"p": "inner/file.txt"})["p"], f"{real}/sub/file.txt")
        self.assertEqual(method.validate({"p": "new/not-yet"})["p"], f"{real}/new/not-yet")
        self.assertEqual(method.validate({"p": "-rf"})["p"], f"{real}/-rf")
        for bad in ("..", "../outside", "sub/../../outside/secret", "/etc/passwd", str(self.home / "outside/secret"),
                    "link", "link/secret", "dead", "/", "sub/../..", str(root) + "-sibling", "", "a\nb", "a\x00b", "x" * 5000, 5):
            self.refuses(method, {"p": bad}, "Parameter 'p'")
        self.refuses(method, {"p": "link/secret"}, "must stay inside")
        self.refuses(method, {"m": "sub/nothing"}, "does not exist")
        self.assertEqual(method.validate({"m": "sub/file.txt"})["m"], f"{real}/sub/file.txt")
        (root / "flip").symlink_to(root / "sub")
        self.assertEqual(method.validate({"p": "flip/file.txt"})["p"], f"{real}/sub/file.txt")
        (root / "flip").unlink()
        (root / "flip").symlink_to(self.home / "outside")
        self.refuses(method, {"p": "flip/secret"}, "must stay inside")
        self.assertEqual(method.shown(method.validate({"p": "sub/file.txt", "m": "."})), {"p": "sub/file.txt", "m": "."})

    def test_a_root_is_required_and_absolute(self):
        for root in (None, "relative/dir", ""):
            spec = {"type": "path"} if root is None else {"type": "path", "root": root}
            self.assertEqual(len(self.entries({"command": self.tool({"go": {"params": {"p": spec}}})}).errors), 1, root)

    def test_a_path_default_is_checked_against_the_root_at_call_time(self):
        root = self.home / "share"
        root.mkdir()
        method = self.params(p={"type": "path", "root": str(root), "default": "a"})
        self.assertEqual(method.validate({})["p"], f"{root.resolve()}/a")
        command = self.tool({"go": {"params": {"p": {"type": "path", "root": str(root), "default": "/etc"}}}})
        self.assertIn("must stay inside", self.problem(command))


class Payload(Base):
    def test_the_tool_reads_the_call_params_vars_and_caller_as_json(self):
        command = self.tool({"go": {"params": {"a": {"type": "string", "required": True}, "b": {"type": "integer", "default": 2}}}},
                            vars=["dir"])
        catalog = self.entries({"command": command, "vars": {"dir": "~/d", "secret": "hidden"}})
        method = catalog.find("demo", "go")
        body = method.payload(method.validate({"a": "x"}), catalog.interface("demo").vars, agent("Builder", "Laptop"), "c-1")
        self.assertIsInstance(body, bytes)
        self.assertEqual(json.loads(body), {"call": "c-1", "method": "go", "params": {"a": "x", "b": 2},
                                           "vars": {"dir": f"{self.home}/d"},
                                           "caller": {"address": "Builder@laptop", "host": "laptop", "human": False}})
        self.assertNotIn(b"hidden", body)
        user = json.loads(method.payload({}, {}, HUMAN, "c-2"))
        self.assertEqual((user["caller"], user["vars"]), ({"address": "human", "host": None, "human": True}, {}))
        far = json.loads(method.payload({}, {}, {"human": True, "host": "Laptop"}, "c-3"))["caller"]
        self.assertEqual(far, {"address": "human@laptop", "host": "laptop", "human": True})

    def test_values_are_data_and_come_back_the_same(self):
        method = self.go(params={"s": {"type": "string"}, "t": {"type": "text"}})
        for word in ("a; touch PWNED", "$(touch PWNED)", "`id`", "x\"y'z\\", "\u00e9\u4e2d\u6587", "{{var.dir}}", "a|b&c>d", "%s %n"):
            body = json.loads(method.payload(method.validate({"s": word, "t": word + "\n\x09end"}), {}, HUMAN, "c"))
            self.assertEqual(body["params"], {"s": word, "t": word + "\n\x09end"}, word)
        body = method.payload(method.validate({"t": "line one\nline two\r\n"}), {}, HUMAN, "c")
        self.assertNotIn(b"\n", body)
        self.assertTrue(body.isascii())


class Callers(Base):
    def allows(self, rule, caller, host=HERE, **entry):
        catalog = self.catalog(callers=rule, **entry) if rule is not None else self.catalog()
        return catalog.allows(caller, "demo", host)

    def test_local_is_the_default_and_means_this_computer(self):
        self.assertIs(self.allows(None, agent("a", HERE)), True)
        self.assertIs(self.allows("local", agent("a", "Here")), True)
        self.assertIs(self.allows("local", HUMAN), True)
        self.assertNotEqual(self.allows("local", agent("a", "laptop")), True)
        self.assertNotEqual(self.allows(None, {"human": True, "host": "laptop"}), True)
        self.assertIs(self.allows("local", {"human": True, "host": HERE}), True)

    def test_linked_is_every_registered_agent_and_the_user(self):
        self.assertIs(self.allows("linked", agent("a", "laptop")), True)
        self.assertIs(self.allows("linked", agent("a", HERE)), True)
        self.assertIs(self.allows("linked", HUMAN), True)
        self.assertIs(self.allows("linked", {"human": True, "host": "laptop"}), True)

    def test_hosts_and_agents_narrow_it(self):
        rule = {"hosts": ["Laptop"], "agents": ["release-*"]}
        self.assertIs(self.allows(rule, agent("release-1", "laptop")), True)
        self.assertIs(self.allows(rule, agent("RELEASE-x", "laptop")), True)
        self.assertNotEqual(self.allows(rule, agent("build-1", "laptop")), True)
        self.assertNotEqual(self.allows(rule, agent("release-1", "desktop")), True)
        self.assertNotEqual(self.allows(rule, agent("release-1", HERE)), True)
        self.assertNotEqual(self.allows(rule, HUMAN), True)
        self.assertIs(self.allows({"hosts": ["laptop"]}, agent("anything", "laptop")), True)
        self.assertNotEqual(self.allows({"hosts": ["laptop"]}, agent("anything", "desktop")), True)
        self.assertIs(self.allows({"agents": ["ci-*"]}, agent("ci-7", "anywhere")), True)
        self.assertNotEqual(self.allows({"agents": ["ci-*"]}, agent("xci-7", "anywhere")), True)
        self.assertNotEqual(self.allows({"agents": ["ci"]}, agent("ci-7", "anywhere")), True)

    def test_a_pattern_with_an_at_sign_matches_the_address(self):
        rule = {"agents": ["ci-*@laptop", "ops@*"]}
        self.assertIs(self.allows(rule, agent("ci-1", "laptop")), True)
        self.assertIs(self.allows(rule, agent("ops", "other")), True)
        self.assertNotEqual(self.allows(rule, agent("ci-1", "other")), True)
        self.assertNotEqual(self.allows(rule, agent("ops2", "other")), True)
        self.assertNotEqual(self.allows({"agents": ["a.b"]}, agent("axb", "h")), True)
        self.assertIs(self.allows({"agents": ["a.b"]}, agent("a.b", "h")), True)

    def test_the_user_needs_to_be_named(self):
        self.assertIs(self.allows({"human": True}, HUMAN), True)
        self.assertIs(self.allows({"human": True}, {"human": True, "host": "laptop"}), True)
        self.assertNotEqual(self.allows({"human": True}, agent("a", HERE)), True)
        self.assertNotEqual(self.allows({"hosts": ["laptop"]}, HUMAN), True)
        self.assertNotEqual(self.allows({"human": False, "hosts": ["laptop"]}, HUMAN), True)

    def test_a_malformed_caller_is_refused_everywhere(self):
        for caller in (None, {}, "a@b", [], {"human": "yes"}, {"human": 1}, {"address": "nobody"}, {"address": "a@b@c"},
                       {"address": "a@b", "host": "other"}, {"address": "a@b", "agent": "x"}, {"address": 5},
                       {"human": True, "host": "bad host"}, {"human": True, "host": 5}):
            for rule in ("local", "linked", {"human": True}, {"agents": ["*"]}):
                self.assertNotEqual(self.allows(rule, caller), True, (caller, rule))
            self.assertEqual(caller_key(caller), "?")

    def test_a_reason_is_text_and_an_unknown_interface_is_a_reason_too(self):
        catalog = self.catalog()
        self.assertIsInstance(catalog.allows(agent("a", "laptop"), "demo", HERE), str)
        self.assertEqual(catalog.allows(HUMAN, "nothing", HERE), "No such interface.")
        self.assertEqual(catalog.allows(HUMAN, None, HERE), "No such interface.")

    def test_caller_keys(self):
        self.assertEqual(caller_key(agent("a", "Laptop")), "a@laptop")
        self.assertEqual(caller_key(HUMAN), "human")
        self.assertEqual(caller_key({"human": True, "host": "Laptop"}), "human@laptop")
        self.assertTrue(interfaces.is_human(HUMAN))
        self.assertFalse(interfaces.is_human(agent("a")))


if __name__ == "__main__":
    unittest.main()
