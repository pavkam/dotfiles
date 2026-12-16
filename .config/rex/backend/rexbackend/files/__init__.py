"""Files: work on the machine a Files pane browses.

  files list <dir>                                 directory listing (framed, see listing.py)
  files search <dir> <query> [hidden]              recursive path search, same frames
  files info <path> [--details]                    metadata, link target and optional account names and dates
  files count <dir>                                recursive regular file count and completeness
  files mtimes <path…>                             mtime per path, for change polling
  files peek <dir>                                 the first 200 names, for the preview
  files hexdump <file> <bytes>                     the head of a file as hex
  files cat <file>                                 a regular file's bytes
  files locate <cwd>                               a shell's directory as a physical path
  files anchor home|cwd                            the base for a relative address
  files op <step> <args…>                          one step of a file operation (ops.py)
  files archive stage|pack|unpack <args…>          archives (archive.py)
  files places read|set <args…>                    bookmarks (places.py)
  files find <root> <query> <offset> [--hide-hidden]   path search, JSON page
  files hosted <mode> <args…>                      GitHub/GitLab activity, JSON
"""
import json
import subprocess
import sys

from .common import Failure, err


def run(command, rest):
    from . import listing
    if command == "list":
        listing.listing(rest[0])
    elif command == "search":
        listing.search(rest[0], rest[1], rest[2:3] == ["hidden"])
    elif command == "info":
        listing.info(rest[0], details=rest[1:] == ["--details"])
    elif command == "count":
        listing.count_files(rest[0])
    elif command == "mtimes":
        listing.mtimes(rest)
    elif command == "peek":
        listing.peek(rest[0])
    elif command == "hexdump":
        listing.hexdump(rest[0], int(rest[1]))
    elif command == "cat":
        listing.cat(rest[0])
    elif command == "locate":
        listing.locate(rest[0] if rest else "")
    elif command == "anchor":
        listing.anchor(rest[0])
    elif command == "op":
        from . import ops
        return ops.main(rest)
    elif command == "archive":
        from . import archive
        return archive.main(rest)
    elif command == "places":
        from . import places
        return places.main(rest)
    else:
        return None
    return 0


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
    try:
        status = run(command, rest)
    except Failure as exc:
        sys.stdout.flush()
        err(str(exc))
        return 1
    except IndexError:
        status = None
    finally:
        try:
            sys.stdout.flush()
        except BrokenPipeError:
            pass
    if status is None:
        sys.stderr.write("Usage: files <list|search|info|count|mtimes|peek|hexdump|cat|locate|anchor|op|archive|places|find|hosted> <args…>\n")
        return 2
    return status
