#!/usr/bin/env python3
"""Screenshot Rex plugin panes at several sizes.

Opens a plugin through its real Rex action in a private session, resizes the
pane, captures it with the terminal palette and renders PNG (or GIF) files
with headless Chromium.

  screens.py activity --sizes 60x20,120x36,200x56 --out .tmp/screens
  screens.py tasks --keys tab,tab --frames 6 --interval 250
  screens.py files --host ssh://devbox --cwd /srv
"""
import argparse, html, json, os, shutil, subprocess, sys, tempfile, time

ACTIONS = {
    "activity": "open_activity", "files": "open_files", "tree": "open_files_tree",
    "tasks": "open_tasks", "browser": "toggle_browser", "notes": "open_notes",
}
FONT_PX, CHAR_W, LINE_H, PAD = 14, 0.6021, 1.2, 10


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


def render(fragment, cols, rows, png, chromium):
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
    p.add_argument("--wait", type=float, default=2.5, help="seconds to let the view load")
    p.add_argument("--settle", type=float, default=2.0, help="seconds to let a resize redraw")
    p.add_argument("--frames", type=int, default=1, help="frames per size; >1 makes a GIF")
    p.add_argument("--interval", type=int, default=200, help="ms between frames")
    p.add_argument("--cwd", default=os.getcwd(), help="working directory of the source shell")
    p.add_argument("--host", default=None, help="Rex server (label or ssh:// address) to run on")
    p.add_argument("--out", default=".tmp/screens", help="output directory")
    p.add_argument("--name", default=None, help="file name prefix")
    p.add_argument("--keep", action="store_true", help="leave the session open")
    a = p.parse_args()

    chromium = shutil.which("chromium") or shutil.which("chromium-browser") or shutil.which("google-chrome")
    if not chromium:
        raise SystemExit("Install Chromium to render screenshots")
    os.makedirs(a.out, exist_ok=True)
    action = ACTIONS.get(a.plugin, a.plugin)
    name = a.name or a.plugin
    created = json.loads(rex("new", f"screens-{name}", "-c", a.cwd, "--json", server=a.host))
    session = created["session_id"]
    shell = created["initial_windows"][0]["block_ids"][0]
    outputs = []
    try:
        time.sleep(0.8)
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
        for size in a.sizes.split(","):
            cols, rows = (int(v) for v in size.lower().split("x"))
            rex("block", "call", "-s", session, "-b", target, "resize",
                json.dumps({"columns": cols, "rows": rows}), server=a.host)
            time.sleep(a.settle)
            for key in filter(None, a.keys.split(",")):
                rex("send-key", "-s", session, "-b", target, key, server=a.host)
                time.sleep(0.35)
            if a.text:
                rex("send", "-s", session, "-b", target, a.text, server=a.host)
                time.sleep(0.5)
            time.sleep(0.4)
            frames = []
            for i in range(a.frames):
                png = os.path.join(a.out, f"{name}-{cols}x{rows}" + (f"-f{i:02d}" if a.frames > 1 else "") + ".png")
                render(capture_html(session, target, a.host), cols, rows, png, chromium)
                frames.append(png)
                if i + 1 < a.frames:
                    time.sleep(a.interval / 1000)
            if a.frames > 1 and shutil.which("convert"):
                gif = os.path.join(a.out, f"{name}-{cols}x{rows}.gif")
                subprocess.run(["convert", "-delay", str(max(2, a.interval // 10)), "-loop", "0",
                                *frames, gif], check=True)
                outputs.append(gif)
            else:
                outputs.extend(frames)
            text = rex("capture", "-s", session, "-b", target, "--trim", server=a.host)
            with open(os.path.join(a.out, f"{name}-{cols}x{rows}.txt"), "w") as f:
                f.write(text)
    finally:
        if not a.keep:
            rex("kill", session, server=a.host, check=False)
    print("\n".join(os.path.abspath(o) for o in outputs))


if __name__ == "__main__":
    main()
