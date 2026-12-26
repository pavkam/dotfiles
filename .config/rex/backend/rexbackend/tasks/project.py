"""Shared projects across Rex hosts: one board hub, a lane per participant."""
import re

from . import coordination, engine, files, jsonx, repository, system, transport
from .transport import check
from .values import Failure


def rex(args):
    out, err = system.run(["rex"] + args + ["--json"])
    check(out is not None, err or "rex failed")
    return jsonx.decode(out)


def inspect(a):
    installed = any(action.get("name") == "task_tracker" for action in rex(["actions"]).get("actions") or [])
    check(installed, "Install Rex Tasks and reload Rex config on this host")
    info = {"instance": rex(["whoami"]).get("instance_id"), "projects": [], "repository": None}
    try:
        top = repository.root(a.get("repository"))
    except Exception:
        return info
    info["repository"] = top

    def collect(db):
        for item_id, row in sorted(db.items.items()):
            if row.get("kind") == "project" and row.get("deleted") == 0 and row.get("title") == a.get("title"):
                info["projects"].append(item_id)
    files.transaction(top + "/.tasks", False, collect)
    return info


def connect_board(a):
    config = transport.settings(a.get("origin"))
    target = config["boards"].get(a.get("board")) or config["boards"].get(a.get("fallback_board")) or a.get("dest")
    if not a.get("save"):
        check(transport.identity(target, config).get("instance_id") == a.get("instance"),
              str(a.get("board")) + " reaches a different Rex server")
        return {"target": target, "origin": config["origin"]}
    path = transport.config_path()
    system.mkdir(path.rpartition("/")[0], 0o700)

    def locked():
        config = transport.settings(a.get("origin"))
        check(config["origin"] == a.get("origin"), "Worker identity changed during setup")
        board = a["board"]
        check(not config["boards"].get(board) or config["boards"][board] == a.get("dest"), "Board changed during setup")
        config["repositories"] = config.get("repositories") or {}
        check(not config["repositories"].get(board) or config["repositories"][board] == a.get("repository"),
              "Board already targets another repository")
        if config["boards"].get(board) != a.get("dest") or config["repositories"].get(board) != a.get("repository"):
            check(not system.is_link(path), "Cannot automatically edit a symlinked task-boards.json")
            config["boards"][board], config["repositories"][board] = a.get("dest"), a.get("repository")
            system.atomic(path, jsonx.encode(config, True) + "\n")
        return {"origin": config["origin"]}
    return system.lock(re.sub(r"\.json$", ".lock", path), locked)


def start(a):
    check(system.block(a.get("block")), "Expected the coordinator's full Rex block ID")

    def run(db):
        t = engine.new(db, a["block"] + "@" + transport.alias(a.get("origin")), a.get("agent"),
                       a.get("pane_name"), a.get("pane_program"))
        existing = t.rows("project", {"title": a.get("title")})
        check(len(existing) <= 1, "Several projects have this title. Choose a unique title")
        lanes = {}
        if existing:
            p = existing[0]["id"]
            for r in t.rows("lane", {"parent": p}):
                lanes[r["title"]] = r["id"]
            for name in a.get("hosts") or []:
                check(lanes.get(name), "Project already exists with different lanes")
            coordination.set_watch(t, p, True)
        else:
            p = t.create({"kind": "project", "title": a.get("title"), "description": a.get("description"),
                          "icon": "⇄"})["id"]
            coordination.run(t, "coordinate", {"id": p})
            for name in a.get("hosts") or []:
                lanes[name] = t.create({"kind": "lane", "parent": p, "title": name})["id"]
        return {"id": p, "created": not existing, "lanes": lanes, "coordinator": coordination.coordinator(t, p)}
    return files.transaction(repository.board(a.get("repository")), True, run)


def participant(a):
    op = {"inspect": inspect, "route": connect_board, "start": start}.get(a.get("op"))
    check(op, "Unknown participant operation")
    return op(a)


def resolve(a):
    hosts, names, used = {}, [], set()
    for raw in (a.get("hosts") or "").split(","):
        name = raw.strip().lower()
        if name == "local":
            continue
        match = None
        for entry in a.get("inventory") or []:
            entry = entry.get("host") or entry
            if (entry.get("label") or "").lower() == name:
                check(match is None, "Ambiguous Rex host")
                match = entry
        check(match, "Expected one saved Rex host named " + raw + ". Check rex hosts list")
        dest = None
        for address in match.get("endpoints") or []:
            found = re.match(r"ssh://(.+)$", address)
            if found:
                dest = found.group(1)
                break
        check(dest, match["label"] + " needs an SSH endpoint in Rex")
        if match["label"] not in hosts:
            check(dest not in used and match["label"] != "Coordinator", "Choose distinct worker hosts")
            used.add(dest)
            hosts[match["label"]] = transport.alias(dest)
            names.append(match["label"])
    check(names, "Specify at least one remote Rex host")
    return hosts, names


def setup(block, a):
    check(system.block(block), "Start the project from a Rex pane")
    title = a.get("title")
    check(isinstance(title, str) and title.strip() and not re.search(r"[\x00-\x1f\x7f]", title),
          "A single-line project title is required")
    a["title"] = title.strip()
    hosts, names = resolve(a)
    directory = a.get("repository") or repository.portable(a.get("directory"))
    info, seen, candidates, existing = {}, {a.get("instance")}, [], []
    for name in names:
        r = transport.participant(hosts[name], {"op": "inspect", "title": a["title"], "repository": directory})
        info[name] = r
        check(r.get("instance") and r["instance"] not in seen, "Each participant must be a different Rex server")
        seen.add(r["instance"])
        if r.get("repository"):
            candidates.append(name)
        if r.get("projects"):
            existing.append(name)
    check(len(existing) <= 1, "This title already exists on multiple hosts")
    check(candidates, "No participant has a directory at " + directory)
    candidates.sort(key=lambda x: x.lower())
    issues = []
    for hub in existing or candidates:
        target = info[hub]
        base = re.sub(r"[^a-z0-9_.\-]+", "-", hub.lower())
        base = re.sub(r"[-.]+$", "", re.sub(r"^[-.]+", "", base))
        check(base != "" and base != "local", "Choose a short Rex label for " + hub)
        board = base[:115] + "-" + system.sha256(target["repository"])[:12]
        participants = ["Coordinator"] + names
        routes = {}

        def route(name, save, hub=hub, board=board, base=base, target=target, routes=routes):
            previous = routes.get(name)
            args = {"op": "route", "board": board, "dest": previous["target"] if save else hosts[hub],
                    "origin": previous["origin"] if save else hosts.get(name), "instance": target["instance"],
                    "save": save, "repository": target["repository"], "fallback_board": base}
            if name == "Coordinator":
                return connect_board(args)
            return transport.participant(hosts[name], args)
        try:
            origins = set()
            for name in participants:
                if name != hub:
                    routes[name] = route(name, False)
                    origin = routes[name]["origin"]
                    check(origin not in origins, "Worker origin names must be distinct")
                    origins.add(origin)
        except Exception as error:
            issues.append(hub + ": " + str(error))
            continue
        for name in participants:
            if name != hub:
                route(name, True)
        out = transport.participant(hosts[hub], {
            "op": "start", "title": a["title"], "description": a.get("description") or "",
            "repository": target["repository"], "hosts": participants, "block": block,
            "origin": routes["Coordinator"]["origin"], "agent": a.get("agent") or "Coordinator",
            "pane_name": a.get("pane_name") or "", "pane_program": a.get("pane_program") or ""})
        out["board"], out["authority"], out["title"], out["participants"] = board, hub, a["title"], []
        for name in participants:
            row = {"host": "local" if name == "Coordinator" else name, "board": "local" if name == hub else board,
                   "project": out["id"], "lane": out["lanes"].get(name)}
            if name == hub:
                row["repository"] = target["repository"]
            if name != "Coordinator":
                row["handoff"] = (
                    "Use Rex Tasks from your own pane on %s. Include board=%s on every task_tracker call.%s "
                    "Run op=watch id=%d since=0 and read the brief. In team mode join and wait for the lead's "
                    "assignment. Only builders claim with op=claim project=%d lane=%d. Post evidence and send "
                    "questions to the lead. The lead integrates team work.") % (name, row["board"],
                                        (" Start in directory " + row["repository"] + ".") if row.get("repository") else "",
                                        out["id"], out["id"], row["lane"])
            out["participants"].append({k: v for k, v in row.items() if v is not None})
        return out
    raise Failure("No shared board reachable by all participants. " + " / ".join(issues))
