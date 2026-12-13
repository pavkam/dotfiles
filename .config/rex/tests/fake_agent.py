#!/usr/bin/env python3
"""A stand-in agent pane for messaging tests.

Reports itself to Rex as an idle Claude Code program (OSC 7501), shows a
Claude-style prompt row and appends every line it receives to LOG.

  fake_agent.py LOG [--draft TEXT] [--working] [--app claude-code|codex]
"""
import argparse, sys


def status(state, app):
    sys.stdout.write(f"\033]7501;state={state}:app={app}\033\\")
    sys.stdout.flush()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("log")
    p.add_argument("--draft", default="")
    p.add_argument("--working", action="store_true")
    p.add_argument("--app", default="claude-code")
    a = p.parse_args()
    state = "working" if a.working else "idle"
    status(state, a.app)
    print("fake agent ready")
    sys.stdout.write("❯ " + a.draft + "\n")
    sys.stdout.flush()
    for line in sys.stdin:
        with open(a.log, "a") as f:
            f.write(line.replace("\x1b[200~", "").replace("\x1b[201~", ""))
        status(state, a.app)
        sys.stdout.write("❯ \n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
