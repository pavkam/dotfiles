"""Drive the same backend CLI used by Rex in integration tests."""
import json
from pathlib import Path
import subprocess

BACKEND = Path(__file__).resolve().parents[1] / "backend"
STORE = ["python3", "-B", str(BACKEND), "tasks"]
STATUSES = set("backlog,todo,blocked,in progress,in review,integrating,done,cancelled,superseded".split(","))


def invoke(argv, request=None, **kwargs):
    run = subprocess.run(argv, input=json.dumps(request) if request is not None else None,
                         text=True, capture_output=True, **kwargs)
    if run.returncode:
        raise ValueError(run.stderr.strip())
    return json.loads(run.stdout)


def board(directory):
    return Path(invoke([*STORE, "--resolve", "local", str(directory), ""])["repository"]) / ".tasks"


class Tracker:
    def __init__(self, block="", agent="", pane_name="", directory=None):
        self.block, self.agent, self.pane_name, self.directory = block, agent, pane_name, directory

    def run(self, request):
        request = dict(request, pane_name=self.pane_name)
        if self.directory is not None:
            request["repository"] = str(self.directory)
        return invoke([*STORE, self.block, self.agent], request)
