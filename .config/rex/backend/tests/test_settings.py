"""config.yaml: the small YAML reader, lookups, the derived files and check."""
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from rexbackend import settings  # noqa: E402

SAMPLE = {
    "menu": {"title": "start", "icons": True, "repositories": {"paths": ["~/Development"], "depth": 3}},
    "mesh": {"cockpit": "human", "host": "station", "hosts": ["Hub", "Lab box"], "none": [],
             "machine": {"details": "Mac mini: always on", "spawn": False, "allow_projects": ["app"]},
             "openclaw": {"cli": "~/bin/openclaw",
                          "agents": [{"id": "main", "name": "aelita", "role": "assistant", "description": "Plans # not a comment"},
                                     {"id": "ops", "name": "ops", "role": "ops", "description": "true"}]}},
    "tasks": {"origin": "station", "master": "user@hub"},
    "shell": {"update_check": False, "update_interval": 3600, "cat": True},
}

SAMPLE_TEXT = ("menu:\n  title: start\n  icons: true\n  repositories:\n    paths: [~/Development]\n    depth: 3\n"
        "mesh:\n  cockpit: human\n  host: station\n  hosts: [Hub, 'Lab box']\n  none: []\n"
        "  machine: {details: 'Mac mini: always on', spawn: false, allow_projects: [app]}\n"
        "  openclaw:\n    cli: ~/bin/openclaw\n    agents:\n"
        "      - {id: main, name: aelita, role: assistant, description: 'Plans # not a comment'}\n"
        "      - {id: ops, name: ops, role: ops, description: 'true'}\n"
        "tasks:\n  origin: station\n  master: user@hub\n"
        "shell:\n  update_check: false\n  update_interval: 3600\n  cat: true\n")


def later(file):
    return Path(file).stat().st_mtime + 10


def mode(file):
    return Path(file).stat().st_mode & 0o777


class Isolated(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.home = Path(folder.name).resolve()
        self.config = self.home / "config.yaml"
        patch = mock.patch.object(settings, "HOME", str(self.home))
        patch.start()
        self.addCleanup(patch.stop)
        patch = mock.patch.dict(os.environ, {"HOME": str(self.home), "DOTFILES_CONFIG": str(self.config), "XDG_CACHE_HOME": str(self.home / ".cache"),
                                             "XDG_CONFIG_HOME": str(self.home / ".config"), "ZDOTDIR": str(self.home)})
        patch.start()
        self.addCleanup(patch.stop)
        for name in ("MESH_HOST",):
            os.environ.pop(name, None)

    def write(self, file, text):
        file = Path(file)
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)
        return file


class Yaml(unittest.TestCase):
    def test_a_whole_settings_file_parses(self):
        self.assertEqual(settings.parse_yaml(SAMPLE_TEXT), SAMPLE)

    def test_scalars_lists_and_comments(self):
        data = settings.parse_yaml("""
# comment
a: yes   # trailing
b: '~/x # y'
c: [1, two, "three, four"]
d: {k: v, n: 3}
e:
  - name: one
    run: htop
  - plain
f: ~
g: null
""")
        self.assertEqual(data, {"a": True, "b": "~/x # y", "c": [1, "two", "three, four"], "d": {"k": "v", "n": 3},
                                "e": [{"name": "one", "run": "htop"}, "plain"], "f": "~", "g": None})

    def test_mistakes_name_their_line(self):
        for text, line in (("a: 1\n\tb: 2\n", "line 2"), ("a: 1\n  b: 2\n", "line 2"), ("just text\n", "line 1")):
            with self.subTest(text=text), self.assertRaisesRegex(ValueError, line):
                settings.parse_yaml(text)


class Lookups(Isolated):
    def test_get_and_env_or(self):
        self.assertIsNone(settings.get("mesh.host"))
        self.assertEqual(settings.get("mesh.host", "fallback"), "fallback")
        self.write(self.config, "mesh:\n  host: station\n  hosts: []\n  cockpit: human\n")
        self.assertEqual(settings.get("mesh.host"), "station")
        self.assertEqual(settings.get("mesh.hosts", "all"), [])
        self.assertEqual(settings.get("mesh.nothing", 7), 7)
        self.assertEqual(settings.env_or("MESH_HOST", "mesh.host"), "station")
        with mock.patch.dict(os.environ, MESH_HOST="desk"):
            self.assertEqual(settings.env_or("MESH_HOST", "mesh.host"), "desk")
        with mock.patch.dict(os.environ, MESH_HOST=""):
            self.assertEqual(settings.env_or("MESH_HOST", "mesh.host"), "")
        self.assertTrue(settings.has("mesh.hosts"))
        self.assertFalse(settings.has("mesh.machine"))

    def test_a_changed_file_is_read_again_and_a_broken_one_counts_as_unset(self):
        self.write(self.config, "mesh:\n  host: one\n")
        self.assertEqual(settings.get("mesh.host"), "one")
        self.write(self.config, "mesh:\n  host: second\n")
        self.assertEqual(settings.get("mesh.host"), "second")
        self.write(self.config, "mesh:\n\tx: 1\n")
        self.assertIsNone(settings.get("mesh.host"))
        with self.assertRaises(settings.ConfigError):
            settings.load()


class Derived(Isolated):
    def test_refresh_writes_both_files_only_when_needed(self):
        self.assertFalse(settings.refresh())                  # no config.yaml: nothing to mirror
        self.write(self.config, SAMPLE_TEXT)
        self.assertTrue(settings.refresh())
        cache = self.home / ".cache/dotfiles"
        self.assertEqual(json.loads((cache / "config.json").read_text()), SAMPLE)
        lines = (cache / "config.zsh").read_text().splitlines()
        self.assertIn("export DOTFILES_UPDATE_CHECK=${DOTFILES_UPDATE_CHECK-'0'}", lines)
        self.assertIn("export DOTFILES_UPDATE_INTERVAL=${DOTFILES_UPDATE_INTERVAL-'3600'}", lines)
        self.assertIn("export DOTFILES_CAT=${DOTFILES_CAT-'1'}", lines)
        self.assertFalse(any("UPDATE_SNOOZE" in line for line in lines))
        self.assertFalse(settings.refresh())                  # the derived files are newer
        self.assertTrue(settings.refresh(force=True))
        os.utime(self.config, (later(cache / "config.json"),) * 2)
        self.assertTrue(settings.refresh())

    def test_a_broken_file_leaves_the_old_copies(self):
        self.write(self.config, "shell:\n  cat: false\n")
        settings.refresh()
        mirror = self.home / ".cache/dotfiles/config.json"
        self.write(self.config, "shell:\n\tx: 1\n")
        os.utime(self.config, (later(mirror),) * 2)
        self.assertFalse(settings.refresh())
        self.assertEqual(json.loads(mirror.read_text()), {"shell": {"cat": False}})


class Check(Isolated):
    def run_check(self, *args):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = settings.main(list(args))
        return code, out.getvalue(), err.getvalue()

    def test_check_reports_what_is_wrong(self):
        code, _, err = self.run_check("check")
        self.assertEqual(code, 1)
        self.assertIn("No settings file", err)
        self.write(self.config, "mesh:\n  hosts: []\nshell:\n  cat: false\n")
        self.assertEqual(self.run_check("check"), (0, "ok\n", ""))
        self.write(self.config, "mesh:\n  hosts: Hub\nextra:\n  a: 1\ntasks: text\n")
        code, out, err = self.run_check("check")
        self.assertEqual((code, out), (1, "3 problems\n"))
        for text in ("mesh.hosts must be a list", "unknown section 'extra'", "'tasks' must be a mapping"):
            self.assertIn(text, err)
        self.write(self.config, "mesh:\n\tx: 1\n")
        code, _, err = self.run_check("check")
        self.assertEqual(code, 1)
        self.assertIn("config.yaml", err)

    def test_get_show_and_path(self):
        self.write(self.config, "mesh:\n  hosts: []\n  host: station\n")
        self.assertEqual(self.run_check("path")[1].strip(), str(self.config))
        self.assertEqual(json.loads(self.run_check("get", "mesh.hosts")[1]), [])
        self.assertEqual(json.loads(self.run_check("get", "mesh.host")[1]), "station")
        self.assertEqual(self.run_check("get", "mesh.nothing")[0], 1)
        self.assertEqual(json.loads(self.run_check("show")[1]), {"mesh": {"hosts": [], "host": "station"}})
        self.assertEqual(self.run_check("bogus")[0], 2)


if __name__ == "__main__":
    unittest.main()
