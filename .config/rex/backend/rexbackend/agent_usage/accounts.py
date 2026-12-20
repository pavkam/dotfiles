"""Read signed-in accounts' allowances."""
import json
import os
import re
import selectors
import subprocess
import tempfile
import time
from urllib.error import HTTPError
from urllib.request import HTTPRedirectHandler, Request, build_opener

from .history import load_json, number, obj, timestamp


class NoRedirect(HTTPRedirectHandler):
    # Account headers belong to the original HTTPS origin.
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def request(url, headers, timeout=5):
    headers = {"Accept": "application/json", **headers}
    with build_opener(NoRedirect()).open(Request(url, headers=headers), timeout=timeout) as reply:
        value = json.loads(reply.read(8 * 1024 * 1024 + 1))
    if not isinstance(value, dict):
        raise ValueError("Expected an account data object")
    return value


def window(label, used, reset):
    used = number(used)
    if used is None:
        return None
    return {"label": label, "remaining": round(max(0, 100 - used), 2), "reset": timestamp(reset)}


def status(note, kind="unavailable"):
    return {"windows": [], "billing": kind, "quota_note": note}


def allowance(windows, unavailable="Provider did not report an allowance"):
    windows = [value for value in windows if value is not None]
    if not windows:
        return status(unavailable, "info")
    return {"windows": windows, "billing": "subscription", "quota_note": ""}


class CodexRPC:
    def __init__(self, proc, selector):
        self.proc, self.selector = proc, selector
        self.buffer = b""
        self.next_id = 0
        self.deadline = time.monotonic() + 10
        selector.register(proc.stdout, selectors.EVENT_READ)

    def notify(self, method, **fields):
        self.proc.stdin.write(json.dumps({"method": method, **fields}).encode() + b"\n")
        self.proc.stdin.flush()

    def call(self, method, **fields):
        self.next_id += 1
        self.notify(method, id=self.next_id, **fields)
        while True:
            line, separator, rest = self.buffer.partition(b"\n")
            if separator:
                self.buffer = rest
                response = obj(json.loads(line))
                if response.get("id") == self.next_id:
                    return obj(response.get("result"))
                continue
            remaining = self.deadline - time.monotonic()
            if remaining <= 0 or not self.selector.select(remaining):
                raise TimeoutError("Codex account request timed out")
            chunk = os.read(self.proc.stdout.fileno(), 65536)
            if not chunk:
                raise OSError("Codex app server closed")
            self.buffer += chunk


def codex_windows(result):
    groups = obj(result.get("rateLimitsByLimitId"))
    if not groups and obj(result.get("rateLimits")):
        groups = {"codex": result["rateLimits"]}
    windows = []
    for key, group in groups.items():
        group = obj(group)
        for slot in ("primary", "secondary"):
            info = obj(group.get(slot))
            duration = number(info.get("windowDurationMins"))
            if not duration:
                label = "Primary" if slot == "primary" else "Secondary"
            elif duration % (24 * 60) == 0:
                label = f"{duration / (24 * 60):g}d"
            elif duration % 60 == 0:
                label = f"{duration / 60:g}h"
            else:
                label = f"{duration:g}m"
            if key != "codex":
                label = f"{group.get('limitName') or key} · {label}"
            windows.append(window(label, info.get("usedPercent"), info.get("resetsAt")))
    return allowance(windows)


def codex_allowance(executable):
    if not executable:
        return status("Codex CLI unavailable")
    with tempfile.TemporaryDirectory() as cwd, selectors.DefaultSelector() as selector:
        proc = subprocess.Popen([executable, "app-server"], cwd=cwd, stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        with proc:
            try:
                rpc = CodexRPC(proc, selector)
                rpc.call("initialize", params={"clientInfo": {"name": "rex-agent-usage", "version": "1.0.0"}})
                rpc.notify("initialized")
                account = obj(rpc.call("account/read", params={"refreshToken": False}).get("account"))
                if account.get("type") == "apiKey":
                    return status("API-key billing", "api_key")
                if not account:
                    return status("No signed-in Codex account", "signed_out")
                return codex_windows(rpc.call("account/rateLimits/read"))
            finally:
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=1)
                    except subprocess.TimeoutExpired:
                        proc.kill()


def opencode_allowance(data_root):
    auth = load_json(data_root / "auth.json")
    provider = obj(auth.get("opencode-go"))
    token = os.environ.get("OPENCODE_GO_API_KEY") or provider.get("key")
    if not isinstance(token, str) or not token:
        return status("Provider limits · No OpenCode Go login", "provider")
    reply = request("https://opencode.ai/inference/go/v1/usage", {"Authorization": "Bearer " + token})
    usage = obj(reply.get("usage"))
    return allowance([
        window(label, obj(usage.get(key)).get("percent"), obj(usage.get(key)).get("resetsAt"))
        for key, label in (("rolling", "Go · 5h"), ("weekly", "Go · 7d"), ("monthly", "Go · Monthly"))
    ])


def cursor_allowance(executable):
    if executable:
        result = subprocess.run([executable, "about", "--format", "json"], stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=10)
        if result.returncode == 0:
            account = obj(json.loads(result.stdout))
            tier = account.get("subscriptionTier")
            if isinstance(tier, str) and re.fullmatch(r"[\w +.-]{1,30}", tier):
                return status(f"{tier} · Limits in Cursor Settings", "subscription")
    return status("See Cursor Settings for plan limits", "info")


def account_result(query):
    try:
        return query()
    except HTTPError as error:
        if error.code in (301, 302, 303, 307, 308, 401, 403):
            return status("OpenCode Go declined the usage request", "signed_out")
        if error.code == 429:
            return status("Rate limited · refresh later")
        return status(f"Provider returned HTTP {error.code}")
    except (OSError, ValueError, subprocess.SubprocessError):
        return status("Account allowance unavailable")
