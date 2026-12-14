"""Tasks master discovery: endpoints, cached probes, conflicts and the marker."""
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from rexbackend.tasks import discovery  # noqa: E402

LISTING = """{"hosts":[{"host":{"label":"studio","endpoints":["tailnet://studio","ssh://alice@studio"]}},
  {"host":{"label":"rigrex","endpoints":["ssh://rigrex"]}},{"host":{"label":"dup","endpoints":["ssh://rigrex"]}}]}"""


class DiscoveryTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        env = patch.dict(os.environ, XDG_STATE_HOME=directory.name)
        env.start()
        self.addCleanup(env.stop)

    def test_destinations_and_candidates(self):
        self.assertEqual(discovery.ssh_destination("ssh://rigrex"), "rigrex")
        self.assertEqual(discovery.ssh_destination("ssh://alice@devbox"), "alice@devbox")
        self.assertEqual(discovery.ssh_destination("ssh://alice@devbox:2222"), "ssh://alice@devbox:2222")
        self.assertIsNone(discovery.ssh_destination("ssh://-oProxyCommand=x"), "option-like hosts are refused")
        self.assertIsNone(discovery.ssh_destination("tailnet://box"))
        found = discovery.candidates(LISTING)
        self.assertEqual(found, [{"label": "studio", "dest": "alice@studio"}, {"label": "rigrex", "dest": "rigrex"}])

    def test_cached_probes(self):
        found = discovery.candidates(LISTING)
        listed, probes, later = [found], [0], [0]

        def probe_all(candidates):
            probes[0] += 1
            return {c["dest"] for c in candidates if c["dest"] == "rigrex"}

        def refresh_later():
            later[0] += 1
        with patch.object(discovery, "candidates", lambda: listed[0]), \
                patch.object(discovery, "probe_all", probe_all), patch.object(discovery, "refresh_later", refresh_later):
            master, _ = discovery.discover_master(1000)
            self.assertEqual((master["dest"], master["label"], master["via"]), ("rigrex", "rigrex", "hosts"))
            self.assertEqual(discovery.discover_master(1100)[0]["dest"], "rigrex")
            self.assertEqual(probes[0], 1, "the cache answers without probing")
            self.assertEqual(discovery.discover_master(1000 + discovery.TTL + 1)[0]["dest"], "rigrex")
            self.assertEqual((probes[0], later[0]), (1, 1), "an expired master refreshes in the background")

            # A miss is cached until the host list changes.
            discovery.forget()
            probes[0] = 0
            with patch.object(discovery, "probe_all", lambda c: probes.__setitem__(0, probes[0] + 1) or set()):
                none, reason = discovery.discover_master(5000)
                self.assertIsNone(none)
                self.assertIsInstance(reason, str)
                self.assertIsNone(discovery.discover_master(5100)[0], "a recent miss is cached")
                self.assertEqual(probes[0], 1)
                listed[0] = found + [{"label": "new", "dest": "newhost"}]
                discovery.discover_master(5200)
                self.assertEqual(probes[0], 2, "a changed host list probes again")

            # Two marked hosts: the first label wins and the conflict is reported.
            discovery.forget()
            listed[0] = [{"label": "zeta", "dest": "zeta"}, {"label": "alpha", "dest": "alpha"}]
            with patch.object(discovery, "probe_all", lambda c: {"zeta", "alpha"}):
                master, _ = discovery.discover_master(6000)
                self.assertEqual((master["label"], len(master["conflict"])), ("alpha", 2))
            with patch.object(discovery, "probe_all", lambda c: {"zeta"}):
                self.assertEqual(discovery.reprobe(6100)["label"], "zeta", "reprobe forgets the cache")

    def test_dead_hosts_stay_within_the_budget(self):
        started = time.monotonic()
        hits = discovery.probe_all([{"label": "refused", "dest": "ssh://127.0.0.1:1"},
                                    {"label": "blackhole", "dest": "ssh://192.0.2.1"},
                                    {"label": "refused2", "dest": "ssh://127.0.0.1:9"}])
        self.assertEqual(hits, set())
        self.assertLessEqual(time.monotonic() - started, discovery.BUDGET + 2)

    def test_marked_host_is_its_own_master(self):
        discovery.mark_master()
        self.assertTrue(discovery.is_marked())
        self.assertEqual(discovery.discover_master(9000)[0]["dest"], "self")
        discovery.mark_master(False)
        self.assertFalse(discovery.is_marked())


if __name__ == "__main__":
    unittest.main()
