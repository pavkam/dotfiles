#!/usr/bin/env python3
"""mesh: find and message agents across a network of trusted SSH accounts."""
import argparse
import json
import os
import shutil
import sqlite3
import sys

from meshlib import BUILD, GENERAL, MAX_TEXT, MeshError, SCRIPT
from meshlib.service import RESTART, request


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise MeshError(f"{message}. See {self.prog} --help.")


def parse(argv):
    parser = Parser(prog="mesh", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                    epilog="""Join from your own Rex pane. Mesh knows who runs each later command.

  mesh join --role writer --description "Update the release notes"
  mesh list
  mesh send agent-reviewer "Please check the notes"
  mesh channels
  mesh channel create release "Use this channel to plan the release"
  mesh broadcast --channel release "The build is frozen"
  mesh inbox
  mesh ack
  mesh leave

Use --json with any command.
Mesh dials the SSH hosts in rex hosts. Set MESH_SSH_HOSTS to override them.""")
    parser.add_argument("--json", action="store_true", help="print a single JSON value")
    parser.add_argument("--skill", action="store_true", help="print the guide for agents")
    commands = parser.add_subparsers(dest="op", metavar="command")

    def sub(op, help_text, agent=False, parent=commands):
        command = parent.add_parser(op, help=help_text, description=help_text)
        if agent:
            command.add_argument("--agent", default=os.environ.get("MESH_AGENT"),
                                 help="your own ID. Mesh already knows it and refuses any other")
        return command

    join = sub("join", "Register or update your agent.")
    join.add_argument("--role", help="your role, in your own words (required)")
    join.add_argument("--description", default="", help="what you are working on")
    join.add_argument("--from", metavar="ENDPOINT",
                      help="rex:block:<full UUID>, defaults to $REX_BLOCK. Codex has to verify and pass it")
    join.add_argument("--code", help="finish a join from Codex with the code that Mesh typed into your pane")
    join.add_argument("--workspace", help="shared work name, defaults to the Rex session label")
    join.add_argument("--share-screen", action="store_true", help="let workspace members read your current Rex screen")
    # Mesh takes the ID from the pane. Older guides pass it here as well.
    join.add_argument("--agent", help=argparse.SUPPRESS)
    sub("whoami", "Show the agent you are on the mesh.", True)
    sub("leave", "Withdraw your agent and remove its mailbox.", True)
    roster = sub("list", "Show reachable agents and their full addresses.")
    send = sub("send", "Send one message to a name or agent@host.", True)
    send.add_argument("target", nargs="?", help="agent or agent@host")
    send.add_argument("body", nargs="?", help="message text")
    send.add_argument("--to", help="alternative to the target argument")
    send.add_argument("--message", "-m", help="message text or - to read standard input")
    broadcast = sub("broadcast", "Post to every other agent in a channel.", True)
    broadcast.add_argument("body", nargs="?")
    broadcast.add_argument("--message", "-m", help="message text or - to read standard input")
    roster.add_argument("--channel", help="only agents in this channel")
    broadcast.add_argument("--channel", help="the channel to post to (required)")
    for command in (roster, broadcast):
        command.add_argument("--workspace", help="match this workspace")
        command.add_argument("--role", help="match this role")
    sub("channels", "List every channel with its description and agents.")
    actions = sub("channel", "Create, join or leave a channel.").add_subparsers(
        dest="action", metavar="action", required=True)
    create = sub("create", "Create a channel and join it.", True, actions)
    for command in (create, sub("join", "Join a channel to receive its messages.", True, actions),
                    sub("leave", "Leave a channel. It ends with its last agent.", True, actions)):
        command.add_argument("name", help="channel ID")
    create.add_argument("description", help='what it is for, as in "Use this channel to plan the release"')
    inbox = sub("inbox", "Read recent messages and presence notices.", True)
    inbox.add_argument("--limit", type=int, default=30, help="show the last 1 to 50 entries")
    inbox.add_argument("--unread", action="store_true", help="only messages that need your acknowledgement")
    inbox.add_argument("--wait", type=int, default=0, metavar="SECONDS", help="wait up to 30 seconds for unacknowledged mail")
    ack = sub("ack", "Acknowledge one incoming message by ID, or all unread messages.", True)
    ack.add_argument("id", nargs="?", help="message ID from mesh inbox; omit to acknowledge all unread")
    sub("receipt", "Check whether a message you sent was acknowledged.", True).add_argument("id")
    screen = sub("screen", "Read a shared Rex screen in your workspace.", True)
    screen.add_argument("to", help="agent or agent@host")
    screen.add_argument("--lines", type=int, default=40, help="maximum rows, capped at the visible pane")
    sub("routes", "Show the path to each host.")
    sub("status", "Check the daemon, direct links and SSH failures.")
    sub("start", "Start the per-user daemon. Joining also starts it.")
    sub("stop", "Stop the daemon and pause incoming links until local startup.")
    sub("daemon", "Run the daemon in the foreground.")
    sub("bridge", "Connect an incoming SSH stream to the local daemon.")
    if not argv:
        parser.print_help()
        return None
    args = vars(parser.parse_args(argv))
    if args.pop("skill"):
        print((SCRIPT.parents[1] / ".agents/skills/mesh/SKILL.md").read_text().rstrip())
        return None
    args.pop("json")
    if not args["op"]:
        raise MeshError("Choose a command. See mesh --help.")
    if args["op"] == "join":
        if args["code"] is not None:
            args = {"op": "join", "code": args["code"]}
        elif args["role"] is None:
            raise MeshError("Choose --role. See mesh join --help.")
        else:
            del args["code"]
    if "limit" in args and not 1 <= args["limit"] <= 50:
        raise MeshError("Choose --limit from 1 to 50.")
    if "wait" in args and not 0 <= args["wait"] <= 30:
        raise MeshError("Choose --wait from 0 to 30 seconds.")
    if args["op"] in ("send", "broadcast"):
        if args["op"] == "send":
            target = args.pop("target")
            if args["to"] is None:
                args["to"] = target
            elif target is not None:
                if args["body"] is not None or args["message"] is not None:
                    raise MeshError("Specify one recipient and one message. See mesh send --help.")
                args["body"] = target
            if not args["to"]:
                raise MeshError("Choose a recipient from mesh list.")
        if args["body"] is not None and args["message"] is not None:
            raise MeshError("Specify the message once, positionally or with --message.")
        args["message"] = args.pop("body") or args["message"]
        if args["message"] == "-":
            args["message"] = sys.stdin.read(MAX_TEXT + 1)
        if not args["message"]:
            raise MeshError("Include a message with --message TEXT.")
    return args


def member(row):
    place = " · " + row["workspace"] if row["workspace"] else ""
    what = " · " + row["description"] if row["description"] else ""
    screen = " · screen shared" if row["share_screen"] else ""
    channels = "".join(" · #" + c for c in row.get("channels", ()) if c != GENERAL)
    return f"{row['address']}  {row['role']}{place}{channels}{screen}{what}"


def with_id(label, ident):
    separator = "  " if len(label) + 2 + len(ident) <= shutil.get_terminal_size().columns else "\n"
    return label + separator + ident


def display(op, data):
    # After an upgrade the daemon may still be older than this command, and send no channels.
    if op == "join" and "confirm" in data:
        return ("Not joined yet. Mesh typed a line with a code into your pane. Run the command in it to finish.\n"
                "If no line arrives, check that " + data["confirm"] + " is your pane.")
    if op == "join":
        lines = [f"{row['id']}  {row['description']} · {row['members']} in channel"
                 + (" · used by your workspace" if row.get("team") else "") for row in data.get("available", ())]
        return "\n".join(["Joined as " + member(data), *(["Channels:"] if lines else []), *lines])
    if op == "whoami":
        return member(data)
    if op == "leave":
        return "Left as " + data["left"]
    if op == "list":
        return "\n".join(map(member, data)) or "No matching agents. Use mesh join to register or mesh status to check links."
    if op == "channels":
        return "\n".join("\n  ".join([f"{row['id']}  {row['description']}", *row["agents"]]) for row in data)
    if op == "channel":
        return "Left " + data["left"] if "left" in data else f"Joined {data['id']}  {data['description']}"
    if op == "routes":
        return "\n".join(" → ".join(data[host]) for host in sorted(data))
    if op == "inbox":
        lines = []
        for row in data:
            sender = row["from"] + (f" #{row['channel']}" if row.get("channel") else "")
            if row["kind"] == "message":
                status = "acknowledged" if row["ack"] else row["delivery"]
                lines.append(f"{sender}  {row['message']}\n" + with_id("  " + status, row["id"]))
            else:
                lines.append(f"{row['kind']}  {sender}  {row['message']}")
        return "\n".join(lines) or "No messages yet."
    if op == "screen":
        return data["screen"]
    if op == "broadcast":
        return "\n".join(display("send", item) for item in data) or "No other matching agents."
    if op == "ack" and isinstance(data, list):
        # The agent has read what a notice announced. Print the rest in full.
        return "\n".join((item["from"] if item.get("delivery") in ("queued", "delivered") else
                          f"{item['from']}  {item['message']}") + "\n" + with_id("  " + item["status"], item["id"])
                         for item in data) or "No unread messages."
    if op in ("send", "receipt", "ack"):
        label = "  ".join(data[k] for k in ("to", "status", "delivery") if k in data)
        return (with_id(label, data["id"]) if data["id"] else label) + ("\n" + data["error"] if data.get("error") else "")
    if not data["running"]:
        return "Mesh stopped."
    lines = [f"{data['host']}  {data['local']} local · {data['agents']} total · {data['pending']} pending"]
    if data.get("build") != BUILD:
        lines.append(RESTART)
    for host, direction in sorted(data["links"].items()):
        state = "roster synced" if data.get("roster_acks", {}).get(host) else "syncing roster"
        lines.append(f"{host}  {direction}  {state}")
    lines.extend(f"{host}  {error}" for host, error in sorted(data["errors"].items()))
    if not data["links"] and not data["errors"]:
        lines.append("No direct links. Waiting for peers.")
    return "\n".join(lines)


def main(argv):
    os.umask(0o077)
    as_json = "--json" in argv
    try:
        args = parse([arg for arg in argv if arg != "--json"])
        if args is None:
            return 0
        data = request(args)
        if data is not None:
            print(json.dumps(data, ensure_ascii=False) if as_json else display(args["op"], data))
            if args["op"] in ("send", "broadcast", "ack"):
                results = data if isinstance(data, list) else [data]
                if any(r["status"] in ("failed", "pending") for r in results):
                    return 3
        return 0
    except (MeshError, OSError, ValueError, sqlite3.Error) as error:
        if as_json:
            print(json.dumps({"error": str(error), "code": 2}))
        else:
            print(f"mesh: {error}", file=sys.stderr)
        return 2
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
