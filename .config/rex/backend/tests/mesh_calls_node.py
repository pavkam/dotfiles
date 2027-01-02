"""The mesh command of the interface tests: like mesh_quick.py, with the config.yaml of each computer in its own folder."""
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
# The computers of a test share one HOME, so each one reads the settings in the folder of its own mesh.
os.environ["DOTFILES_CONFIG"] = str(Path(os.environ["MESH_HOME"]) / "config.yaml")
from rexbackend.mesh import directory, main, service  # noqa: E402

directory.BELL_AFTER = 1
# The daemon has to run this file too.
service.COMMAND = (str(Path(__file__).resolve()),)
if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
