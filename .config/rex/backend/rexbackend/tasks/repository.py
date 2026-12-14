"""Which board a directory uses, and the repository identity cross-host boards share."""
import os
import re

from . import system
from .values import fail


def _absolute(value, base):
    return value if os.path.isabs(value) else os.path.join(base, value)


def main_worktree(directory):
    """The main worktree of the Git checkout containing directory (physical), or
    None outside Git. A linked worktree's .git file names its private git
    directory, whose commondir file points at the main worktree's .git."""
    current = directory
    while True:
        dotgit = os.path.join(current, ".git")
        if os.path.isdir(dotgit):
            return current
        if os.path.isfile(dotgit):
            match = re.match(r"gitdir:\s*(.*?)\s*$", system.read_text(dotgit) or "", re.S)
            gitdir = match and _absolute(match.group(1), current)
            common = gitdir and system.read_text(os.path.join(gitdir, "commondir"))
            # No commondir: a submodule or another single-worktree layout.
            if not common:
                return current
            common = _absolute(common.strip(), gitdir)
            common = system.realpath(common) or os.path.normpath(common)
            # A bare repository's worktrees share the repository directory itself.
            return os.path.dirname(common) if os.path.basename(common) == ".git" else common
        parent = os.path.dirname(current)
        if parent == current:
            return None
        current = parent


def root(directory=None):
    """The directory holding the board for directory (default: $REX_TASK_REPOSITORY
    or the working directory): the main worktree inside Git, else the nearest
    directory above with a .tasks board, else the directory itself."""
    wanted = directory or os.environ.get("REX_TASK_REPOSITORY") or "."
    if not isinstance(wanted, str) or wanted == "":
        fail("Expected a repository directory")
    wanted = system.expand(wanted)
    resolved = system.realpath(wanted)
    problem = "No such file or directory"
    if resolved and not os.path.isdir(resolved):
        resolved, problem = None, "Not a directory"
    if not resolved:
        fail("Cannot resolve the board for %s: %s" % (wanted, problem))
    main = main_worktree(resolved)
    if main:
        return main
    current = resolved
    while not os.path.isdir(os.path.join(current, ".tasks")):
        parent = os.path.dirname(current)
        if parent == current:
            return resolved
        current = parent
    return current


def portable(directory=None):
    path, home = root(directory), os.environ["HOME"]
    if path == home or path.startswith(home + "/"):
        return "~" + path[len(home):]
    return path


def board(directory=None):
    return root(directory).rstrip("/") + "/.tasks"


def normalize_origin(url):
    """"git@GitHub.com:Org/Repo.git", "ssh://git@github.com:22/Org/Repo" and
    "https://user:token@github.com/Org/Repo/" all become "github.com/Org/Repo".
    Local paths become "file:/abs/path". None for an empty value."""
    if not isinstance(url, str):
        return None
    url = url.strip()
    if url == "":
        return None
    host = None
    scheme = re.match(r"([A-Za-z][A-Za-z0-9+.-]*)://(.*)$", url, re.S)
    if scheme and scheme.group(1).lower() == "file":
        path = scheme.group(2)
    elif scheme:
        authority, path = re.match(r"([^/]*)(.*)$", scheme.group(2), re.S).groups()
        host = re.sub(r":\d*$", "", re.sub(r"^.*@", "", authority))
    elif re.match(r"[^/:]+:[^/]", url) or re.match(r"[^/:]+:/[^/]", url):
        host, path = re.match(r"([^:]+):(.*)$", url, re.S).groups()
        host = re.sub(r"^.*@", "", host)
    else:
        path = url
    path = re.sub(r"/+", "/", path)
    path = re.sub(r"/$", "", path)
    path = re.sub(r"\.git$", "", path)
    path = re.sub(r"/$", "", path)
    if host is None:
        return "file:" + path
    path = re.sub(r"^/", "", path)
    path = re.sub(r"^~/", "", path)
    return host.lower() + "/" + path


def _git(directory, args):
    return system.run_result(["git", "--no-pager", "--no-optional-locks", "-C", directory] + args, timeout=10)


def identity(directory=None):
    """{origin, root, path, key} for the checkout containing directory. key
    prefers origin + root commit, then the root commit, then the home-relative
    path (the board each host used before identities existed)."""
    top = root(directory)
    ok, _, out, _ = _git(top, ["config", "--get", "remote.origin.url"])
    origin = normalize_origin(out.decode("utf-8", "replace").strip()) if ok else None
    commit = None
    ok, _, out, _ = _git(top, ["rev-list", "--max-parents=0", "HEAD"])
    if ok:
        for line in sorted(re.findall(r"[0-9a-fA-F]+", out.decode("ascii", "replace"))):
            if len(line) >= 40 and (commit is None or line < commit):
                commit = line
    path = portable(top)
    if origin and commit:
        key = "git:" + origin + "#" + commit
    elif commit:
        key = "root:" + commit
    else:
        key = "path:" + path
    return {"origin": origin, "root": commit, "path": path, "key": key}
