"""mesh: find and message agents across the computers that Rex connects."""
import argparse
import json
import os
import re
import sqlite3
import sys
from pathlib import Path

from .. import _output as output
from . import BUILD, MAX_TEXT, MeshError, autostart, content, hook, human, interfaces, text
from .service import RESTART, request, search_path
from .workers import HARNESSES, ROLES

SKILL = Path(__file__).resolve().parents[5] / ".agents/skills/mesh/SKILL.md"


METHOD = re.compile(r"([a-z0-9][a-z0-9_-]{0,31})\.([a-z0-9][a-z0-9_-]{0,31})")
# The most that parameters may be. The same limit as in a message.
MAX_PARAMS = content.PARAMS

# What send and broadcast turn into the content of a message.
CONTENT = ("type", "choice", "details", "attach", "fact", "link", "project", "emoji", "value", "reply_channel")


class Attach(argparse.Action):
    """--file and --chart share one list, so what is given first comes first."""

    def __call__(self, parser, namespace, values, option_string=None):
        namespace.attach = [*(namespace.attach or []), (self.const, *values)]


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise MeshError(f"{message}. See {self.prog} --help.")


def call_request(args):
    """mesh call: a call, or --result and --cancel for one that was made. Parameters are name=value words, or one JSON
    object on standard input."""
    result, cancel = args.pop("result"), args.pop("cancel")
    words, source = args.pop("params"), args.pop("params_json", None)
    host, target = args.pop("host"), args.pop("target")
    if result or cancel:
        if result and cancel or host or target or words or source is not None or args["dry_run"] or args["async"]:
            raise MeshError("Use mesh call --result CALL-ID, or mesh call --cancel CALL-ID, and nothing else.")
        return {"op": "call_result" if result else "call_cancel", "agent": args["agent"], "id": result or cancel}
    if not host or not target:
        raise MeshError("Use mesh call HOST INTERFACE.METHOD [NAME=VALUE...]. See mesh call --help.")
    found = METHOD.fullmatch(target)
    if not found:
        raise MeshError("Name the method as INTERFACE.METHOD, for example downloads.fetch. See mesh interfaces.")
    if source is not None and source != "-":
        raise MeshError("Use --json - to read the parameters as one JSON object from standard input.")
    if source is not None:
        if words:
            raise MeshError("Give the parameters as name=value words or as JSON, not both.")
        raw = sys.stdin.read(MAX_PARAMS + 1)
        try:
            params = json.loads(raw) if len(raw) <= MAX_PARAMS else None
        except (ValueError, RecursionError):
            raise MeshError("The parameters on standard input are not valid JSON.") from None
        if not isinstance(params, dict):
            raise MeshError(f"The parameters on standard input must be one JSON object of up to {MAX_PARAMS // 1024} KiB.")
    else:
        params = {}
        for word in words:
            key, equals, value = word.partition("=")
            if not equals or not key:
                raise MeshError(f"Write each parameter as name=value, not {word[:40]!r}.")
            if key in params:
                raise MeshError(f"The parameter {key[:40]} is given twice.")
            params[key] = value
    return {**args, "host": host, "interface": found.group(1), "method": found.group(2), "params": params}


def interface_request(args):
    """mesh interface HOST NAME, and mesh interface check TOOL [ARG...]: one tool and the arguments that start it."""
    words = args.pop("words")
    if words[0] == "check":
        if len(words) < 2:
            raise MeshError("Use mesh interface check TOOL [ARG...], for example mesh interface check python3 build.py.")
        return {"op": "check", "agent": args["agent"], "command": words[1:]}
    if len(words) != 2:
        raise MeshError("Use mesh interface HOST NAME, or mesh interface check TOOL [ARG...]. See mesh interface --help.")
    return {**args, "host": words[0], "name": words[1]}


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
  mesh interfaces
  mesh interface laptop downloads
  mesh interface check python3 ~/tools/build.py
  mesh call laptop downloads.fetch url=https://example.org/a.iso
  mesh call laptop downloads.fetch url=https://example.org/a.iso --async
  mesh call --result CALL-ID
  mesh call-status CALL-ID --logs
  mesh calls --since 1h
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
    offers = sub("interfaces", "List the interfaces that computers offer, or those of one computer. "
                               "See docs/mesh-interfaces.md.", True)
    offers.add_argument("host", nargs="?", help="only this computer, with the number of methods of each interface")
    offers.add_argument("--refresh", action="store_true", help="ask each computer for its interfaces and repair this computer's registry")
    offers.add_argument("--reload", action="store_true", help="read config.yaml again and ask every tool of this computer for its schema again")
    one = sub("interface", "Show the methods of one interface of a computer, with their parameters: mesh interface HOST NAME. "
                           "mesh interface check TOOL [ARG...] asks one tool for its --schema and validates it, "
                           "without a daemon.", True)
    one.add_argument("words", nargs="+", metavar="HOST NAME | check TOOL [ARG...]",
                     help="the computer and the interface, or check and the tool's command")
    call = commands.add_parser("call", help="Call a method of an interface of a computer, and wait for the reply.", description=(
        "Call a method of an interface of a computer. The call waits for the reply, prints it, and ends with exit code 0 for an "
        "ok reply, 3 for an error of the call or the tool and 4 when it gave up waiting: the call goes on, and the reply "
        "arrives as a message. Parameters are name=value words, or one JSON object on standard input with --json -. "
        "Never put secrets in them: the computer keeps a record of every call."))
    call.add_argument("--human", dest="output_human", action="store_true", default=argparse.SUPPRESS,
                      help="print readable text, colored on a terminal, instead of JSON")
    call.add_argument("--agent", default=os.environ.get("MESH_AGENT"), help="your own ID. Mesh already knows it and refuses any other")
    call.add_argument("--json", dest="params_json", nargs="?", metavar="-", default=argparse.SUPPRESS,
                      help="- reads the parameters as one JSON object from standard input (needed for text values)")
    call.add_argument("host", nargs="?", help="the computer")
    call.add_argument("target", nargs="?", metavar="INTERFACE.METHOD", help="for example downloads.fetch")
    call.add_argument("params", nargs="*", metavar="NAME=VALUE", help="a parameter")
    call.add_argument("--id", help="stable call ID for retries: the same ID with the same arguments returns the first reply")
    call.add_argument("--timeout", type=float, metavar="SECONDS",
                      help="wait at most this long for the reply (the method's timeout and 30 seconds by default)")
    call.add_argument("--async", action="store_true", help="send the call and return its ID; the reply comes as a message")
    call.add_argument("--result", metavar="CALL-ID", help="the reply to a call that was made, if it has come")
    call.add_argument("--cancel", metavar="CALL-ID", help="stop a call that runs")
    call.add_argument("--dry-run", action="store_true", help="check the parameters and your right to call, run nothing")
    status = sub("call-status", "Show how a call runs: its state, times and the last lines of its log.", True)
    status.add_argument("id", metavar="CALL-ID")
    status.add_argument("--logs", action="store_true", help="the whole log, up to 1 MiB, instead of the last lines")
    record = sub("calls", "List the calls this computer received, the last 200. You see your own, the user sees all.", True)
    record.add_argument("--since", help="only newer: a duration such as 2h, or a UTC time such as 2027-01-02T10:30:00Z")
    record.add_argument("--caller", help="only this caller, such as agent@host or human")
    record.add_argument("--interface", help="only this interface")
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
    sub("daemon", "Run the daemon in the foreground.").add_argument("--login", action="store_true", help=argparse.SUPPRESS)
    login = sub("autostart", "Start Mesh at login: status, on or off. Neither starts or stops a daemon that runs, "
                             "except that off stops one that the login item supervises.")
    login.add_argument("action", nargs="?", choices=("status", "on", "off"), default="status")
    login.add_argument("--linger", action="store_true",
                       help="Linux: on also runs loginctl enable-linger, so it starts at boot, off runs disable-linger")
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
    if args["op"] == "call":
        args = call_request(args)
    if args["op"] == "call-status":
        args["op"] = "call_status"
    if args["op"] == "interface":
        args = interface_request(args)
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
        elif op == "check":
            # The tool is the user's own and the check needs no daemon, so none is asked and none is started.
            os.environ["PATH"] = search_path()
            data = interfaces.check_tool(args["command"])
        elif op == "autostart":
            # The login item belongs to this user and computer, so the daemon is not asked and never started.
            data = autostart.run(args["action"], args["linger"])
        else:
            data = request(args)
        if data is None:
            return 0
        if op == "status" and isinstance(data, dict) and (state := autostart.brief()):
            data["autostart"] = state
        if op in ("status", "overview") and data["running"] and data.get("build") != BUILD:
            data["warning"] = RESTART
        human.show(op, data, wanted)
        if op == "spawn" and data.get("status") in ("exited", "uncertain"):
            return 3
        if op in ("call", "call_status", "call_cancel", "call_result") and isinstance(data, dict):
            if data.get("status") in ("waiting", "pending"):
                return 4
            if data.get("ok") is False:
                return 3
        if op == "check" and not data["ok"]:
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
