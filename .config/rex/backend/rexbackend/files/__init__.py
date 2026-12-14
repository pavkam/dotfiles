"""Files: work on the machine a Files pane browses.

  files find <root> <query> <offset> [--hide-hidden]   path search, JSON page
  files hosted <mode> <args…>                          GitHub/GitLab activity, JSON
"""
import json
import subprocess
import sys


def main(args):
    command, rest = (args[0], args[1:]) if args else ("", [])
    if command == "find":
        from . import find
        try:
            print(json.dumps(find.page(rest[0], rest[1], int(rest[2]), "--hide-hidden" not in rest[3:])))
        except OSError as exc:
            sys.stderr.write(str(exc) + "\n")
            return 1
        return 0
    if command == "hosted":
        from . import hosted
        # Provider failures are data: the viewer shows {"error": …} in place.
        try:
            print(json.dumps(hosted.main(rest), ensure_ascii=False))
        except (ValueError, OSError, KeyError, subprocess.TimeoutExpired) as exc:
            print(json.dumps({"error": str(exc)}))
        return 0
    sys.stderr.write("Usage: files <find|hosted> <args…>\n")
    return 2
