"""mesh: find and message agents across the computers that Rex connects."""
import argparse
import os
import sqlite3
import sys
from pathlib import Path

from .. import _output as output
from . import BUILD, MAX_TEXT, MeshError, content, hook, human, text
from .service import RESTART, request
from .workers import HARNESSES, ROLES

SKILL = Path(__file__).resolve().parents[5] / ".agents/skills/mesh/SKILL.md"


# What send and broadcast turn into the content of a message.
CONTENT = ("type", "choice", "details", "attach", "fact", "link", "project", "emoji", "value", "reply_channel")


class Attach(argparse.Action):
    """--file and --chart share one list, so what is given first comes first."""

    def __call__(self, parser, namespace, values, option_string=None):
        namespace.attach = [*(namespace.attach or []), (self.const, *values)]


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise MeshError(f"{message}. See {self.prog} --help.")


def parse(argv):
    parser = Parser(prog="mesh", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                    epilog="""Join from your own Rex pane. Mesh knows who runs each later command.

  mesh join --role writer --description "Update the release notes"
  mesh list
  mesh machines --project release
  mesh send release-review "Please check the notes"
  mesh send release-review "Publish now?" --choice Yes --choice No --file page.png "The page"
  mesh reply MESSAGE-ID "Yes, go ahead"
  mesh save MESSAGE-ID page page.png
  mesh channels
  mesh channel create release "Use this channel to plan the release"
  mesh broadcast --channel release "The build is frozen"
  mesh watch
  mesh fleet --host build-1 --state warning --id 32-HEX-DIGITS --reason cpu,memory
  mesh inbox
  mesh ack
  mesh leave

Every command prints one line of JSON, and mesh watch one line for each message.
Add --human, before or after any command, for readable text that is colored on a terminal.
An error is {"error": "..."} with exit code 2, or a line on stderr with --human. Exit code 3 means that a message
was not received yet or failed.
Mesh links the computers in rex hosts. mesh.hosts in config.yaml limits it to some of them.""")
    parser.add_argument("--skill", action="store_true", help="print the guide for agents")
    output.add_flags(parser)
    commands = parser.add_subparsers(dest="op", metavar="command")

    def sub(op, help_text, agent=False, parent=commands):
        command = parent.add_parser(op, help=help_text, description=help_text)
        output.add_flags(command)
        if agent:
            command.add_argument("--agent", default=os.environ.get("MESH_AGENT"),
                                 help="your own ID. Mesh already knows it and refuses any other")
        return command

    join = sub("join", "Register or update your agent.")
    join.add_argument("--role", help="your role, in your own words (required)")
    join.add_argument("--description", help="your purpose, one printable line up to 256 characters (required)")
    join.add_argument("--from", metavar="ENDPOINT",
                      help="rex:block:<full UUID>, defaults to $REX_BLOCK. Codex has to verify and pass it")
    join.add_argument("--code", help="finish a join from Codex with the code that Mesh typed into your pane")
    join.add_argument("--workspace", help="shared work name, defaults to the Rex session label")
    # Mesh takes the ID from the pane. Older guides pass it here as well.
    join.add_argument("--agent", help=argparse.SUPPRESS)
    sub("whoami", "Show the agent you are on the mesh.", True)
    sub("leave", "Withdraw your agent and remove its mailbox.", True)
    roster = sub("list", "Show reachable agents and their full addresses.")
    machines = sub("machines", "Show linked and offline computers, free capacity, installed agents and local policy.")
    machines.add_argument("--project", help="check the project name against each computer's policy")
    inspect = sub("inspect", "Check Rex sessions and active coding agents without reading their screens.", True)
    inspect.add_argument("host", help="host from mesh machines")
    spawn = sub("spawn", "Start one coding agent in a dedicated Rex tab on a computer you can reach directly.", True)
    spawn.add_argument("host", help="host from mesh machines")
    spawn.add_argument("--harness", choices=HARNESSES, required=True)
    spawn.add_argument("--workspace", required=True, help="work name in lowercase words joined by hyphens")
    spawn.add_argument("--role", choices=ROLES, default="lead")
    spawn.add_argument("--cwd", required=True, help="existing checkout on the target, absolute or starting with ~/")
    spawn.add_argument("--description", required=True, help="short public purpose, up to 256 printable characters")
    spawn.add_argument("--brief", required=True, help="assignment, up to 4096 characters, or - for stdin")
    spawn.add_argument("--id", help="stable request ID for retries, defaults to the same ID for identical work")
    spawn.add_argument("--dry-run", action="store_true", help="check policy, directory, harness and existing work, then stop")
    sub("brief", "Read the assignment for your own newly created pane.", True).add_argument("id")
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
    for command in (send, broadcast):
        rich = command.add_argument_group("more than text", "Give the message before these options, or with --message.")
        rich.add_argument("--type", choices=content.TYPES, metavar="TYPE", help=", ".join(content.TYPES))
        rich.add_argument("--choice", action="append", help="an answer to offer, 2 to 6 times. Makes it a question")
        rich.add_argument("--details", metavar="PATH", help="a Markdown file with the rest, or - for standard input")
        for option, what in (("file", f"a picture, PDF, log or other file, up to {content.FILES} times and "
                                      f"{content.FILES_SIZE // 2**20} MiB together"),
                             ("chart", 'a chart as JSON, {"type": "BarChart", "props": {...}}, '
                                       f"up to {content.CHARTS} times")):
            rich.add_argument(f"--{option}", action=Attach, const=option, dest="attach", nargs="+",
                              metavar=("[NAME=]PATH", "CAPTION"), help=what)
        rich.add_argument("--fact", action="append", metavar="LABEL=VALUE", help=f"a key fact, up to {content.FACTS} times")
        rich.add_argument("--link", action="append", nargs="+", metavar=("URL", "TITLE"),
                          help=f"a page it is about, up to {content.LINKS} times")
        rich.add_argument("--project", help="the project it is about")
        rich.add_argument("--emoji", help="one emoji that says what it is about")
        rich.add_argument("--value", type=int, help="percent done, for the type progress")
        rich.add_argument("--reply-channel", metavar="NAME", help="the channel that answers go to, instead of you")
    reply = sub("reply", "Answer a message. Uses the requested reply channel if present, otherwise the sender. Override with --channel.", True)
    reply.add_argument("id", help="the ID of the message you answer")
    reply.add_argument("message", help="message text or - to read standard input")
    reply.add_argument("--channel", metavar="NAME", help="answer in this channel instead")
    save = sub("save", "Save a file that came with a message.", True)
    save.add_argument("id", help="message ID")
    save.add_argument("name", help="the name of the attachment")
    save.add_argument("dest", help="the new file to write. An existing file is never replaced")
    system = sub("fleet", "Tell every agent that a machine is under pressure, unreachable or healthy again. For services, not agents.")
    system.add_argument("--host", required=True, help="the machine this is about")
    system.add_argument("--state", required=True, help="warning or recovered")
    system.add_argument("--id", required=True, help="32 hex digits, the same for every retry of this event")
    system.add_argument("--reason", help="cpu, memory, disk or unreachable, comma separated. Warnings only")
    sub("channels", "List every channel with its description and agents.")
    actions = sub("channel", "Create, join or leave a channel.").add_subparsers(
        dest="action", metavar="action", required=True)
    create = sub("create", "Create a channel and join it.", True, actions)
    for command in (create, sub("join", "Join a channel to receive its messages.", True, actions),
                    sub("leave", "Leave a channel. It ends with its last agent.", True, actions)):
        command.add_argument("name", help="channel ID")
    create.add_argument("description", help='what it is for, as in "Use this channel to plan the release"')
    inbox = sub("inbox", "Print the messages you have not acknowledged, oldest first, at most 50.", True)
    inbox.add_argument("--all", action="store_true", help="the last 50 entries, also acknowledged ones, joins and leaves")
    sub("watch", "Print unacknowledged messages, then each new one as it comes, until stopped. Waits while the daemon is away.", True)
    ack = sub("ack", "Acknowledge messages by ID, or all that mesh inbox showed you.", True)
    ack.add_argument("ids", nargs="*", metavar="id", help="message ID")
    sub("receipt", "Check a message you sent: pending, received, read, acknowledged or failed.", True).add_argument("id")
    sub("routes", "Show the path to each host.")
    sub("status", "Check the daemon, direct links and connection failures.")
    sub("start", "Start the per-user daemon. Joining also starts it.")
    sub("stop", "Stop the daemon and pause incoming links until local startup.")
    sub("daemon", "Run the daemon in the foreground.")
    sub("wake", "Start the daemon for another computer, unless it was stopped here.")
    # What the Mesh pane reads. Agents have no use for these, so the help leaves them out.
    for hidden in ("overview", "text"):
        output.add_flags(command := commands.add_parser(hidden))
        if hidden == "text":
            command.add_argument("id")
    # What the session hooks run.
    session = commands.add_parser("hook")
    output.add_flags(session)
    session.add_argument("when", choices=("start", "end"))
    session.add_argument("agent", choices=("claude", "codex"))
    if not argv:
        parser.print_help()
        return None, False
    namespace = parser.parse_args(argv)
    wanted = output.human(namespace)
    args = {k: v for k, v in vars(namespace).items() if k not in ("output_human", "output_json")}
    if args.pop("skill"):
        print(SKILL.read_text().rstrip())
        return None, False
    if not args["op"]:
        parser.print_help()
        return None, False
    if wanted and args["op"] in ("overview", "text", "hook"):
        raise MeshError(f"mesh {args['op']} is for Rex and has no human view.")
    if args["op"] == "join":
        if args["code"] is not None:
            args = {"op": "join", "code": args["code"]}
        elif args["role"] is None:
            raise MeshError("Choose --role. See mesh join --help.")
        else:
            text(args["description"], "--description", 256)
            del args["code"]
    if args["op"] == "spawn" and args["brief"] == "-":
        args["brief"] = sys.stdin.read(MAX_TEXT + 1)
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
        options = {key: args.pop(key) for key in CONTENT}
        if args["message"] == options["details"] == "-":
            raise MeshError("Only one of the message and --details can read standard input.")
        if args["message"] and (rich := content.read(options)):
            args["content"] = rich
    if args["op"] in ("send", "broadcast", "reply"):
        if args["message"] == "-":
            args["message"] = sys.stdin.read(MAX_TEXT + 1)
        if not args["message"]:
            raise MeshError("Include a message with --message TEXT." if args["op"] != "reply" else "Include a message.")
    if args["op"] == "save":
        args["dest"] = content.destination(args["dest"])
    return args, wanted


def main(argv):
    os.umask(0o077)
    wanted = output.requested(argv)
    op = None
    try:
        args, wanted = parse(argv)
        if args is None:
            return 0
        op = args["op"]
        if op == "hook":
            hook.run(args["when"], args["agent"])
            return 0
        if op == "watch":
            # One line for each message, as it comes.
            data = request(args, lambda row: human.show("watch", row, wanted))
        elif op == "save":
            path = args.pop("dest")
            data = content.save(request({**args, "op": "attachment"}), path)
        else:
            data = request(args)
        if data is None:
            return 0
        if op in ("status", "overview") and data["running"] and data.get("build") != BUILD:
            data["warning"] = RESTART
        human.show(op, data, wanted)
        if op == "spawn" and data.get("status") in ("exited", "uncertain"):
            return 3
        if op in ("send", "broadcast", "reply"):
            results = data if isinstance(data, list) else [data]
            if any(r["status"] in ("failed", "pending") for r in results):
                return 3
        return 0
    except (MeshError, OSError, ValueError, sqlite3.Error) as error:
        human.show(op, {"error": str(error)}, wanted, error=True)
        return 2
    except KeyboardInterrupt:
        return 130
