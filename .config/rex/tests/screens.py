#!/usr/bin/env python3
"""Screenshot Rex plugin panes at several sizes.

Opens a plugin through its real Rex action in a private session, resizes the
pane, captures it with the terminal palette and renders PNG (or GIF) files
with headless Chromium.

  screens.py activity --sizes 60x20,120x36,200x56 --out .tmp/screens
  screens.py tasks --keys tab,tab --frames 6 --interval 250
  screens.py files --host ssh://devbox --cwd /srv
  screens.py files --ssh rigbox --remote-cwd /tmp --sizes 90x28
  screens.py tasks --lint          # also report glyphs the fonts lack
  screens.py tasks --text-only --sizes 48x44   # text captures only, no Chromium
  screens.py lint --out DIR        # lint earlier .txt captures only
  screens.py files --burst 30 --burst-key ctrl+r --sizes 90x28   # motion with real timings

--ssh ALIAS starts the user-space sshd rig (ssh_rig.py), types
`ssh -F <rig>/ssh_config -t ALIAS` into the source shell, waits until the
pane's foreground process is ssh and the remote shell has reported its
directory, then opens the plugin. The rig stops afterwards unless another run
still uses it. Aliases: rigbox, rigplain, rigjump (see ssh_rig.py).

--burst N captures up to N distinct screens in a tight loop (burst.lua, about
4 ms per capture inside Rex), typing --burst-key after the first one, for at
most --burst-seconds. Only screens that differ are kept. Each becomes a PNG,
the set an animated GIF with the measured delays, and <name>-<size>-timeline.txt
lists every frame's offset in ms with the rows that changed.
"""
import argparse, html, json, os, shlex, shutil, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))

ACTIONS = {
    "activity": "open_activity", "agent_usage": "open_agent_usage", "files": "open_files", "tree": "open_files_tree",
    "tasks": "open_tasks", "browser": "toggle_browser", "notes": "open_notes", "mac_apps": "open_mac_apps",
}
FONT_PX, CHAR_W, LINE_H, PAD = 14, 0.6021, 1.2, 10
HERE = os.path.dirname(os.path.realpath(__file__))
# Bytes a terminal sends for rex send-key names, for keys typed inside a burst.
KEY_BYTES = {
    "enter": "\r", "tab": "\t", "esc": "\x1b", "escape": "\x1b", "space": " ", "backspace": "\x7f",
    "up": "\x1b[A", "down": "\x1b[B", "right": "\x1b[C", "left": "\x1b[D",
    "home": "\x1b[H", "end": "\x1b[F", "pageup": "\x1b[5~", "pagedown": "\x1b[6~",
    "f1": "\x1bOP", "f2": "\x1bOQ", "f3": "\x1bOR", "f4": "\x1bOS", "f5": "\x1b[15~",
    "f6": "\x1b[17~", "f7": "\x1b[18~", "f8": "\x1b[19~", "f9": "\x1b[20~", "f10": "\x1b[21~",
    "f11": "\x1b[23~", "f12": "\x1b[24~",
}


def key_bytes(name):
    name = name.lower()
    if name.startswith("ctrl+") and len(name) == 6:
        return chr(ord(name[5]) & 31)
    if name in KEY_BYTES:
        return KEY_BYTES[name]
    if len(name) == 1:
        return name
    raise SystemExit(f"--burst-key {name}: unknown key")


def burst(session, target, server, a, base, cols, rows, chromium):
    """Capture distinct frames around one key press and render them with real timings."""
    log = base + "-burst.jsonl"
    args = {"block": target, "out": os.path.abspath(log), "frames": a.burst,
            "seconds": a.burst_seconds, "data": key_bytes(a.burst_key) if a.burst_key else ""}
    rex("do", "-s", session, "-b", target, os.path.join(HERE, "burst.lua"), "--args", json.dumps(args),
        server=server, timeout=a.burst_seconds + 30)
    with open(log) as f:
        frames = [json.loads(line) for line in f if line.strip()]
    if not frames:
        raise SystemExit("burst captured nothing")
    pngs, lines, previous = [], [], None
    for i, frame in enumerate(frames):
        png = f"{base}-b{i:02d}.png"
        render(frame["html"], cols, rows, png, chromium)
        pngs.append(png)
        rows_now = frame["text"].split("\n")
        changed = [str(r + 1) for r, line in enumerate(rows_now)
                   if previous is None or r >= len(previous) or previous[r] != line]
        if previous is None:
            what = "first"
        else:
            what = "rows " + ",".join(changed) if changed else "colour only"
        lines.append(f"{frame['ms']:6d} ms  {what}")
        previous = rows_now
    gaps = [b["ms"] - f["ms"] for f, b in zip(frames, frames[1:])]
    span = (frames[-1]["ms"] - frames[0]["ms"]) / 1000
    summary = f"{len(frames)} distinct frames over {span:.2f} s"
    if gaps:
        summary += f", median gap {sorted(gaps)[len(gaps) // 2]} ms"
    with open(base + "-timeline.txt", "w") as f:
        f.write(summary + "\n" + "\n".join(lines) + "\n")
    outputs = [base + "-timeline.txt"]
    if len(pngs) > 1 and shutil.which("convert"):
        cmd = ["convert", "-loop", "0"]
        for png, delay in zip(pngs, gaps + [100]):
            cmd += ["-delay", str(max(2, round(delay / 10))), png]
        subprocess.run(cmd + [base + ".gif"], check=True)
        outputs.append(base + ".gif")
    else:
        outputs.extend(pngs)
    print(summary, file=sys.stderr)
    return outputs


def rex(*args, server=None, check=True, timeout=30):
    cmd = ["rex"] + (["-S", server] if server else []) + list(args)
    out = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    if check and out.returncode:
        raise SystemExit(f"{' '.join(cmd)}: {out.stderr.strip() or out.stdout.strip()}")
    return out.stdout


def blocks(session, server):
    data = json.loads(rex("block", "ls", "-s", session, "--json", server=server))
    return {b["block_id"] for b in data.get("blocks", []) if b.get("placement") == "placed"}


def capture_html(session, block, server):
    raw = rex("block", "call", "-s", session, "-b", block, "format",
              json.dumps({"format": "html", "extra_palette": True}), server=server)
    return json.loads(raw)["content"]


def enter_ssh(session, shell, alias, remote_cwd, config, server):
    """Run plain ssh in the source shell and wait for the remote shell."""
    remote = (f"cd {shlex.quote(remote_cwd)} && " if remote_cwd else "") + 'exec "$SHELL" -l'
    command = f"ssh -F {shlex.quote(config)} -t {alias} {shlex.quote(remote)}"
    rex("send", "-s", session, "-b", shell, command, server=server)
    time.sleep(0.3)
    rex("send-key", "-s", session, "-b", shell, "enter", server=server)
    foreground = False
    for _ in range(80):
        call = lambda m: json.loads(rex("block", "call", "-s", session, "-b", shell, m,
                                        server=server, check=False) or "{}")
        if not foreground:
            foreground = (call("process").get("foreground") or {}).get("name") == "ssh"
        elif "ssh" in ((call("pwd").get("owner") or {}).get("name"),
                       (call("title").get("owner") or {}).get("name")):
            return  # the remote shell reported its directory (OSC 7) or title
        time.sleep(0.25)
    if not foreground:
        raise SystemExit(f"ssh {alias} did not start in the source shell")
    print("warning: the remote shell reported neither OSC 7 nor a title", file=sys.stderr)


# The font stack render() uses; the lint reports codepoints none of them covers.
FONT_STACK = ("DejaVu Sans Mono", "Symbols Nerd Font Mono", "Symbols Nerd Font", "Noto Color Emoji")
_coverage = {}


def covered(char):
    """True when a font in FONT_STACK has the glyph, None without fontconfig."""
    code = ord(char)
    if code not in _coverage:
        out = subprocess.run(["fc-list", f":charset={code:x}", "family"], capture_output=True, text=True)
        families = {f.strip() for line in out.stdout.splitlines() for f in line.split(",")}
        _coverage[code] = any(f in families for f in FONT_STACK)
    return _coverage[code]


def lint(path):
    """Print path:row:col for each glyph the screenshot fonts lack. Returns the count."""
    if not shutil.which("fc-list"):
        print(f"{path}: fontconfig not found, glyph lint skipped", file=sys.stderr)
        return 0
    found = 0
    with open(path, encoding="utf-8") as f:
        for row, line in enumerate(f, 1):
            for col, char in enumerate(line.rstrip("\n"), 1):
                code = ord(char)
                # ASCII, joiners and variation selectors never need a glyph of their own.
                if code < 0x80 or code in (0x200D, 0xFE0E, 0xFE0F) or not char.isprintable():
                    continue
                if not covered(char):
                    found += 1
                    print(f"{path}:{row}:{col}: missing glyph U+{code:04X} {char}")
    return found


def cell_grid(fragment):
    """Pin every non-ASCII glyph to its terminal cell width so icons from a
    fallback font cannot push the rest of the row out of the grid."""
    import re, unicodedata
    def cells(text):
        out = []
        chars = list(html.unescape(text))
        skip = False
        for i, ch in enumerate(chars):
            if skip:
                skip = False
                continue
            if ord(ch) < 0x80:
                out.append(html.escape(ch, quote=False))
            else:
                wide = unicodedata.east_asian_width(ch) in ("W", "F")
                # Nerd Font icons live in the Private Use Areas: draw them from the
                # cell's left edge in the Mono symbols font, as terminals do.
                icon = 0xE000 <= ord(ch) <= 0xF8FF or ord(ch) >= 0xF0000
                font = "font-family:'Symbols Nerd Font Mono';font-size:0.85em;" if icon else ""
                width = 2 if wide else 1
                out.append('<span style="display:inline-block;width:%dch;height:1lh;line-height:inherit;vertical-align:top;overflow:visible;%s">%s</span>'
                           % (width, font, html.escape(ch, quote=False)))
        return "".join(out)
    return "".join(part if part.startswith("<") else cells(part)
                   for part in re.split(r"(<[^>]*>)", fragment))


def render(fragment, cols, rows, png, chromium):
    fragment = cell_grid(fragment)
    width = int(cols * FONT_PX * CHAR_W + 2 * PAD) + 1
    height = int(rows * FONT_PX * LINE_H + 2 * PAD) + 1
    page = f"""<!doctype html><meta charset=utf-8><style>
html,body{{margin:0;background:var(--vt-palette-0,#1d1f21);color:var(--vt-palette-7,#c5c8c6)}}
body{{padding:{PAD}px;font:{FONT_PX}px/{LINE_H} 'DejaVu Sans Mono','Symbols Nerd Font Mono','Symbols Nerd Font','Noto Color Emoji',monospace;overflow:hidden}}
body>div{{font-family:inherit!important}}</style><body>{fragment}</body>"""
    with tempfile.NamedTemporaryFile("w", suffix=".html", delete=False) as f:
        f.write(page)
    try:
        subprocess.run([chromium, "--headless=new", "--disable-gpu", "--hide-scrollbars",
                        "--no-sandbox", "--force-device-scale-factor=2",
                        f"--window-size={width},{height}", f"--screenshot={png}",
                        "file://" + f.name], capture_output=True, timeout=60, check=True)
    finally:
        os.unlink(f.name)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("plugin", help="activity, files, tree, tasks, browser or a Rex action name")
    p.add_argument("--sizes", default="56x18,90x28,140x40,220x56", help="COLSxROWS list")
    p.add_argument("--keys", default="", help="comma-separated rex send-key names sent after opening")
    p.add_argument("--text", default="", help="text typed after the keys")
    p.add_argument("--per-size", action="store_true", help="send --keys and --text again at every size")
    p.add_argument("--wait", type=float, default=2.5, help="seconds to let the view load")
    p.add_argument("--settle", type=float, default=2.0, help="seconds to let a resize redraw")
    p.add_argument("--frames", type=int, default=1, help="frames per size; >1 makes a GIF")
    p.add_argument("--interval", type=int, default=200, help="ms between frames")
    p.add_argument("--cwd", default=os.getcwd(), help="working directory of the source shell")
    p.add_argument("--host", default=None, help="Rex server (label or ssh:// address) to run on")
    p.add_argument("--rigrex", action="store_true", help="run on the sandboxed rig Rex server (ssh_rig.py rex-start)")
    p.add_argument("--ssh", default=None, metavar="ALIAS", help="enter ssh_rig.py host ALIAS (rigbox) in the source shell first")
    p.add_argument("--remote-cwd", default=None, help="directory of the remote shell with --ssh")
    p.add_argument("--out", default=".tmp/screens", help="output directory")
    p.add_argument("--name", default=None, help="file name prefix")
    p.add_argument("--keep", action="store_true", help="leave the session open")
    p.add_argument("--lint", action="store_true", help="report captured glyphs that the screenshot fonts lack")
    p.add_argument("--burst", type=int, default=0, metavar="N", help="keep up to N distinct frames from a tight capture loop")
    p.add_argument("--burst-key", default="", metavar="KEY", help="key typed after the first burst capture (f3, enter, tab, ctrl+r)")
    p.add_argument("--burst-seconds", type=float, default=2.5, help="longest burst in seconds")
    p.add_argument("--text-only", action="store_true", help="write the .txt captures only, without Chromium")
    a = p.parse_args()
    if a.rigrex:
        # A second, sandboxed Rex server reached over the rig's ssh.
        import ssh_rig
        a.host = ssh_rig.rex_start()
        os.environ["PATH"] = ssh_rig.REX_BIN + os.pathsep + os.environ.get("PATH", "")
    if a.plugin == "lint":
        # screens.py lint --out DIR checks earlier captures without opening a pane.
        paths = sorted(os.path.join(a.out, n) for n in os.listdir(a.out) if n.endswith(".txt"))
        missing = sum(lint(path) for path in paths)
        print(f"{missing} missing glyph(s) in {len(paths)} capture(s)")
        return

    chromium = shutil.which("chromium") or shutil.which("chromium-browser") or shutil.which("google-chrome")
    if a.text_only and a.burst:
        raise SystemExit("--burst renders PNGs; drop --text-only")
    if not chromium and not a.text_only:
        raise SystemExit("Install Chromium to render screenshots")
    os.makedirs(a.out, exist_ok=True)
    action = ACTIONS.get(a.plugin, a.plugin)
    name = a.name or a.plugin
    rig = None
    if a.ssh:
        if a.host:
            raise SystemExit("--ssh uses the local rig; drop --host")
        import ssh_rig
        rig = ssh_rig
        config = rig.acquire()
    session = None
    outputs = []
    try:
        created = json.loads(rex("new", f"screens-{name}", "-c", a.cwd, "--env", "START_MENU_DONE=1",
                                 "--json", server=a.host))
        session = created["session_id"]
        shell = created["initial_windows"][0]["block_ids"][0]
        time.sleep(0.8)
        if rig:
            enter_ssh(session, shell, a.ssh, a.remote_cwd, config, a.host)
        before = blocks(session, a.host)
        rex("do", "-s", session, "-b", shell, action, server=a.host, timeout=60)
        target = None
        for _ in range(40):
            new = blocks(session, a.host) - before
            if new:
                target = sorted(new)[0]
                break
            time.sleep(0.25)
        if not target:
            raise SystemExit(f"{action} opened no pane")
        time.sleep(a.wait)
        for index, size in enumerate(a.sizes.split(",")):
            cols, rows = (int(v) for v in size.lower().split("x"))
            rex("block", "call", "-s", session, "-b", target, "resize",
                json.dumps({"columns": cols, "rows": rows}), server=a.host)
            time.sleep(a.settle)
            # Wait until a redraw at the new size has settled, up to 3 s more.
            previous = None
            for _ in range(6):
                screen = rex("capture", "-s", session, "-b", target, "--trim", server=a.host)
                if screen == previous:
                    break
                previous = screen
                time.sleep(0.5)
            # Keys and text set up the state once; later sizes reuse it unless --per-size.
            if index == 0 or a.per_size:
                for key in filter(None, a.keys.split(",")):
                    rex("send-key", "-s", session, "-b", target, key, server=a.host)
                    time.sleep(0.35)
                if a.text:
                    rex("send", "-s", session, "-b", target, a.text, server=a.host)
                    time.sleep(0.5)
            time.sleep(0.4)
            if a.burst:
                outputs.extend(burst(session, target, a.host, a, os.path.join(a.out, f"{name}-{cols}x{rows}"),
                                     cols, rows, chromium))
                continue
            frames = []
            for i in range(0 if a.text_only else a.frames):
                png = os.path.join(a.out, f"{name}-{cols}x{rows}" + (f"-f{i:02d}" if a.frames > 1 else "") + ".png")
                render(capture_html(session, target, a.host), cols, rows, png, chromium)
                frames.append(png)
                if i + 1 < a.frames:
                    time.sleep(a.interval / 1000)
            if len(frames) > 1 and shutil.which("convert"):
                gif = os.path.join(a.out, f"{name}-{cols}x{rows}.gif")
                subprocess.run(["convert", "-delay", str(max(2, a.interval // 10)), "-loop", "0",
                                *frames, gif], check=True)
                outputs.append(gif)
            else:
                outputs.extend(frames)
            text = rex("capture", "-s", session, "-b", target, "--trim", server=a.host)
            capture = os.path.join(a.out, f"{name}-{cols}x{rows}.txt")
            with open(capture, "w") as f:
                f.write(text)
            if a.text_only:
                outputs.append(capture)
            if a.lint:
                lint(capture)
    finally:
        if session and not a.keep:
            rex("kill", session, server=a.host, check=False)
        if rig and not a.keep:
            rig.release()
    print("\n".join(os.path.abspath(o) for o in outputs))


if __name__ == "__main__":
    main()
