"""The mesh command with a bell that rings after one second instead of half a minute."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import mesh  # noqa: E402
from meshlib import directory, service  # noqa: E402

directory.BELL_AFTER = 1
# The daemon has to run this file too.
service.SCRIPT = Path(__file__).resolve()
if __name__ == "__main__":
    sys.exit(mesh.main(sys.argv[1:]))
