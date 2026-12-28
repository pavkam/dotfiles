"""mem from the outside: temporary computers that share a bare repository, no network."""
import contextlib
import json
import os
from pathlib import Path
import pty
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest

MEM = Path(__file__).parents[1] / "mem.py"
LOAD = MEM.parents[1] / ".agents/instructions/load"
KILN = dict(author="kiln-care", type="feedback", project="main", name="kiln-lamp", description="The blue lamp means the kiln is hot")
BODY = "Wait until it goes out before you open the door."


def git(where, *args):
    return subprocess.run(["git", "-C", str(where), "-c", "user.name=t", "-c", "user.email=t@t", *args], capture_output=True, text=True, check=True).stdout.strip()


class Computer:
    def __init__(self, test, name):
        self.test, self.home = test, test.top / name
        self.root = self.home / "memory"
        self.home.mkdir()
        self.env = {**{k: v for k, v in os.environ.items() if not k.startswith(("MEM_", "GIT_"))}, "HOME": str(self.home), "MEM_ROOT": str(self.root),
                    "MEM_DATA": str(self.home / "data"), "MEM_TODAY": "2026-12-27"}
        self.env.pop("ZDOTDIR", None)

    def start(self, *args, cwd=None, **env):
        return subprocess.Popen([sys.executable, str(MEM), *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                cwd=str(cwd or self.home), env={**self.env, **env})

    def mem(self, *args, stdin="", code=0, human=True, **options):
        """The output a person reads, unless the test asks for the default JSON or names --json itself."""
        if human and "--json" not in args:
            args = (args[0], "--human", *args[1:])
        run = self.start(*args, **options)
        out = "".join(run.communicate(stdin))
        self.test.assertEqual(run.returncode, code, out)
        return out

    def rev(self, name):
        return json.loads(self.mem("get", "--name", name, "--json"))["rev"]

    def change(self, body, old, *extra, code=0, cwd=None, **fields):
        return self.save(body, "--replaces", old, "--rev", self.rev(old), *extra, code=code, cwd=cwd, **{"name": old.split("/")[-1], **fields})

    def retire(self, name, *extra, code=0, cwd=None):
        return self.mem("retire", "--author", "kiln-care", "--name", name, "--rev", self.rev(name), "--reason", "gone", *extra, code=code, cwd=cwd)

    def settled(self):
        """Wait for a pull that an earlier command left running."""
        self.mem("sync")
        os.utime(self.root / "shared/.git/mem/tried", (0, 0))

    def just_pulled(self):
        """No pull before the next change, as when two agents save within the same minute."""
        note = self.root / "shared/.git/mem/tried"
        note.parent.mkdir(exist_ok=True)
        note.write_text("")

    def save(self, body=BODY, *extra, code=0, cwd=None, **fields):
        return self.mem("save", *[x for k, v in {**KILN, **fields}.items() for x in ("--" + k, v)], *extra, stdin=body, code=code, cwd=cwd)

    def read(self, ref, bank="shared"):
        return (self.root / bank / f"{ref}.md").read_text()

    def checkout(self, folder, origin):
        path = self.home / folder
        path.mkdir(parents=True)
        git(path, "init", "-q")
        if origin:
            git(path, "remote", "add", "origin", origin)
        return path


class Mem(unittest.TestCase):
    def setUp(self):
        self.top = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(self.clean)
        self.server = self.top / "server.git"
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(self.server)], check=True)
        seed = self.top / "seed"
        subprocess.run(["git", "init", "-q", "-b", "main", str(seed)], check=True)
        git(seed, "commit", "-q", "--allow-empty", "-m", "start")
        git(seed, "push", "-q", str(self.server), "main")

    def clean(self):
        for _ in range(50):                           # a pull in the background may still be writing
            shutil.rmtree(self.top, ignore_errors=True)
            if not self.top.exists():
                return
            time.sleep(0.1)

    def computer(self, name="one", shared=True):
        computer = Computer(self, name)
        computer.mem("setup", *(["--shared", str(self.server)] if shared else ["--local-only"]))
        return computer

    def published(self):
        return git(self.server, "ls-tree", "-r", "--name-only", "main").splitlines()

    def assert_level(self, *computers):
        for c in computers:
            c.mem("sync")
        for c in computers:
            self.assertEqual(git(c.root / "shared", "rev-parse", "HEAD"), git(self.server, "rev-parse", "main"))
            self.assertEqual(git(c.root / "shared", "status", "--porcelain"), "")

    # --- One computer ---

    def test_save_search_get_retire(self):
        c = self.computer()
        self.assertIn("saved main/kiln-lamp in shared", c.save())
        c.save("Orders for glaze close on Friday.", name="glaze-orders", project="pottery", description="Glaze orders close every Friday")
        hits = json.loads(c.mem("search", "--query", "is the kiln still hot", "--json"))
        self.assertEqual(hits[0]["ref"], "main/kiln-lamp")
        self.assertIn("goes out", c.mem("get", "--name", "kiln-lamp"))
        self.assertIn("goes out", c.mem("get", "--name", "main/kiln-lamp"))
        c.retire("kiln-lamp")
        self.assertEqual(self.published(), ["pottery/glaze-orders.md"])
        self.assertIn("No memory matches", c.mem("search", "--query", "kiln"))
        c.mem("get", "--name", "kiln-lamp", code=2)
        self.assertIn("goes out", git(self.server, "log", "-p", "main"))

    def test_write_gate(self):
        c = self.computer()
        c.save()
        token = "gh" + "p_" + "a" * 24
        for fields in (dict(), dict(name="Bad Name"), dict(name="../x"), dict(project="../x"), dict(project=".git"), dict(name="kiln-two", type="log"),
                       dict(name="kiln-two", body=""), dict(name="kiln-two", body="a" * 1501), dict(name="kiln-two", description="d" * 161),
                       dict(name="kiln-two", body=f"token {token}"), dict(name="deps-run-log"), dict(name="kiln-two", description="Kiln (part 1/3)"),
                       dict(name="kiln-two", body="[USER] do the thing"), dict(name="kiln-lamp-again"), dict(name="kiln-two", expires="soon"),
                       dict(project="pottery")):
            with self.subTest(fields):
                c.save(code=2, **fields)
        c.save(BODY, "--distinct", name="kiln-lamp-again")
        self.assertEqual(len(self.published()), 2)

    def test_documents_are_longer_and_shown_short(self):
        c = self.computer()
        text = "# Firing\n\n" + "Heat it slowly. " * 200 + "\n\nEnd of the firing guide."
        c.save(text, type="doc", name="firing-guide", description="How to fire the kiln")
        found = c.mem("search", "--query", "fire kiln")
        self.assertIn("mem get --name main/firing-guide", found)
        self.assertNotIn("rev ", found)
        self.assertNotIn("End of the firing", found)
        self.assertIn("End of the firing", c.mem("get", "--name", "firing-guide"))
        c.save("a" * 50001, type="doc", name="too-long", code=2)

    def test_replace_renames_and_moves(self):
        c = self.computer()
        c.save()
        c.change("The lamp is red now.", "kiln-lamp", name="kiln-red-lamp", project="pottery")
        self.assertEqual(self.published(), ["pottery/kiln-red-lamp.md"])

    def test_expiry(self):
        c = self.computer()
        c.save("Closed.", name="shop-closed", type="project", description="The shop is closed this week", expires="2026-12-29")
        c.save(type="project")
        self.assertIn("expires: 2027-03-27", c.read("main/kiln-lamp"))
        self.assertIn("EXPIRING shared/main/shop-closed", c.mem("check", "--expiring", "7"))
        self.assertIn("shop-closed", c.mem("search", "--query", "shop closed"))
        self.assertNotIn("shop-closed", c.mem("search", "--query", "shop closed", MEM_TODAY="2026-12-30"))
        self.assertIn("EXPIRED", c.mem("get", "--name", "shop-closed", MEM_TODAY="2026-12-30"))

    def test_read_only(self):
        c = self.computer()
        c.save()
        for args in (("retire", "--author", "kiln-care", "--name", "kiln-lamp", "--reason", "x"), ("backup", "--dir", str(self.top / "b")), ("resolve", "--author", "kiln-care", "--name", "x"),
                     ("save", "--author", "kiln-care", "--type", "user", "--project", "main", "--name", "new-one", "--description", "d")):
            self.assertIn("read-only", c.mem(*args, stdin="x", code=2, MEM_READONLY="1"))
        self.assertIn("kiln-lamp", c.mem("search", "--query", "kiln", MEM_READONLY="1"))
        self.assertNotIn("mem save", c.mem("context", MEM_READONLY="1"))

    def test_a_failed_commit_is_undone(self):
        c = self.computer()
        c.save()
        lock = c.root / "shared/.git/index.lock"
        lock.write_text("")
        c.change("Changed.", "kiln-lamp", code=3)     # may be slow, so the next one gets a new lock
        lock.write_text("")
        c.save("Glaze.", name="glaze-orders", description="Glaze orders close every Friday", code=3)
        for name in ("index", "HEAD", "refs/heads/main", "refs/remotes/origin/main"):
            lock = c.root / f"shared/.git/{name}.lock"
            lock.write_text("")
            os.utime(lock, (0, 0))                    # nobody holds a lock this long
        c.mem("sync")
        c.mem("check")
        self.assertIn("goes out", c.read("main/kiln-lamp"))
        self.assertFalse((c.root / "shared/main/glaze-orders.md").exists())
        self.assertIn("saved", c.save("Glaze.", name="glaze-orders", description="Glaze orders close every Friday"))
        self.assertEqual(len(self.published()), 2)

    def test_a_killed_save_leaves_nothing_behind(self):
        c = self.computer()
        c.save()
        bank = c.root / "shared"
        head = git(bank, "rev-parse", "HEAD")
        (bank / ".git/mem/pending").write_text(json.dumps([head, "main/kiln-lamp.md", "main/half.md"]))
        (bank / "main/half.md").write_text((bank / "main/kiln-lamp.md").read_text().replace("kiln-lamp", "half"))
        (bank / "main/kiln-lamp.md").unlink()
        self.assertIn("saved main/half", c.save("The other half.", name="half", description="Half of the kiln is out of use"))
        self.assertIn("goes out", c.read("main/kiln-lamp"))
        self.assertIn("The other half", git(self.server, "show", "main:main/half.md"))

    def test_killed_at_any_moment(self):
        c = self.computer()
        for i in range(12):
            run = c.start("save", *[x for k, v in {**KILN, "name": f"fact-{i}", "description": f"About subject{i} number{i}"}.items() for x in ("--" + k, v)])
            run.stdin.write(f"text{i} body{i}")
            run.stdin.close()
            time.sleep(0.08 * i)
            run.kill()
            run.wait()
            run.stdout.close()
            run.stderr.close()
            run.stdin = run.stdout = run.stderr = None
            with contextlib.suppress(FileNotFoundError):
                os.utime(c.root / "shared/.git/index.lock", (0, 0))
        c.save()
        c.mem("check")
        self.assert_level(c)

    def test_commits_only_its_own_file(self):
        c = self.computer()
        (c.root / "shared/notes.txt").write_text("mine")
        (c.root / "shared/.DS_Store").write_text("Finder")
        git(c.root / "shared", "add", "notes.txt")
        c.save()
        self.assertEqual(self.published(), ["main/kiln-lamp.md"])
        self.assertIn("notes.txt", c.mem("context"))
        self.assertNotIn("DS_Store", c.mem("check", code=1))

    def test_every_project_name_can_be_saved(self):
        c = self.computer()
        (c.home / ".config/git").mkdir(parents=True)
        (c.home / ".config/git/ignore").write_text("build/\n")
        c.save(project="build")
        c.save("Dots.", name="dot-files", project=".dotfiles", description="Dotted names lose their dot")
        self.assertEqual(self.published(), ["build/kiln-lamp.md", "dotfiles/dot-files.md"])

    def test_a_change_names_the_version_it_is_based_on(self):
        one, two = self.computer("one"), self.computer("two")
        one.save("First.")
        two.settled()
        seen = two.rev("kiln-lamp")
        one.change("Second.", "kiln-lamp")
        two.settled()
        args = ("--replaces", "kiln-lamp", "--rev", seen)
        self.assertIn("Second.", two.save("Third.", *args, code=2))
        self.assertIn("--rev", two.save("Third.", "--replaces", "kiln-lamp", code=2))
        self.assertIn("Second.", two.mem("retire", "--author", "kiln-care", "--name", "kiln-lamp", "--rev", seen, "--reason", "x", code=2))
        self.assertIn("Second.", two.read("main/kiln-lamp"))
        two.change("Third.", "kiln-lamp")
        two.save("Fourth.", *args, code=2)
        self.assertIn("Third.", git(self.server, "show", "main:main/kiln-lamp.md"))

    def test_projects_have_the_name_of_their_repository(self):
        c = self.computer()
        (c.root / "shared/aliases").write_text("Work = shop\n")
        c.save(project="Shop-API")
        c.save("Glaze.", name="glaze-orders", project="shop", description="Glaze orders close every Friday")
        c.save("Bees.", name="bee-hives", project="garden", description="The bees are fed on Mondays")
        repo = c.checkout("odd-folder", "git@host.test:me/Shop-API.git")
        git(repo, "commit", "-q", "--allow-empty", "-m", "x")
        git(repo, "worktree", "add", "-q", str(c.home / "elsewhere/task-1"))
        (repo / "sub").mkdir()
        for cwd in (repo, repo / "sub", c.home / "elsewhere/task-1"):
            text = c.mem("context", cwd=cwd)
            self.assertIn("project: shop-api", text)
            self.assertIn("- kiln-lamp:", text)
            self.assertIn("- glaze-orders:", text)
            self.assertNotIn("bee-hives", text)
        (c.home / "Work").mkdir()
        self.assertIn("- glaze-orders:", c.mem("context", cwd=c.home / "Work"))
        self.assertIn("project: local-only", c.mem("context", cwd=c.checkout("local-only", None)))

    def test_context_is_capped_and_quiet_without_a_bank(self):
        c = Computer(self, "none")
        self.assertEqual(c.mem("context", MEM_READONLY="1"), "")
        c = self.computer()
        folder = c.root / "shared/main"
        folder.mkdir()
        for i in range(90):
            (folder / f"rule-{i}.md").write_text(f"---\nname: rule-{i}\ndescription: {'d' * 100}\ntype: feedback\nproject: main\nupdated: 2026-12-01\n---\nb\n")
        (folder / "bad.md").write_text("no frontmatter")
        text = c.mem("context")
        self.assertLess(len(text), 6500)
        self.assertRegex(text, r"\d+ more facts apply")
        self.assertIn("1 memory files cannot be read", text)
        self.assertIn("PROBLEM shared/main/bad.md", c.mem("check", code=1))

    def test_a_slow_start_says_so_in_time(self):
        c = self.computer()
        c.save()
        c.settled()
        slow = c.home / "bin"
        slow.mkdir()
        (slow / "git").write_text("#!/bin/sh\nsleep 20\n")
        (slow / "git").chmod(0o755)
        start = time.monotonic()
        text = c.mem("context", "--within", "1", PATH=f"{slow}:{os.environ['PATH']}")
        self.assertLess(time.monotonic() - start, 10)
        self.assertIn("did not load in time", text)

    def test_the_guide_for_agents(self):
        for command, skill in ((MEM, "shared-memory"), (MEM.with_name("notify.py"), "notify")):
            out = subprocess.run([sys.executable, str(command), "--skill"], capture_output=True, text=True, check=True).stdout
            self.assertIn(f"name: {skill}", out)
            self.assertLessEqual(len(out.splitlines()), 100)

    def test_git_variables_of_a_hook_are_ignored(self):
        c = self.computer()
        other = c.checkout("other", None)
        run = c.start("save", *[x for k, v in KILN.items() for x in ("--" + k, v)], GIT_DIR=str(other / ".git"), GIT_WORK_TREE=str(other), GIT_INDEX_FILE=str(other / ".git/index"))
        out = run.communicate(BODY)
        self.assertEqual(run.returncode, 0, out)
        self.assertEqual(self.published(), ["main/kiln-lamp.md"])
        self.assertEqual(list((other / ".git/refs/heads").iterdir()), [])

    def test_broken_cache_does_not_hide_facts(self):
        c = self.computer()
        c.save()
        (c.root / ".index.sqlite").write_bytes(b"not a database" * 100)
        self.assertIn("goes out", c.mem("search", "--query", "blue lamp"))
        c.mem("reindex")
        self.assertIn("goes out", c.mem("search", "--query", "blue lamp"))

    def test_backup_restores(self):
        c = self.computer()
        c.save()
        c.mem("check")
        self.assertEqual(stat.S_IMODE(c.root.stat().st_mode), 0o700)
        for _ in range(2):
            c.mem("backup", "--dir", str(self.top / "backups"), "--keep", "1")
        bundle, = (self.top / "backups").glob("shared-*.bundle")
        self.assertEqual(stat.S_IMODE(bundle.stat().st_mode), 0o600)
        subprocess.run(["git", "clone", "-q", "-b", "main", str(bundle), str(self.top / "restored")], check=True)
        self.assertTrue((self.top / "restored/main/kiln-lamp.md").exists())

    def test_the_session_start_script_loads_memory(self):
        c = self.computer()
        c.save()
        (c.home / ".local/bin").mkdir(parents=True)
        (c.home / ".local/bin/mem").symlink_to(MEM)
        env = {**{k: v for k, v in c.env.items() if k != "REX_BLOCK"}, "PATH": f"{c.home}/.local/bin:/usr/bin:/bin"}
        run = subprocess.run(["/bin/sh", str(LOAD)], capture_output=True, text=True, cwd=str(c.home), env=env)
        self.assertIn("- kiln-lamp: The blue lamp", run.stdout)
        self.assertIn("# Reaching the user", run.stdout)
        env["MEM_ROOT"] = str(c.home / "nothing")
        run = subprocess.run(["/bin/sh", str(LOAD)], capture_output=True, text=True, cwd=str(c.home), env=env)
        self.assertIn("mem setup --shared ADDRESS", run.stdout)
        (c.home / ".local/bin/mem").unlink()
        run = subprocess.run(["/bin/sh", str(LOAD)], capture_output=True, text=True, cwd=str(c.home), env=env)
        self.assertEqual((run.returncode, "Memory" in run.stdout, run.stderr), (0, False, ""))

    def test_every_change_names_its_author(self):
        c = self.computer()
        fields = [x for k, v in KILN.items() if k != "author" for x in ("--" + k, v)]
        self.assertIn("--author", c.mem("save", *fields, stdin=BODY, code=2))
        for author in ("", "x", "Claude", "agent", "a <b>", "two\nlines", "a" * 61):
            c.mem("save", "--author", author, *fields, stdin=BODY, code=2)
        self.assertIn("--author", c.mem("retire", "--name", "kiln-lamp", "--reason", "x", code=2))
        self.assertIn("--author", c.mem("resolve", "--name", "kiln-lamp", code=2))
        c.save(BODY, author="Kiln care 2")
        c.save("Glaze.", "--bank", "local", name="glaze-orders", project="pottery", description="Glaze orders close every Friday", author="glaze-shop")
        self.assertIn("Kiln care 2 <kiln-care-2@", git(self.server, "log", "-1", "--format=%an <%ae>", "main"))
        rows = json.loads(c.mem("log", "--json"))
        self.assertEqual({(r["author"], r["bank"], r["change"]) for r in rows if r["change"] != "start"},
                         {("Kiln care 2", "shared", "save main/kiln-lamp"), ("glaze-shop", "local", "save pottery/glaze-orders")})
        self.assertIn("glaze-shop on", c.mem("log", "--author", "glaze", "--limit", "5"))
        self.assertNotIn("Kiln", c.mem("log", "--project", "pottery"))

    def test_json_everywhere(self):
        one, two = self.computer("one"), self.computer("two")
        def ask(c, *args, **options):
            return json.loads(c.mem(*args, "--json", **options))

        fields = [x for k, v in KILN.items() for x in ("--" + k, v)]
        saved = ask(one, "save", *fields, stdin=BODY)
        self.assertEqual((saved["status"], saved["ref"], saved["bank"], saved["sent"]), ("saved", "main/kiln-lamp", "shared", True))
        two.just_pulled()
        clash = ask(two, "save", *fields, stdin="Two says red.", code=4)
        self.assertEqual(clash["status"], "conflict")
        self.assertIn("goes out", clash["conflict"]["current"])
        self.assertIn("Two says red", clash["conflict"]["changed_here"][0])
        self.assertEqual(ask(two, "conflicts"), [clash["conflict"]])
        self.assertEqual(ask(two, "resolve", "--author", "kiln-care", "--name", "kiln-lamp")["status"], "resolved")
        self.assertEqual(ask(one, "get", "--name", "kiln-lamp")["body"], BODY)
        self.assertEqual(ask(one, "search", "--query", "kiln")[0]["name"], "kiln-lamp")
        self.assertIn("kiln-lamp", ask(one, "context")["text"])
        self.assertEqual(ask(one, "sync"), {"shared": ""})
        self.assertEqual(ask(one, "check"), {"facts": 1, "problems": [], "expiring": []})
        self.assertEqual([b["name"] for b in ask(one, "setup")["banks"]], ["shared", "local"])
        self.assertEqual(ask(one, "reindex"), {"facts": 1, "meaning": False})
        self.assertEqual(len(ask(one, "backup", "--dir", str(self.top / "b"))["files"]), 2)
        self.assertEqual(ask(one, "get", "--name", "nothing", code=2), {"error": "no memory named nothing", "code": 2})
        self.assertEqual(ask(one, "search", code=2)["code"], 2)
        self.assertEqual(ask(one, "search", "kiln", code=2)["code"], 2)
        self.assertEqual(ask(one, "retire", "--author", "kiln-care", "--name", "kiln-lamp", "--rev", one.rev("kiln-lamp"), "--reason", "x")["status"], "retired")

    # --- Several computers ---

    def test_facts_travel_without_being_asked(self):
        one, two = self.computer("one"), self.computer("two")
        one.save()
        self.assertIn("goes out", two.mem("get", "--name", "kiln-lamp"))
        two.save("Glaze.", name="glaze-orders", description="Glaze orders close every Friday")
        os.utime(one.root / "shared/.git/mem/tried", (0, 0))
        for _ in range(100):                          # a session start doesn't wait long for the pull
            if "glaze-orders" in one.mem("context"):
                break
            time.sleep(0.2)
        else:
            self.fail("the pull never arrived")
        self.assert_level(one, two)

    def test_different_facts_merge_by_themselves(self):
        one, two = self.computer("one"), self.computer("two")
        self.cut(one)
        one.save()
        one.save("Bees.", name="bee-hives", description="The bees are fed on Mondays")
        two.save("Glaze.", name="glaze-orders", description="Glaze orders close every Friday")
        self.mend(one)
        self.assert_level(one, two)
        self.assertEqual(len(self.published()), 3)
        one.mem("check")

    def cut(self, computer):
        git(computer.root / "shared", "remote", "set-url", "origin", str(self.top / "gone.git"))

    def mend(self, computer):
        git(computer.root / "shared", "remote", "set-url", "origin", str(self.server))

    def test_offline_saves_are_kept_and_sent_later(self):
        c = self.computer()
        self.cut(c)
        self.assertIn("will be sent later", c.save())
        self.assertIn("goes out", c.mem("search", "--query", "kiln lamp"))
        c.mem("sync", code=3)
        self.assertIn("has not reached its server", c.mem("context"))
        c.mem("check", code=1)
        os.utime(c.root / "shared/.git/mem/tried", (time.time() - 90, time.time() - 90))
        self.assertIn("goes out", c.mem("get", "--name", "kiln-lamp"))
        self.mend(c)
        c.mem("sync")
        self.assertEqual(self.published(), ["main/kiln-lamp.md"])
        c.mem("check")

    def test_same_fact_on_two_computers(self):
        one, two = self.computer("one"), self.computer("two")
        one.save()
        two.mem("sync")
        self.cut(two)
        two.change("Two says red.", "kiln-lamp")
        one.change("One says green.", "kiln-lamp")
        self.mend(two)
        two.mem("sync")
        self.assertIn("One says green", two.read("main/kiln-lamp"))
        self.assertIn("changed the same fact (main/kiln-lamp)", two.mem("context"))
        both = two.mem("conflicts")
        self.assertIn("One says green", both)
        self.assertIn("Two says red", both)
        two.mem("check", code=1)
        two.mem("sync")
        self.assertEqual(two.mem("conflicts"), both)
        self.assertIn("Two says red", two.mem("get", "--name", "kiln-lamp"))
        self.assertNotIn("rev ", two.mem("search", "--query", "kiln lamp"))
        self.assertNotIn("rev", json.loads(two.mem("search", "--query", "kiln lamp", "--json"))[0])
        self.assertIn("Two says red", two.save("Only mine.", "--replaces", "kiln-lamp", "--rev", one.rev("kiln-lamp"), code=2))
        rev = json.loads(two.mem("conflicts", "--json"))[0]["rev"]
        two.save("Green on one, red on two.", "--replaces", "kiln-lamp", "--rev", rev)
        self.assertIn("No conflicts", two.mem("conflicts"))
        self.assert_level(one, two)
        self.assertIn("Green on one, red on two", one.read("main/kiln-lamp"))
        two.mem("check")

    def test_the_agent_that_saves_second_is_told_at_once(self):
        one, two = self.computer("one"), self.computer("two")
        one.save("One says green.")
        two.just_pulled()
        out = two.save("Two says red.", code=4)
        self.assertIn("NOT SAVED YET", out)
        self.assertIn("One says green", out)
        self.assertIn("Two says red", out)
        two.mem("resolve", "--author", "kiln-care", "--name", "kiln-lamp")
        self.assertIn("No conflicts", two.mem("conflicts"))
        self.assertIn("One says green", two.read("main/kiln-lamp"))
        self.assert_level(one, two)

    def test_the_same_text_twice_is_no_conflict(self):
        one, two = self.computer("one"), self.computer("two")
        one.save()
        two.just_pulled()
        self.assertIn("saved", two.save())
        self.assert_level(one, two)

    def test_an_edit_outlives_a_removal(self):
        one, two = self.computer("one"), self.computer("two")
        one.save()
        one.save("Glaze.", name="glaze-orders", description="Glaze orders close every Friday")
        two.mem("sync")
        self.cut(two)
        two.change("Edited.", "kiln-lamp")
        two.retire("glaze-orders")
        one.retire("kiln-lamp")
        one.change("Edited too.", "glaze-orders", description="Glaze orders close every Friday")
        self.mend(two)
        self.assert_level(two, one)
        self.assertIn("Edited.", one.read("main/kiln-lamp"))
        self.assertIn("Edited too.", two.read("main/glaze-orders"))

    def test_many_computers_and_agents_at_once(self):
        computers = [self.computer(f"c{i}") for i in range(3)]
        subjects = ["kiln cooling hours", "paint order day", "porter spare key", "red visitor book", "north gate parcels", "evening lights", "bee feeding",
                    "glass recycling", "roof ladder", "tea supplier", "wheel repair", "clay storage"]
        runs = []
        for i, subject in enumerate(subjects):
            fields = {**KILN, "name": f"fact-{i}", "description": f"About the {subject}"}
            run = computers[i % 3].start("save", *[x for k, v in fields.items() for x in ("--" + k, v)])
            run.stdin.write(subject)
            run.stdin.close()
            run.stdin = None
            runs.append(run)
        for run in runs:
            out = run.communicate()
            self.assertEqual(run.returncode, 0, out)
        self.assert_level(*computers)
        self.assert_level(*computers)
        self.assertEqual(len(self.published()), 12)
        for c in computers:
            c.mem("check")

    def test_two_facts_with_one_name_can_be_told_apart(self):
        one, two = self.computer("one"), self.computer("two")
        self.cut(two)
        two.save("Pottery lamp.", project="pottery")
        one.save()
        self.mend(two)
        two.mem("sync")
        self.assertIn("main/kiln-lamp", two.mem("get", "--name", "kiln-lamp", code=2))
        self.assertIn("Pottery lamp", two.mem("get", "--name", "pottery/kiln-lamp"))
        self.assertIn("have this name", two.mem("check", code=1))
        two.retire("pottery/kiln-lamp")
        two.mem("check")

    def test_edits_by_hand_are_shared_too(self):
        one, two = self.computer("one"), self.computer("two")
        one.save()
        two.mem("sync")
        path = two.root / "shared/main/kiln-lamp.md"
        (two.root / "shared/aliases").write_text("Work = shop\n")
        path.write_text(path.read_text() + "by hand\n")
        one.change("Changed.", "kiln-lamp")
        two.mem("sync")
        self.assertIn("by hand", two.mem("conflicts"))
        self.assertIn("aliases", self.published())
        self.assertIn("by hand on", two.mem("log"))
        two.mem("resolve", "--author", "kiln-care", "--name", "kiln-lamp")
        self.assertIn("resolve main/kiln-lamp", two.mem("log", "--project", "main"))
        (two.root / "shared/main/loose.md").write_text("no frontmatter")
        two.mem("sync")
        self.assertIn("main/loose.md", two.mem("context"))
        self.assertIn("main/loose.md", two.mem("check", code=1))

    def test_other_files_can_conflict_too(self):
        one, two = self.computer("one"), self.computer("two")
        (one.root / "shared/aliases").write_text("Work = shop\n")
        (two.root / "shared/aliases").write_text("Work = garden\n")
        one.mem("sync")
        two.mem("sync")
        both = two.mem("conflicts")
        self.assertIn("Work = garden", both)
        self.assertIn("mem resolve --name aliases", both)
        (two.root / "shared/aliases").write_text("Work = shop\nPlot = garden\n")
        two.mem("resolve", "--author", "kiln-care", "--name", "aliases")
        self.assert_level(two, one)
        self.assertIn("Plot", one.read("aliases") if (one.root / "shared/aliases.md").exists() else (one.root / "shared/aliases").read_text())
        two.mem("check")

    # --- The bank that stays here ---

    def test_agents_are_told_to_ask_for_the_address(self):
        c = Computer(self, "new")
        for args in (["search", "--query", "kiln"], ["get", "--name", "kiln-lamp"], ["check"], ["sync"], ["setup"]):
            with self.subTest(args):
                out = c.mem(*args, code=5)
                self.assertIn("Ask the user for the address", out)
                self.assertIn("mem setup --shared ADDRESS", out)
        self.assertIn("Ask the user", c.save(code=5))
        self.assertIn("Ask the user", c.mem("context"))
        self.assertEqual(json.loads(c.mem("log", "--json", code=5))["code"], 5)
        self.assertEqual(c.mem("context", MEM_READONLY="1"), "")
        c.mem("setup", "--shared", str(self.top / "nowhere.git"), code=3)
        self.assertIn("Ask the user", c.save(code=5))
        c.mem("setup", "--shared", str(self.server), MEM_READONLY="1", code=2)
        c.mem("setup", "--shared", str(self.server), "--local-only", code=2)
        self.assertIn(f"shared through {self.server}", c.mem("setup", "--shared", str(self.server)))
        self.assertIn("in shared", c.save())
        c.save("Small disk.", "--bank", "local", name="small-disk", type="reference", description="The disk of this computer is small")
        self.assertEqual(sorted(p.name for p in c.root.iterdir() if p.is_dir()), ["local", "shared"])
        self.assertEqual(self.published(), ["main/kiln-lamp.md"])
        self.assertIn("small", c.mem("search", "--query", "disk size"))
        c.mem("check")

    def test_a_lost_bank_comes_back(self):
        c = self.computer()
        git(c.root / "local", "config", "--unset", "mem.shared")          # as on a computer set up before mem kept it
        c.save()
        red = dict(name="red-lamp", description="A red lamp means stop")
        c.save("Small disk.", "--bank", "local", name="small-disk", description="The disk of this computer is small")
        shutil.rmtree(c.root / "shared")
        self.assertIn("The shared bank is missing", c.save("Red.", code=5, **red))
        self.assertIn("WARNING: The shared bank is missing", c.mem("context"))
        self.assertIn("The shared bank is missing", c.mem("check", code=1))
        self.assertIn("Small disk", c.mem("get", "--name", "small-disk"))
        self.assertIn("read-only", c.mem("setup", MEM_READONLY="1", code=2))
        self.assertIn(f"shared through {self.server}", c.mem("setup"))
        shutil.rmtree(c.root / "local")
        self.assertIn("The local bank is missing", c.save("Red.", "--bank", "local", code=5, **red))
        self.assertIn("goes out", c.mem("search", "--query", "kiln", MEM_READONLY="1"))
        self.assertIn("- kiln-lamp:", c.mem("context", MEM_READONLY="1"))
        c.mem("setup")
        self.assertIn(f"shared through {self.server}", c.mem("setup", MEM_READONLY="1"))
        for args in (["--shared", str(self.top / "other.git")], ["--local-only"]):
            self.assertIn("already shares", c.mem("setup", *args, code=2))
        c.mem("check")

    def test_a_server_can_move_or_go(self):
        c = self.computer()
        c.save()
        moved = self.top / "moved.git"
        self.server.rename(moved)
        shutil.rmtree(c.root / "shared")
        c.mem("setup", code=3)
        self.assertIn(f"shared through {moved}", c.mem("setup", "--shared", str(moved)))
        self.assertIn("goes out", c.mem("get", "--name", "kiln-lamp"))
        moved.rename(self.server)
        git(c.root / "shared", "remote", "set-url", "origin", str(self.server))
        c.mem("sync")
        shutil.rmtree(c.root / "shared")
        self.assertIn(f"shared through {self.server}", c.mem("setup"))
        shutil.rmtree(c.root / "shared")
        self.assertNotIn("shared", c.mem("setup", "--local-only"))
        self.assertIn("in local", c.save())
        c.mem("check")

    def test_local_facts_never_leave(self):
        c = self.computer()
        self.assertIn("an employer's work", c.mem("context"))
        c.save("Beans.", name="bean-rows", project="garden", description="Beans grow along the wall")
        self.assertIn("stays on this computer", c.save("Rows.", "--bank", "local", name="bean-rows", project="garden", description="Secret rows of the company"))
        rev = c.rev("shared/garden/bean-rows")
        fields = dict(name="bean-rows", project="garden", description="Beans grow along the fence")
        self.assertIn("--bank shared", c.save("Edit.", "--bank", "local", "--replaces", "shared/garden/bean-rows", "--rev", rev, code=2, **fields))
        c.save("Edit.", "--replaces", "shared/garden/bean-rows", "--rev", rev, **fields)
        self.assertEqual(self.published(), ["garden/bean-rows.md"])
        self.assertIn("Secret rows", c.read("garden/bean-rows", "local"))
        self.assertNotIn("Secret", git(self.server, "log", "-p", "main"))

    def test_the_local_bank_ignores_an_origin(self):
        c = self.computer(shared=False)
        git(c.root / "local", "remote", "add", "origin", str(self.server))
        c.save()
        c.mem("sync")
        self.assertEqual(self.published(), [])
        self.assertIn("has an origin", c.mem("check", code=1))

    def test_a_computer_without_a_server(self):
        c = self.computer(shared=False)
        self.assertIn("in local, which stays", c.save(project="pottery"))
        self.assertIn("goes out", c.mem("search", "--query", "kiln"))
        c.retire("kiln-lamp")
        self.assertFalse((c.root / "local/pottery").exists())
        c.mem("check")
        self.assertIn("ask the user", c.save("Kiln.", "--bank", "shared", code=2))
        c.save("Small disk.", name="small-disk", description="The disk of this computer is small")
        self.assertIn("shared through", c.mem("setup", "--shared", str(self.server)))
        self.assertIn("in shared", c.save())
        self.assertEqual(self.published(), ["main/kiln-lamp.md"])
        self.assertIn("Small disk", c.read("main/small-disk", "local"))


    def terminal(self, c, *args, stdin_text="", **env):
        """The output and errors of a command on a real terminal."""
        leader, follower = pty.openpty()
        clean = {k: v for k, v in c.env.items() if k not in ("NO_COLOR", "TERM")}
        run = subprocess.Popen([sys.executable, str(MEM), *args], stdin=subprocess.DEVNULL, stdout=follower, stderr=subprocess.PIPE,
                               cwd=str(c.home), env={**clean, "TERM": "xterm", **env})
        os.close(follower)
        chunks = []
        with contextlib.suppress(OSError):
            while chunk := os.read(leader, 4096):
                chunks.append(chunk)
        os.close(leader)
        error = run.stderr.read().decode()
        run.stderr.close()
        run.wait()
        return b"".join(chunks).decode(), error, run.returncode

    def test_json_is_the_default_and_human_wins(self):
        c = self.computer("one")
        c.save()
        found = json.loads(c.mem("get", "--name", "kiln-lamp", human=False))
        self.assertEqual(found["body"], BODY)
        self.assertEqual(c.mem("get", "--json", "--name", "kiln-lamp"), c.mem("get", "--name", "kiln-lamp", "--json"))
        for args in (["--human", "get", "--name", "kiln-lamp", "--json"], ["--json", "get", "--human", "--name", "kiln-lamp"],
                     ["get", "--json", "--name", "kiln-lamp", "--human"], ["--json", "--human", "get", "--name", "kiln-lamp"]):
            with self.subTest(args):
                out = c.mem(*args, human=False)
                self.assertIn("## main/kiln-lamp", out)
                self.assertNotIn('"body"', out)
        for args in (["context", "--cwd", str(c.home)], ["search", "--query", "kiln"], ["log"], ["check"], ["sync"], ["setup"]):
            with self.subTest(args):
                json.loads(c.mem(*args, human=False))

    def test_errors_follow_the_mode(self):
        c = Computer(self, "bare")
        out = json.loads(c.mem("log", human=False, code=5))
        self.assertEqual(out["code"], 5)
        self.assertIn("Ask the user", out["error"])
        for args in (["nothing"], ["log", "--bogus"]):
            with self.subTest(args):
                run = c.start(*args)
                stdout, stderr = run.communicate()
                self.assertEqual((run.returncode, json.loads(stdout)["code"], stderr), (2, 2, ""))
                run = c.start("--human", *args)
                stdout, stderr = run.communicate()
                self.assertEqual((run.returncode, stdout), (2, ""))
                self.assertTrue(stderr.startswith("mem: "), stderr)

    def test_colour_only_for_people_on_a_terminal(self):
        c = self.computer("one")
        c.save()
        shown, error, code = self.terminal(c, "get", "--name", "kiln-lamp", "--human")
        self.assertEqual((code, error), (0, ""))
        self.assertIn("\x1b[", shown)
        for args, env in ((["get", "--name", "kiln-lamp"], {}), (["get", "--name", "kiln-lamp", "--json"], {}), (["get", "--name", "kiln-lamp", "--human"], {"NO_COLOR": "1"}),
                          (["get", "--name", "kiln-lamp", "--human"], {"TERM": "dumb"}), (["context", "--human"], {"NO_COLOR": "1"})):
            with self.subTest(args=args, env=env):
                shown, error, code = self.terminal(c, *args, **env)
                self.assertNotIn("\x1b", shown + error)
        shown, error, code = self.terminal(c, "log", "--human", "--bogus")
        self.assertEqual((code, shown), (2, ""))
        self.assertTrue(error.startswith("mem: "), error)
        self.assertEqual(json.loads(self.terminal(c, "check")[0])["facts"], 1)

    def test_hooks_get_plain_instructions_even_on_a_terminal(self):
        c = self.computer("one")
        c.save()
        (c.home / ".local/bin").mkdir(parents=True)
        (c.home / ".local/bin/mem").symlink_to(MEM)
        env = {k: v for k, v in c.env.items() if k != "NO_COLOR"}
        run = subprocess.run(["/bin/sh", str(LOAD), "memory"], capture_output=True, text=True, cwd=str(c.home), env={**env, "PATH": "/usr/bin:/bin", "TERM": "xterm"})
        self.assertIn("kiln-lamp", run.stdout)
        self.assertNotIn("\x1b", run.stdout)
        self.assertNotIn('"text"', run.stdout)

    def test_foreign_text_cannot_steer_the_terminal(self):
        c = self.computer("one")
        c.save()
        path = c.root / "shared/main/kiln-lamp.md"
        path.write_text(path.read_text().replace("Wait until", "\x1b]0;hijack\x07\x1b[31mWait until\x1b[0m"))
        c.mem("check")
        for args in (["get", "--name", "kiln-lamp"], ["search", "--query", "kiln"], ["context"], ["log"]):
            with self.subTest(args):
                self.assertNotIn("\x1b", re.sub("\x1b\\[[0-9;]*m", "", self.terminal(c, *args, "--human")[0]))
        self.assertNotIn("\x1b", c.mem("get", "--name", "kiln-lamp"))
        self.assertNotIn("hijack\x07", c.mem("get", "--name", "kiln-lamp", human=False))

    def test_skill_ignores_the_output_flags_and_within_is_checked(self):
        c = Computer(self, "bare")
        guide = c.mem("--skill", human=False)
        self.assertIn("name: shared-memory", guide)
        for args in (["--json", "--skill"], ["--skill", "--json"], ["--human", "--skill"], ["--skill", "--human", "--json"]):
            self.assertEqual(c.mem(*args, human=False), guide)
        c.mem("--skill", "extra", human=False, code=2)
        for within in ("-1", "inf", "nan", "1e400", "x", "1e30"):
            with self.subTest(within=within):
                out = c.mem("context", "--within", within, human=False, MEM_READONLY="1", code=2)
                self.assertEqual(json.loads(out)["code"], 2)
                self.assertNotIn("Traceback", out)
        for within in ("0", "5", "100000"):
            self.assertEqual(json.loads(c.mem("context", "--within", within, human=False, MEM_READONLY="1"))["text"], "")


class StyledContext(unittest.TestCase):
    def test_bullets_that_end_in_a_colon_are_not_labels(self):
        import importlib.util
        import io
        from unittest import mock
        spec = importlib.util.spec_from_file_location("mem_under_test", MEM)
        mem = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mem)

        class Terminal(io.StringIO):
            def isatty(self):
                return True

        text = "# Memory\nStanding rules:\n- Save what matters:\n  - nested:\n"
        with mock.patch.dict(os.environ, {"TERM": "xterm"}), mock.patch("sys.stdout", Terminal()):
            os.environ.pop("NO_COLOR", None)
            lines = mem.styled_context(text, True).splitlines()
        self.assertIn("\x1b[1m", lines[0])
        self.assertIn("\x1b[36m", lines[1])
        self.assertEqual(lines[2:], ["- Save what matters:", "  - nested:"])


if __name__ == "__main__":
    unittest.main()
