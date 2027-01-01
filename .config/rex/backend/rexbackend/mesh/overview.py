"""What the Mesh pane shows: the computers, the channels and the messages of the last day."""
import asyncio
import contextlib
import math
import time

from . import GENERAL, UNKNOWN, MeshError, Unreachable, name, token
from . import fleet
from .store import EXCERPT, KEEP_FOR, RETRY_FOR, STEPS

HOUR = 3600
HOURS = KEEP_FOR // HOUR
# The most in one reply, which has to fit a frame. The counts cover all messages.
POSTS = 200
RECIPIENTS = 3000
# The most messages in one reply to another computer, and the most replies in a row.
PAGE = 300
PAGES = 100
# Seconds until one that could not answer is asked again.
AGAIN = 60
STATES = STEPS.split()


def host_of(address):
    return address.rpartition("@")[2]


def printable(text, limit):
    return "".join(c for c in str(text)[:limit] if c.isprintable() or c in "\n\t")


def moment(value):
    """A time from another computer, whose clock can be ahead of this one."""
    if not math.isfinite(float(value)):
        raise MeshError("Invalid time in a reply.")
    return min(float(value), time.time())


def checked(row, host):
    """A message as another computer tells it. It speaks only for its own agents."""
    clean = {"id": token(row["id"]), "sender": printable(row["sender"], 200), "recipient": printable(row["recipient"], 200),
             "channel": None if row["channel"] is None else name(row["channel"], "channel"),
             "message": printable(row["message"], EXCERPT), "size": int(row["size"]),
             "created": moment(row["created"]), "status": row["status"], "error": printable(row["error"], 512),
             # An earlier release does not send it.
             "acked": None if row.get("acked") is None else moment(row["acked"])}
    if clean["status"] != "acknowledged" or (clean["acked"] or 0) < clean["created"]:
        clean["acked"] = None
    if clean["status"] not in STATES or host not in (host_of(clean["sender"]), host_of(clean["recipient"])):
        raise MeshError("Invalid message in a reply.")
    return clean


class Traffic:
    """The messages of the whole mesh. Every computer keeps its own. This one asks the others while someone looks at
    the pane, for what changed since the last time, and holds the answers in memory only."""

    def __init__(self, directory):
        self.directory = directory
        self.rows = {}
        self.seen = {}
        self.earlier = set()
        self.pause = {}
        self.tasks = {}

    def answer(self, node, after):
        """What another computer gets. A number from another database means nothing here."""
        store = self.directory.store
        rows = store.traffic(int(after) if node == store.node() else 0, PAGE)
        # Share the latest local sample with the viewer over its existing request.
        machine = self.directory.machines.current(self.directory.host)
        return {"node": store.node(), "rows": rows, "more": len(rows) == PAGE,
                "machine": machine}

    def refresh(self):
        for rows in self.rows.values():
            for ident in [i for i, row in rows.items() if row["created"] < time.time() - KEEP_FOR]:
                del rows[ident]
        for host in self.directory.network.table:
            if host != self.directory.host and host not in self.tasks and time.monotonic() >= self.pause.get(host, 0):
                self.tasks[host] = asyncio.create_task(self.fetch(host))

    async def fetch(self, host):
        try:
            for _ in range(PAGES):
                node, after = self.seen.get(host, ("", 0))
                reply = await self.directory.network.call(host, {"op": "traffic", "node": node, "after": after})
                if "machine" not in reply:
                    self.directory.machines.cache[host] = (time.monotonic(),
                                                           {"error": "Update Mesh on this host.", "spawn": False})
                elif reply["machine"] is not None:
                    with contextlib.suppress(MeshError, KeyError, TypeError, ValueError, OverflowError):
                        self.directory.machines.remember(host, reply["machine"])
                if reply["node"] != node:
                    self.rows[host], after = {}, 0
                for row in reply["rows"]:
                    after = max(after, int(row["changed"]))
                    # One bad row hides itself only, such as one from before the computer got its name.
                    with contextlib.suppress(MeshError, KeyError, TypeError, ValueError, OverflowError):
                        self.rows[host][row["id"]] = checked(row, host)
                self.seen[host] = (str(reply["node"]), after)
                if not reply["more"]:
                    break
            self.earlier.discard(host)
        except Unreachable:
            # What it said before still holds.
            pass
        except (MeshError, KeyError, TypeError, ValueError, OverflowError) as error:
            self.pause[host] = time.monotonic() + AGAIN
            if str(error) == UNKNOWN:
                self.earlier.add(host)
        finally:
            del self.tasks[host]

    def messages(self):
        """Newest first. Both ends of a message know it, and the one that knows more is right. When it was sent, only
        the sender's end knows. The recipient's end knows first when it was acknowledged."""
        found = {}
        here = {row["id"]: row for row in self.directory.store.traffic()}
        for host, rows in ((None, here), *self.rows.items()):
            for ident, row in rows.items():
                known = found.get(ident)
                if not known:
                    found[ident] = row
                    continue
                further = max(known, row, key=lambda end: STATES.index(end["status"]))
                sent, came = (row, known) if host == host_of(row["sender"]) else (known, row)
                # A message cannot arrive before it was sent, so then the other clock is behind.
                behind = max(0, sent["created"] - came["created"])
                acked = [sent["acked"]] if sent["acked"] else []
                if came["acked"]:
                    acked.append(came["acked"] + behind)
                found[ident] = {**sent, "status": further["status"], "error": further["error"],
                                "acked": min(acked, default=None)}
        return sorted(found.values(), key=lambda row: row["created"], reverse=True)

    async def text(self, ident):
        """The whole message, from a computer that has it."""
        message, away = self.directory.store.body(ident), None
        for host in [h for h, rows in self.rows.items() if ident in rows]:
            if message is None:
                try:
                    message = (await self.directory.network.call(host, {"op": "text", "id": ident})).get("message")
                except Unreachable as error:
                    away = error
        if message is None and away:
            raise away
        return message


def posts(rows):
    """One entry for a post to a channel, which is a message to each of its agents. Newest first."""
    found, latest = [], {}
    for row in rows:
        key = (row["sender"], row["channel"], row["message"], row["size"]) if row["channel"] else row["id"]
        post = latest.get(key)
        # A recipient that was away gets the post later. The same words again are a new post.
        if (not post or post["sent"] - row["created"] > RETRY_FOR
                or any(to["address"] == row["recipient"] for to in post["to"])):
            post = latest[key] = {"from": row["sender"], "channel": row["channel"], "to": [], "message": row["message"],
                                  "cut": row["size"] > EXCERPT}
            found.append(post)
        # The first message names the post, because later ones can still come.
        post.update(id=row["id"], sent=row["created"])
        post["to"].append({"address": row["recipient"], "status": row["status"],
                           **({"error": row["error"]} if row["error"] else {}),
                           **({"acked": round(row["acked"], 1)} if row["acked"] else {})})
    return found


def shown(found):
    """The posts to list."""
    result, room = [], RECIPIENTS
    for post in found[:POSTS]:
        room -= len(post["to"])
        if room < 0 and result:
            break
        result.append(post)
    return result


def hourly(times, now):
    counts = [0] * HOURS
    for at in times:
        counts[max(0, HOURS - 1 - max(0, int((now - at) // HOUR)))] += 1
    return counts


def overview(directory):
    network, now = directory.network, time.time()
    directory.traffic.refresh()
    sent = posts(directory.traffic.messages())
    by_host, by_channel = {}, {}
    for post in sent:
        for host in {host_of(post["from"]), *(host_of(to["address"]) for to in post["to"])}:
            by_host[host] = by_host.get(host, 0) + 1
        by_channel.setdefault(post["channel"], []).append(post["sent"])

    def agent(member):
        own = member["host"] == directory.host
        return {"address": member["address"], "role": member["role"],
                "description": member["description"], "workspace": member["workspace"],
                "channels": sorted(set(member["channels"]) - {GENERAL}), "from": member["from"],
                **({"unread": len(directory.store.unread(member["id"])),
                    "watching": bool(directory.watchers.get(member["id"]))} if own else {})}

    # A computer can have another name than its label in Rex.
    errors = {network.learned.get(peer, peer): error for peer, error in network.errors.items()}
    nodes = [{"host": host, "path": list(path), "error": errors.get(host, ""),
              "agents": sorted(map(agent, (m for m in members if not fleet.is_system(m))), key=lambda a: a["address"])}
             for host, (path, members) in network.table.items()]
    nodes += [{"host": peer, "path": [], "error": network.errors.get(peer, ""), "agents": []}
              for peer in network.diallers if network.learned.get(peer, peer) not in network.table]
    for node in nodes:
        node["machine"] = directory.machines.display(node["host"])
        node["messages"] = by_host.get(node["host"], 0)
        # It runs a release that keeps its messages to itself.
        node["earlier"] = node["host"] in directory.traffic.earlier
    nodes.sort(key=lambda n: (not n["path"], len(n["path"]), n["host"]))
    channels = [{**row, "posts": len(by_channel.get(row["id"], ())), "last": max(by_channel.get(row["id"], ()), default=None)}
                for row in directory.channels()]
    return {"host": directory.host, "now": now, "error": network.errors.get("mesh.hosts", ""), "nodes": nodes,
            "channels": channels, "hourly": hourly([post["sent"] for post in sent], now), "messages": len(sent),
            "posts": shown(sent)}
