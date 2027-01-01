"""One Mesh registration can be assigned a task. A claim still needs an eligible Rex pane."""
import re

from . import scheduling, system
from .values import Failure, fail, trim

FIELDS = {"assignee": "address", "assignee_endpoint": "from", "assignee_id": "id", "assignee_host": "host"}
CLEAR = dict.fromkeys(FIELDS)
# A lane names its lead the way a task names its assignee, under lead fields of its own.
LEAD = {"lead": "assignee", "lead_endpoint": "assignee_endpoint", "lead_id": "assignee_id", "lead_host": "assignee_host"}
CLEAR_LEAD = dict.fromkeys(LEAD)


def resolve(target, caller=""):
    """Look up a name on the board host, outside the board lock. Never take identity fields from a caller."""
    from ..mesh import eligible_address
    from ..mesh.directory import answers_to
    from . import remote
    if not isinstance(target, str) or not trim(target):
        fail("Name an agent from mesh list")
    roster = remote.ask("list")
    if target.lower() == "me":
        from ..mesh import hostname
        pane, _, host = caller.partition("@")
        own = [m for m in roster if m["host"] == (host or hostname()) and m["from"] == "rex:" + pane]
        if len(own) != 1:
            fail("Join Mesh before assigning work to yourself")
        return {key: own[0][field] for key, field in FIELDS.items()}
    people = [m for m in roster if eligible_address(target, m)]
    key, _, host = target.partition("@")
    matches = [m for m in people if m["address"] == target] or [
        m for m in people if host in ("", m["host"]) and answers_to(m, key)]
    if len(matches) != 1:
        fail(("Several agents are" if matches else "Nobody on the mesh is") +
             f" named {target}. Use an address from mesh list.")
    return {key: matches[0][field] for key, field in FIELDS.items()}


def name(address):
    """A readable address, without the UUID in a Rex agent name."""
    return re.sub(r"-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}(?=@|$)", "", address or "")


def block(item):
    """The pane as the board knows it, including its host for remote agents."""
    from ..mesh import hostname
    endpoint = item.get("assignee_endpoint") or ""
    if not endpoint.startswith("rex:"):
        return ""
    pane = endpoint[4:]
    host = item.get("assignee_host")
    if system.block(pane) and host:
        return pane if host == hostname() else pane + "@" + host
    return ""


def lead_fields(target):
    """The lane fields for a target that the board host resolved before the transaction."""
    if not isinstance(target, dict) or set(target) != set(FIELDS):
        fail("Choose an agent from mesh list")
    return {key: target[field] for key, field in LEAD.items()}


def lane_block(lane):
    """The Rex pane that leads a lane, or an empty string for a person or an agent outside Rex."""
    return block({"assignee_endpoint": (lane or {}).get("lead_endpoint"), "assignee_host": (lane or {}).get("lead_host")})


def lead_of_lane(t, lane_id):
    """Whether the caller leads this lane. Only a verified pane holds the delegated rights."""
    return bool(t.block) and lane_block(t.db.items.get(lane_id)) == t.block


def registration(caller):
    """A new agent in the same pane cannot take its predecessor's assignment."""
    from ..mesh import MeshError, hostname
    from . import remote
    pane, _, host = (caller or "").partition("@")
    host = host or hostname()
    try:
        rows = [m for m in remote.ask("list") if m["host"] == host and m["from"] == "rex:" + pane]
    except (Failure, MeshError, OSError):
        # Unassigned work remains claimable offline.
        return None
    return rows[0]["id"] if len(rows) == 1 else None


def mine(t, item, *, public=False):
    return bool(t.block) and block(item) == t.block and (public or (
        t.registration is not None and t.registration == item["assignee_id"]))


def check(t, item):
    if item.get("assignee") and not mine(t, item):
        fail("Task #%d is assigned to %s. Reassign it first" % (item["id"], name(item["assignee"])))


def fields(t, item, target):
    """The board host resolved the target before the transaction. Check the current lane under the lock."""
    from . import team
    if item["kind"] != "task":
        fail("Only a task can be assigned")
    if item["status"] not in ("backlog", "todo", "blocked", "needs decision"):
        fail("Assign planned work and claim it before starting")
    if not isinstance(target, dict) or set(target) != set(FIELDS):
        fail("Choose an agent from mesh list")
    holder, group = block(target), team.policy(t, item["project"])
    if holder and group and item["status"] != "needs decision":
        if team.lead(t, group).get("block_id") != holder and lane_block(t.db.items.get(item["lane"])) != holder and not any(
                m["block_id"] == holder and m["role"] == "builder" and team.in_lane(m, item["lane"])
                for m in group["members"]):
            fail("Assign the task to the lead, the lane lead or a builder of this lane")
    return target


def give(t, item, args):
    from .engine import CLOSED
    if item["kind"] == "lane":
        target = args.get("assignee")
        t.change(item, CLEAR_LEAD if target == "" else lead_fields(target), "assigned lane lead")
        return
    if item["kind"] != "task":
        fail("Only a task or a lane can be assigned")
    if item["status"] in CLOSED:
        fail("This task is closed")
    if item.get("lead_only") or item.get("user_hold"):
        fail("Resolve the current handoff first")
    if scheduling.holding(item) and item["status"] != "needs decision":
        fail("Return the task to todo before reassigning it")
    target = args.get("assignee")
    values = CLEAR if target == "" else fields(t, item, target)
    t.change(item, values, "assigned task")


def describe(changes):
    if "lead" in changes:
        before, after = changes["lead"]
        if after:
            return "handoff", "Assigned lane lead", name(after)
        return "release", "Cleared lane lead", name(before)
    before, after = changes.get("assignee", [None, None])
    if after:
        return "handoff", "Assigned task", name(after)
    if before:
        return "release", "Cleared assignment", name(before)
    return "handoff", "Updated assignment", None
