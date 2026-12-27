"""Exercise the real stream and a button in the rear of two overlapping windows.

run.sh --live supplies both executables. Only the test process's windows are
eligible, even if another application uses the same name or window titles.
"""
import base64
import json
import os
from pathlib import Path
import pty
import re
import select
import signal
import subprocess
import sys
import time
import tty
import zlib

WORK = Path(sys.argv[1])
ADAPTER = WORK / "rex-mac-apps"


def sample_windows(sample):
    for _ in range(40):
        state = json.loads(subprocess.check_output([ADAPTER, "list"]))
        if not (state["screen"] and state["control"]):
            raise RuntimeError("The live check requires Screen Recording and Accessibility")
        assert sample.poll() is None
        own = [w for w in state["windows"] if w["pid"] == sample.pid]
        if len(own) == 2:
            return own
        time.sleep(0.1)
    raise RuntimeError("Two sample windows did not open")


class Stream:
    def __init__(self, window, mode):
        reader, self.writer = os.pipe()
        self.pending = bytearray()
        self.pid, self.tty = pty.fork()
        if self.pid == 0:
            tty.setraw(0)
            os.dup2(reader, 0)
            os.close(reader)
            os.close(self.writer)
            os.execv(ADAPTER, [str(ADAPTER), "stream", str(window["id"]), str(window["pid"]), mode])
        os.close(reader)

    def send(self, op, **args):
        os.write(self.writer, json.dumps(dict(op=op, **args)).encode() + b"\n")

    def frame(self, limit):
        while b"\x1b8" not in self.pending:
            if time.monotonic() > limit:
                raise TimeoutError("No complete Kitty image")
            if not select.select([self.tty], [], [], 0.1)[0]:
                continue
            data = os.read(self.tty, 65536)
            if not data:
                raise RuntimeError("Stream stopped", bytes(self.pending[-120:]))
            self.pending += data
        raw, _, self.pending = self.pending.partition(b"\x1b8")
        position = re.search(rb"\x1b7\x1b\[([0-9]+);([0-9]+)H", raw)
        row, col = map(int, position.groups())
        chunks = re.findall(rb"\x1b_G([^;]*);([a-zA-Z0-9/+=]+)\x1b\\", raw)
        params = dict(field.split("=") for field in chunks[0][0].decode().split(","))
        width, height, cols, rows = (int(params[k]) for k in ("s", "v", "c", "r"))
        assert all(0 < len(data) <= 4096 for _, data in chunks)
        assert chunks[-1][0].endswith(b"m=0")
        rgb = zlib.decompress(base64.b64decode(b"".join(data for _, data in chunks), validate=True))
        assert len(rgb) == width * height * 3 and len(set(rgb)) > 4
        return rgb, width, (col - 1 + cols / 2) * 10, (row - 1 + rows / 2) * 20

    def close(self):
        os.close(self.writer)
        try:
            limit = time.monotonic() + 3
            while time.monotonic() < limit:
                if select.select([self.tty], [], [], 0.05)[0]:
                    try:
                        os.read(self.tty, 65536)
                    except OSError:
                        pass
                done, status = os.waitpid(self.pid, os.WNOHANG)
                if done:
                    assert status == 0, status
                    return
            os.kill(self.pid, signal.SIGKILL)
            os.waitpid(self.pid, 0)
            raise TimeoutError("Adapter did not exit after EOF")
        finally:
            os.close(self.tty)


def check(window, log, mode):
    stream = Stream(window, mode)
    try:
        for index, columns in enumerate((72, 36), 1):
            stream.send("layout", viewport=dict(top=2, rows=22, columns=columns, cw=10, ch=20))
            limit = time.monotonic() + 9
            while True:
                rgb, width, x, y = stream.frame(limit)
                if width <= columns * 10:
                    break
            for px, py in [(1, 1), (x, y)]:
                stream.send("down", button=0, x=px, y=py)
                time.sleep(0.06)
                stream.send("up", button=0, x=px, y=py)
            time.sleep(0.35)
            events = log.read_text()
            if mode == "view":
                assert "POINTER" not in events and "PRESS" not in events
                return
            assert f'PRESS {window["title"]} {index}' in events and events.count("PRESS") == index, events
            limit = time.monotonic() + 3
            while stream.frame(limit)[0] == rgb:
                pass
        stream.send("down", button=65, x=x, y=y)
        time.sleep(0.25)
        assert f'POINTER {window["title"]} 22 ' in log.read_text()
    finally:
        stream.close()


def main():
    log = WORK / "fixture.log"
    with log.open("wb") as file:
        sample = subprocess.Popen([WORK / "PaneSample"], stdout=file)
    try:
        window = sample_windows(sample)[-1]
        check(window, log, "view")
        check(window, log, "control")
        print("Live Kitty frames, click isolation, resize, scroll and view only passed")
    finally:
        sample.terminate()
        sample.wait(timeout=3)


if __name__ == "__main__":
    main()
