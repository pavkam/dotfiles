"""mem from the outside: temporary computers that share a bare repository, no network."""
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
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

    def start(self, *args, cwd=None, **env):
        return subprocess.Popen([sys.executable, str(MEM), *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                cwd=str(cwd or self.home), env={**self.env, **env})

    def mem(self, *args, stdin="", code=0, **options):
        run = self.start(*args, **options)
        out = "".join(run.communicate(stdin))
        self.test.assertEqual(run.returncode, code, out)
        return out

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
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.top = Path(scratch.name).resolve()
        self.server = self.top / "server.git"
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(self.server)], check=True)
        seed = self.top / "seed"
        subprocess.run(["git", "init", "-q", "-b", "main", str(seed)], check=True)
        git(seed, "commit", "-q", "--allow-empty", "-m", "start")
        git(seed, "push", "-q", str(self.server), "main")

    def computer(self, name="one", shared=True, local=None):
        computer = Computer(self, name)
        if shared:
            computer.mem("bank", "--add", "shared", "--from", str(self.server))
        if local:
            computer.mem("bank", "--add", "work", "--private", local)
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
        c.mem("retire", "--author", "kiln-care", "--name", "kiln-lamp", "--reason", "lamp removed")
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
        self.assertNotIn("End of the firing", found)
        self.assertIn("End of the firing", c.mem("get", "--name", "firing-guide"))
        c.save("a" * 50001, type="doc", name="too-long", code=2)

    def test_replace_renames_and_moves(self):
        c = self.computer()
        c.save()
        c.save("The lamp is red now.", "--replaces", "kiln-lamp", name="kiln-red-lamp", project="pottery")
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
        for args in (("retire", "--author", "kiln-care", "--name", "kiln-lamp", "--reason", "x"), ("backup", "--dir", str(self.top / "b")), ("bank", "--add", "more"), ("resolve", "--author", "kiln-care", "--name", "x"),
                     ("save", "--author", "kiln-care", "--type", "user", "--project", "main", "--name", "new-one", "--description", "d")):
            self.assertIn("read-only", c.mem(*args, stdin="x", code=2, MEM_READONLY="1"))
        self.assertIn("kiln-lamp", c.mem("search", "--query", "kiln", MEM_READONLY="1"))
        self.assertNotIn("mem save", c.mem("context", MEM_READONLY="1"))

    def test_failed_commit_puts_files_back(self):
        c = self.computer()
        c.save()
        (c.root / "shared/.git/index.lock").write_text("")
        c.save("Changed.", "--replaces", "kiln-lamp", code=3)
        c.save("Glaze.", name="glaze-orders", description="Glaze orders close every Friday", code=3)
        self.assertIn("goes out", c.read("main/kiln-lamp"))
        self.assertFalse((c.root / "shared/main/glaze-orders.md").exists())

    def test_commits_only_its_own_file(self):
        c = self.computer()
        (c.root / "shared/notes.txt").write_text("mine")
        git(c.root / "shared", "add", "notes.txt")
        c.save()
        self.assertEqual(self.published(), ["main/kiln-lamp.md"])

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
        c = self.computer("none", shared=False)
        self.assertEqual(c.mem("context"), "")
        c.save(code=2)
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
        bundle, = (self.top / "backups").glob("*.bundle")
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
        (c.home / ".local/bin/mem").unlink()
        run = subprocess.run(["/bin/sh", str(LOAD)], capture_output=True, text=True, cwd=str(c.home), env=env)
        self.assertEqual((run.returncode, "Memory" in run.stdout, run.stderr), (0, False, ""))

    def test_every_change_names_its_author(self):
        c = self.computer(local="company")
        fields = [x for k, v in KILN.items() if k != "author" for x in ("--" + k, v)]
        self.assertIn("--author", c.mem("save", *fields, stdin=BODY, code=2))
        for author in ("", "x", "Claude", "agent", "a <b>", "two\nlines", "a" * 61):
            c.mem("save", "--author", author, *fields, stdin=BODY, code=2)
        self.assertIn("--author", c.mem("retire", "--name", "kiln-lamp", "--reason", "x", code=2))
        self.assertIn("--author", c.mem("resolve", "--name", "kiln-lamp", code=2))
        c.save(BODY, "--bank", "shared", author="Kiln care 2")
        c.save("Glaze.", name="glaze-orders", project="pottery", description="Glaze orders close every Friday", author="glaze-shop")
        self.assertIn("Kiln care 2 <kiln-care-2@", git(self.server, "log", "-1", "--format=%an <%ae>", "main"))
        rows = json.loads(c.mem("log", "--json"))
        self.assertEqual({(r["author"], r["bank"], r["change"]) for r in rows if r["change"] != "start"},
                         {("Kiln care 2", "shared", "save main/kiln-lamp"), ("glaze-shop", "work", "save pottery/glaze-orders")})
        self.assertIn("glaze-shop on", c.mem("log", "--author", "glaze", "--limit", "5"))
        self.assertNotIn("Kiln", c.mem("log", "--project", "pottery"))

    def test_json_everywhere(self):
        one, two = self.computer("one"), self.computer("two")
        ask = lambda c, *args, **options: json.loads(c.mem(*args, "--json", **options))
        fields = [x for k, v in KILN.items() for x in ("--" + k, v)]
        saved = ask(one, "save", *fields, stdin=BODY)
        self.assertEqual((saved["status"], saved["ref"], saved["bank"], saved["sent"]), ("saved", "main/kiln-lamp", "shared", True))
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
        self.assertEqual([b["name"] for b in ask(one, "bank")], ["shared"])
        self.assertEqual(ask(one, "reindex"), {"facts": 1, "meaning": False})
        self.assertEqual(len(ask(one, "backup", "--dir", str(self.top / "b"))["files"]), 1)
        self.assertEqual(ask(one, "get", "--name", "nothing", code=2), {"error": "no memory named nothing", "code": 2})
        self.assertEqual(ask(one, "search", code=2)["code"], 2)
        self.assertEqual(ask(one, "search", "kiln", code=2)["code"], 2)
        self.assertEqual(ask(one, "retire", "--author", "kiln-care", "--name", "kiln-lamp", "--reason", "x")["status"], "retired")

    # --- Several computers ---

    def test_facts_travel_without_being_asked(self):
        one, two = self.computer("one"), self.computer("two")
        one.save()
        self.assertIn("goes out", two.mem("get", "--name", "kiln-lamp"))
        two.save("Glaze.", name="glaze-orders", description="Glaze orders close every Friday")
        os.utime(one.root / "shared/.git/mem/tried", (0, 0))
        self.assertIn("glaze-orders", one.mem("context"))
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
        self.mend(c)
        c.mem("sync")
        self.assertEqual(self.published(), ["main/kiln-lamp.md"])
        c.mem("check")

    def test_same_fact_on_two_computers(self):
        one, two = self.computer("one"), self.computer("two")
        one.save()
        two.mem("sync")
        self.cut(two)
        two.save("Two says red.", "--replaces", "kiln-lamp")
        one.save("One says green.", "--replaces", "kiln-lamp")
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
        two.save("Green on one, red on two.", "--replaces", "kiln-lamp")
        self.assertIn("No conflicts", two.mem("conflicts"))
        self.assert_level(one, two)
        self.assertIn("Green on one, red on two", one.read("main/kiln-lamp"))
        two.mem("check")

    def test_the_agent_that_saves_second_is_told_at_once(self):
        one, two = self.computer("one"), self.computer("two")
        one.save("One says green.")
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
        self.assertIn("saved", two.save())
        self.assert_level(one, two)

    def test_an_edit_outlives_a_removal(self):
        one, two = self.computer("one"), self.computer("two")
        one.save()
        one.save("Glaze.", name="glaze-orders", description="Glaze orders close every Friday")
        two.mem("sync")
        self.cut(two)
        two.save("Edited.", "--replaces", "kiln-lamp")
        two.mem("retire", "--author", "kiln-care", "--name", "glaze-orders", "--reason", "closed")
        one.mem("retire", "--author", "kiln-care", "--name", "kiln-lamp", "--reason", "gone")
        one.save("Edited too.", "--replaces", "glaze-orders", name="glaze-orders", description="Glaze orders close every Friday")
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
        self.assertIn("same name", two.mem("check", code=1))
        two.mem("retire", "--author", "kiln-care", "--name", "pottery/kiln-lamp", "--reason", "twice")
        two.mem("check")

    def test_edits_by_hand_are_never_lost(self):
        one, two = self.computer("one"), self.computer("two")
        one.save()
        two.mem("sync")
        path = two.root / "shared/main/kiln-lamp.md"
        path.write_text(path.read_text() + "by hand\n")
        one.save("Changed.", "--replaces", "kiln-lamp")
        two.mem("sync", code=3)
        self.assertIn("by hand", path.read_text())
        self.assertIn("uncommitted", two.mem("check", code=1))

    # --- A bank that stays here ---

    def test_private_work_never_leaves(self):
        c = self.computer(local=r"company\.test")
        self.assertIn("stays on this computer", c.mem("bank"))
        work, home = c.checkout("secret-app", "git@company.test:x/secret-app.git"), c.checkout("garden", "git@home.test:me/garden.git")
        before = git(self.server, "rev-parse", "main")
        self.assertIn("stays on this computer", c.save(cwd=work))
        c.save("Plan.", name="secret-plan", project="secret-app", description="The secret plan of the app", cwd=work)
        c.save("Guess.", name="new-thing", project="unheard-of", description="A project nobody knows", cwd=home)
        c.save("Leak.", "--bank", "shared", name="secret-leak", project="garden", description="Something to leak", cwd=work, code=2)
        self.assertEqual(git(self.server, "rev-parse", "main"), before)
        c.save("Beans.", "--bank", "shared", name="bean-rows", project="garden", description="Beans grow along the wall", cwd=home)
        self.assertEqual(self.published(), ["garden/bean-rows.md"])
        c.save("Peas.", name="pea-rows", project="garden", description="Peas grow near the gate", cwd=home)
        self.assertEqual(len(self.published()), 2)
        c.save("Edit.", "--replaces", "bean-rows", name="bean-rows", project="garden", cwd=work, code=2)
        c.mem("retire", "--author", "kiln-care", "--name", "bean-rows", "--reason", "secret", cwd=work, code=2)
        c.save("Move.", "--replaces", "secret-plan", "--bank", "shared", name="secret-plan", project="garden", cwd=home, code=2)
        text = c.mem("context", cwd=work)
        self.assertIn("never leaves it", text)
        self.assertIn("- secret-plan:", text)
        self.assertNotIn("secret", git(self.server, "log", "-p", "main"))
        self.assertIn("bean", c.mem("search", "--query", "beans wall"))

    def test_a_local_bank_ignores_an_origin(self):
        c = self.computer(shared=False, local="company")
        git(c.root / "work", "remote", "add", "origin", str(self.server))
        c.save()
        c.mem("sync")
        self.assertEqual(self.published(), [])
        self.assertIn("marked as local", c.mem("check", code=1))

    def test_a_computer_with_only_a_local_bank(self):
        c = self.computer(shared=False)
        c.mem("bank", "--add", "mine")
        self.assertIn("in mine, which stays", c.save(project="pottery"))
        self.assertIn("goes out", c.mem("search", "--query", "kiln"))
        c.mem("retire", "--author", "kiln-care", "--name", "kiln-lamp", "--reason", "x")
        c.mem("check")


if __name__ == "__main__":
    unittest.main()
