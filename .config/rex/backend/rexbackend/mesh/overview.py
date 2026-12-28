"""What the Mesh pane shows: the computers, the channels and the traffic of the last day."""
import time

from . import GENERAL
from .store import KEEP_FOR, RETRY_FOR

HOUR = 3600
HOURS = KEEP_FOR // HOUR
# The most in one reply, which has to fit a frame. The counts cover all messages.
POSTS = 200
RECIPIENTS = 3000
# The start of a message that a list shows.
EXCERPT = 300


def host_of(address):
    return address.rpartition("@")[2]


def posts(rows):
    """One entry for a post to a channel, which is a message to each of its agents. Newest first."""
    found, latest = [], {}
    for row in rows:
        key = (row["sender"], row["channel"], row["digest"]) if row["channel"] else row["id"]
        post = latest.get(key)
        # A recipient that was away gets the post later. The same words again are a new post.
        if (not post or post["sent"] - row["created"] > RETRY_FOR
                or any(to["address"] == row["recipient"] for to in post["to"])):
            post = latest[key] = {"from": row["sender"], "channel": row["channel"], "to": []}
            found.append(post)
        # The first message names the post, because later ones can still come.
        post.update(id=row["id"], sent=row["created"])
        post["to"].append({"address": row["recipient"], "status": row["status"], "id": row["id"]})
    return found


def shown(store, found):
    """The posts to list, with what the mailboxes still know about them."""
    result, room = [], RECIPIENTS
    for post in found[:POSTS]:
        room -= len(post["to"])
        if room < 0 and result:
            break
        result.append(post)
        post["message"] = None
        for to in post["to"]:
            ident = to.pop("id")
            if to["status"] in ("pending", "failed") and (error := store.reason(ident)):
                to["error"] = error
            if post["message"] is None and (body := store.body(ident)) is not None:
                post.update(message=body[:EXCERPT], text=ident, cut=len(body) > EXCERPT)
    return result


def hourly(times, now):
    counts = [0] * HOURS
    for at in times:
        counts[max(0, HOURS - 1 - max(0, int((now - at) // HOUR)))] += 1
    return counts


def overview(directory):
    network, now = directory.network, time.time()
    sent = posts(directory.store.traffic())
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
              "agents": sorted(map(agent, members), key=lambda a: a["address"])}
             for host, (path, members) in network.table.items()]
    nodes += [{"host": peer, "path": [], "error": network.errors.get(peer, ""), "agents": []}
              for peer in network.diallers if network.learned.get(peer, peer) not in network.table]
    for node in nodes:
        node["messages"] = by_host.get(node["host"], 0)
    nodes.sort(key=lambda n: (not n["path"], len(n["path"]), n["host"]))
    channels = [{**row, "posts": len(by_channel.get(row["id"], ())), "last": max(by_channel.get(row["id"], ()), default=None)}
                for row in directory.channels()]
    return {"host": directory.host, "now": now, "error": network.errors.get("MESH_HOSTS", ""), "nodes": nodes,
            "channels": channels, "hourly": hourly([post["sent"] for post in sent], now), "messages": len(sent),
            "posts": shown(directory.store, sent)}
