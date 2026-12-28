"""The mesh command with a bell that rings after one second instead of half a minute."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from rexbackend.mesh import directory, main, service  # noqa: E402

directory.BELL_AFTER = 1
# The daemon has to run this file too.
service.COMMAND = (str(Path(__file__).resolve()),)
if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
