"""Fleet events: a service on this computer reports that a machine is under pressure, unreachable or healthy again.

Mesh writes the words. A service names the machine, the state and the reasons, and nothing else reaches an agent.
The sender is `fleet@HOST`, which is no agent and takes no mail, like `project@HOST` for a board.
"""
import hashlib
import json

from . import MeshError, name, notice, token

STATES = ("warning", "recovered")
# In the order that a message names them.
REASONS = ("cpu", "memory", "disk", "unreachable")
PRESSURE = {"cpu": "CPU", "memory": "memory", "disk": "disk"}


def parse(doc):
    """One event, from a command or from another computer, with its reasons in the order of REASONS."""
    state = doc.get("state")
    if state not in STATES:
        raise MeshError("Choose --state warning or recovered.")
    given = doc.get("reason")
    if isinstance(given, str):
        given = given.split(",")
    if given is None or given == []:
        given = []
    elif not isinstance(given, (list, tuple)) or not all(isinstance(r, str) for r in given):
        raise MeshError("Invalid --reason. Use a comma separated list of " + ", ".join(REASONS) + ".")
    unknown = [r for r in given if r not in REASONS]
    if unknown or len(given) > 16:
        raise MeshError("Invalid --reason. Use a comma separated list of " + ", ".join(REASONS) + ".")
    if state == "recovered" and given:
        raise MeshError("A recovery has no --reason.")
    if state == "warning" and not given:
        raise MeshError("A warning needs --reason, one or more of " + ", ".join(REASONS) + ".")
    return {"id": token(doc.get("id")), "machine": name(doc.get("host"), "host"), "state": state,
            "reasons": [r for r in REASONS if r in given]}


def text(event):
    """The words for an event. Nothing else is ever sent."""
    machine = event["machine"]
    if event["state"] == "recovered":
        return f"Fleet: {machine} is healthy again. Normal parallel work can resume."
    pressure = [PRESSURE[r] for r in event["reasons"] if r in PRESSURE]
    lost = "unreachable" in event["reasons"]
    first = f"Fleet alert: {machine} is " + ("unreachable" if lost else "under sustained load")
    if lost and pressure:
        first += " and under sustained load"
    first += f" ({', '.join(pressure)})." if pressure else "."
    advice = []
    if pressure:
        advice.append("Serialize work until the load clears.")
    if lost:
        advice.append("Do not schedule new work there until it answers.")
    return " ".join([first, *advice])


OWNER = "system/0"
ENDPOINT = "system:fleet"


def member(host):
    """The roster entry of the system sender. Its ID follows from the address, so every computer can recompute it."""
    ident = hashlib.sha256(f"fleet@{host}".encode()).hexdigest()[:32]
    return {"address": f"fleet@{host}", "host": host, "agent": "fleet", "id": ident, "role": "system",
            "description": "Fleet status events. Takes no mail.", "workspace": "", "from": ENDPOINT, "channels": {}}


def is_system(entry):
    """Agents are named after their pane and a UUID, so none is ever called fleet or call. Every system sender
    (`call@HOST` of interface calls too) is left out of lists and takes no mail."""
    return ((entry.get("agent"), entry.get("from")) == ("fleet", ENDPOINT)) or notice.is_system(entry)


def digest(event):
    """What an event ID stands for."""
    return hashlib.sha256(json.dumps([event["machine"], event["state"], event["reasons"]]).encode()).hexdigest()


def delivery(event, target):
    """The ID of one event for one recipient. A retry has the same, so a mailbox never gets it twice."""
    return hashlib.sha256(f"fleet\0{event}\0{target}".encode()).hexdigest()[:32]
