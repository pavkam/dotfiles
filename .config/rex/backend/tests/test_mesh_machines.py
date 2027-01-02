"""On-demand inventory. No link needs to publish machine data to keep delivering mail."""
import asyncio
import json
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_mesh_protocol import Case
from rexbackend.mesh import UNKNOWN, MeshError, Unreachable
from rexbackend.mesh import machines
from rexbackend.mesh.human import view


SAMPLE = dict(cores=4, cpu_pct=21.3, load_1m=1.0, mem_total_bytes=20, mem_used_bytes=9,
              disk_free_bytes=92, disk_total_bytes=234)


class Machine(unittest.TestCase):
    def test_capacity_type_and_installed_harnesses(self):
        for system, expected in (("Darwin", "macos"), ("Linux", "linux"), ("Windows", "windows"), ("iOS", "ios")):
            with mock.patch.object(machines.platform, "system", return_value=system), \
                    mock.patch.object(machines.shutil, "which", side_effect=lambda h: h == "codex"), \
                    mock.patch.object(machines, "probe_local", return_value=SAMPLE):
                row = machines.sample()
            self.assertEqual(row["os"], expected)
            self.assertEqual(row["harnesses"], ["codex"])
            self.assertEqual((row["cpu_free_pct"], row["mem_free_bytes"], row["disk_free_bytes"]), (78.7, 11, 92))
            self.assertTrue(row["updated"] <= time.time())

    def test_policy_is_typed_and_deny_wins(self):
        with mock.patch.dict(os.environ, MESH_MACHINE=json.dumps({
                "details": "Work only", "allow_projects": ["App", "Site"], "deny_projects": ["site"]})):
            policy = machines.policy()
        self.assertEqual(policy["details"], "Work only")
        self.assertTrue(machines.permits(policy, "app"))
        self.assertFalse(machines.permits(policy, "other"))
        self.assertFalse(machines.permits(policy, "SITE"))
        self.assertFalse(machines.permits({**policy, "spawn": False}, "App"))

    def test_broken_settings_never_permit_spawning_or_echo_unknown_fields(self):
        for bad in ("not json", "[]", "false", '{"spawn":"no"}', '{"deny_projects":"App"}',
                    '{"spawn":true,"secret":"private"}', '{"details":"a\\nb"}', '{"deny_projects":["*"]}'):
            with self.subTest(bad=bad), mock.patch.dict(os.environ, MESH_MACHINE=bad):
                row = machines.policy()
                self.assertFalse(row["spawn"])
                self.assertNotIn("private", json.dumps(row))
                self.assertIn("mesh.machine", row["error"])

    def test_config_yaml_sets_the_policy_and_the_environment_beats_it(self):
        with tempfile.TemporaryDirectory() as root, mock.patch.dict(os.environ, DOTFILES_CONFIG=f"{root}/config.yaml"):
            os.environ.pop("MESH_MACHINE", None)
            config = Path(root) / "config.yaml"
            config.write_text("mesh:\n  machine:\n    spawn: false\n    details: No new work\n"
                              "    deny_projects: [secret]\n")
            policy = machines.policy()
            self.assertEqual((policy["spawn"], policy["details"]), (False, "No new work"))
            self.assertFalse(machines.permits({**policy, "spawn": True}, "secret"))
            with mock.patch.dict(os.environ, MESH_MACHINE='{"details":"From the environment"}'):
                self.assertEqual(machines.policy()["details"], "From the environment")
            # Broken settings fail closed: a key the policy does not know, a wrong type, a file that does not parse.
            for bad in ("mesh:\n  machine:\n    spawn: maybe\n", "mesh:\n  machine:\n    colour: red\n",
                        "mesh:\n  machine: nonsense\n", "mesh:\n\tx: 1\n"):
                config.write_text(bad)
                with self.subTest(bad=bad):
                    self.assertFalse(machines.policy()["spawn"])
                    self.assertIn("error", machines.policy())
            config.unlink()
            self.assertEqual(machines.policy()["spawn"], machines.rules({})["spawn"])


class Inventory(Case):
    async def test_pane_keeps_its_selection_during_a_capacity_refresh(self):
        machines_here = self.directory.machines
        traffic = {"op": "traffic", "node": "", "after": 0}
        for settings, local, remote in (('{"remote_spawn":false}', True, False),
                                        ('{"remote_spawn":true}', True, True),
                                        ('{"spawn":false}', False, False)):
            with self.subTest(settings=settings), mock.patch.dict(os.environ, MESH_MACHINE=settings), \
                    mock.patch.object(machines, "probe_local", side_effect=[SAMPLE, {**SAMPLE, "cores": 8}]):
                machines_here.cache.clear()
                first = await machines_here.get("here")
                self.assertIs(first["spawn"], remote)
                expected = {**first, "spawn": local}
                machines_here.cache["here"] = (time.monotonic() - machines.CACHE_SECONDS - 1, first)
                pane = await self.directory.command({"op": "overview"})
                self.assertEqual(pane["nodes"][0]["machine"], expected)
                self.assertIn("here", machines_here.tasks)
                self.assertIs(machines_here.cache["here"][1]["spawn"], remote)
                self.assertIsNone((await self.directory.receive("peer", traffic))["machine"])

                fresh = (await self.directory.receive("peer", {"op": "machine"})).copy()
                self.assertEqual(fresh["cores"], 8)
                self.assertIs(fresh["spawn"], remote)
                row, = await self.directory.command({"op": "machines"})
                self.assertIs(row["spawn"], local)
                pane = await self.directory.command({"op": "overview"})
                self.assertEqual(pane["nodes"][0]["machine"], {**fresh, "spawn": local})
                self.assertEqual((await self.directory.receive("peer", traffic))["machine"], fresh)

    async def test_pane_reuses_the_traffic_request_and_drops_bad_machine_data(self):
        network = self.directory.network
        network.table["peer"] = (("here", "peer"), [])
        with mock.patch.object(machines, "probe_local", return_value=SAMPLE):
            await self.directory.machines.get("here")
            answer = await self.directory.receive("peer", {"op": "traffic", "node": "", "after": 0})
        self.assertIn("machine", answer)
        with mock.patch.object(network, "call", return_value=answer) as send:
            await self.directory.command({"op": "overview"})
            await asyncio.gather(*self.directory.traffic.tasks.values())
            self.assertEqual(send.await_count, 1)
            self.assertEqual(send.await_args.args[1]["op"], "traffic")
            answer["machine"] = {"os": 123}
            pane = await self.directory.command({"op": "overview"})
            self.assertEqual(pane["nodes"][1]["machine"]["mem_free_bytes"], 11)
            await asyncio.gather(*self.directory.traffic.tasks.values())
            self.assertNotIn("peer", self.directory.traffic.pause)

    async def test_parallel_requests_share_a_sample_and_the_pane_uses_it(self):
        with mock.patch.object(machines, "probe_local", return_value=SAMPLE) as probe:
            a, b = await asyncio.gather(*[self.directory.command({"op": "machines"}) for _ in range(2)])
            self.assertEqual(a, b)
            self.assertEqual(a[0]["host"], "here")
            self.assertTrue(a[0]["online"])
            self.assertEqual(a[0]["agents"], 2)
            for label in ("CPU free", "memory free", "disk free", "spawn"):
                self.assertIn(label, view("machines", a))
            pane = await self.directory.command({"op": "overview"})
            self.assertEqual(pane["nodes"][0]["machine"]["mem_free_bytes"], 11)
            self.assertEqual(probe.call_count, 1)
            self.assertEqual((await self.directory.receive("peer", {"op": "machine"}))["cpu_free_pct"], 78.7)
            self.assertEqual(probe.call_count, 1)

    async def test_local_inventory_does_not_change_what_peers_receive(self):
        with mock.patch.dict(os.environ, MESH_MACHINE='{"remote_spawn":false}'), \
                mock.patch.object(machines, "probe_local", return_value=SAMPLE):
            row, = await self.directory.command({"op": "machines"})
            self.assertTrue(row["spawn"])
            pane = await self.directory.command({"op": "overview"})
            self.assertTrue(pane["nodes"][0]["machine"]["spawn"])
            self.assertFalse((await self.directory.receive("peer", {"op": "machine"}))["spawn"])
            traffic = await self.directory.receive("peer", {"op": "traffic", "node": "", "after": 0})
            self.assertFalse(traffic["machine"]["spawn"])

    async def test_no_new_workers_still_allows_mail_for_a_permitted_project(self):
        with mock.patch.dict(os.environ, MESH_MACHINE='{"spawn":false,"allow_projects":["app"]}'), \
                mock.patch.object(machines, "probe_local", return_value=SAMPLE):
            app, = await self.directory.command({"op": "machines", "project": "app"})
            other, = await self.directory.command({"op": "machines", "project": "other"})
        self.assertTrue(app["project_allowed"])
        self.assertFalse(app["spawn"])
        self.assertIn("disabled", view("machines", [app]))
        self.assertFalse(other["project_allowed"])

    async def test_outages_refusals_and_bad_replies_remain_visible_and_ineligible(self):
        network = self.directory.network
        for host in ("refuses", "bad", "away", "secret"):
            network.table[host] = (("here", host), [])
        network.diallers["other"] = ("Other", None)
        network.learned["computer"] = "refuses"
        network.diallers["computer"] = ("Computer", None)

        async def answer(host, doc):
            self.assertEqual(doc, {"op": "machine"})
            if host == "refuses":
                raise MeshError(UNKNOWN)
            if host == "away":
                raise Unreachable("timeout")
            if host == "bad":
                return {"os": "os", "spawn": True, "cpu_free_pct": float("inf")}
            return {**machines.sample(), "secret": "not published"}

        with mock.patch.object(network, "call", side_effect=answer), \
                mock.patch.object(machines, "probe_local", return_value=SAMPLE):
            rows = {r["host"]: r for r in await self.directory.command({"op": "machines"})}
        self.assertEqual(set(rows), {"here", "refuses", "bad", "away", "other", "secret"})
        self.assertEqual(rows["refuses"]["rex_host"], "Computer")
        self.assertFalse(rows["other"]["online"])
        for host in ("refuses", "bad", "away", "other"):
            self.assertFalse(rows[host]["spawn"])
            self.assertIn("error", rows[host])
        self.assertNotIn("secret", rows["secret"])
        self.assertEqual(rows["secret"]["cpu_free_pct"], 78.7)
