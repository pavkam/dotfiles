#!/usr/bin/env python3
"""Zero-setup master discovery end to end: task_master_e2e.py without a
configured master. rigrex carries the master marker, rigmac lists rigrex in
its own (sandbox) Rex host list, and rigmac's store finds the master through
its discovery module. Runs on a private rig instance so it never stops sandboxes that
other rig users rely on.
"""
import json, os, subprocess, sys, unittest

os.environ.setdefault("REX_SSH_RIG", os.path.join(os.path.dirname(os.path.realpath(__file__)),
                                                   "..", "..", "..", ".tmp", "sshrig-discovery"))
os.environ.setdefault("REX_SSH_RIG_PORT", "2470")
os.environ["REX_SSH_RIG_ORIGIN"] = "plain"  # the base test asserts on rigrex/rigmac origins
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import ssh_rig  # noqa: E402
import task_master_e2e  # noqa: E402


def marker_path():
    return os.path.join(ssh_rig.sandbox("rigrex")["home"], ".local/state/rex/tasks/master.json")


def route_path():
    return os.path.join(ssh_rig.sandbox("rigmac")["home"], ".local/state/rex/tasks/route.json")


def alias(name):
    return ssh_rig.sandbox(name)["alias"]


class DiscoveryEndToEnd(task_master_e2e.MasterEndToEnd):
    def store(self, host, request, block, viewer=False, check=True):
        # The base test names hosts rigrex/rigmac; this rig instance's ssh
        # aliases carry its port so they never reach the shared rig.
        return super().store(alias(host) if host in ("rigrex", "rigmac") else host, request, block, viewer, check)

    @classmethod
    def set_master(cls, master):
        data = json.loads(cls.saved)
        if master == "rigrex":
            # No setting on rigmac: discovery must find rigrex by its marker.
            data.pop("master", None)
            os.makedirs(os.path.dirname(marker_path()), exist_ok=True)
            with open(marker_path(), "w") as f:
                json.dump({"master": True, "host": "rigrex"}, f)
            # rex hosts writes to the caller's own home, so run it inside
            # rigmac (never "rex -S … hosts add", which edits this machine's list).
            subprocess.run(["ssh", "-F", ssh_rig.CONFIG, alias("rigmac"),
                            "rex hosts list --json | grep -q '\"rigrex\"' || rex hosts add rigrex ssh://" + alias("rigrex")],
                           check=True, capture_output=True, timeout=60)
        else:
            data["master"] = master  # an explicit setting still wins (the unreachable case)
        if os.path.exists(route_path()):
            os.remove(route_path())
        with open(cls.config, "w") as f:
            json.dump(data, f)

    @classmethod
    def tearDownClass(cls):
        for path in (marker_path(), route_path()):
            if os.path.exists(path):
                os.remove(path)
        super().tearDownClass()
        ssh_rig.stop(quiet=True)

    def test_route_names_discovery(self):
        mac = "block:00000000-0000-4000-8000-0000000000aa"
        route = self.store("rigmac", {"op": "screen", "tab": "tree"}, mac, viewer=True)["route"]
        self.assertEqual(route["master"], "rigrex")
        with open(route_path()) as f:
            cached = json.load(f)
        self.assertEqual(cached["master"]["via"], "hosts", "found through the host list, not a setting")


if __name__ == "__main__":
    unittest.main()
