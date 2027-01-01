"""The image on the clipboard of this computer, for project attach --clipboard. Nothing is read over the network."""
import base64
import os
import re
import sys

from . import system
from .values import fail

NONE = "The clipboard of this computer holds no image. Copy a picture or a screenshot first"
# What the Mac pasteboard holds as PNG, or as TIFF (what a screenshot or a copied picture leaves) converted to PNG.
# It prints base64 text, or nothing when there is no picture.
SCRIPT = """
function run(argv) {
  ObjC.import("AppKit");
  const board = $.NSPasteboard.generalPasteboard;
  let data = board.dataForType($.NSPasteboardTypePNG);
  if (!data || !data.length) {
    const tiff = board.dataForType($.NSPasteboardTypeTIFF);
    if (!tiff || !tiff.length) return "";
    const bitmap = $.NSBitmapImageRep.imageRepWithData(tiff);
    if (!bitmap) return "";
    data = bitmap.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $.NSDictionary.dictionary);
    if (!data || !data.length) return "";
  }
  return ObjC.unwrap(data.base64EncodedStringWithOptions(0));
}
"""


def pick(listing):
    """The image type to read among the ones a clipboard offers: PNG, else the first other. Never an SVG."""
    first = None
    for line in (listing or "").splitlines():
        kind = line.strip()
        if re.fullmatch(r"image/[\w.+-]+", kind) and "svg" not in kind.lower():
            if kind.lower() == "image/png":
                return kind
            first = first or kind
    return first


def mac():
    if system.which("pngpaste"):
        ok, _, out, _ = system.run_result(["pngpaste", "-"], None, 20)
        if ok and out:
            return out
    ok, _, out, err = system.run_result(["osascript", "-l", "JavaScript", "-e", SCRIPT], None, 20)
    if not ok:
        fail("Cannot read the clipboard: " + (err.decode("utf-8", "replace").strip() or "osascript failed"))
    try:
        return base64.b64decode(out.strip(), validate=True)
    except ValueError:
        return b""


def linux():
    tools = []
    if os.environ.get("WAYLAND_DISPLAY") and system.which("wl-paste"):
        tools.append((["wl-paste", "--list-types"], lambda kind: ["wl-paste", "--type", kind]))
    if os.environ.get("DISPLAY") and system.which("xclip"):
        tools.append((["xclip", "-selection", "clipboard", "-t", "TARGETS", "-o"],
                      lambda kind: ["xclip", "-selection", "clipboard", "-t", kind, "-o"]))
    if not tools:
        fail("This computer has no clipboard tool. Install wl-clipboard (Wayland) or xclip (X11), "
             "or attach the image by its file")
    for listing, read in tools:
        ok, _, out, _ = system.run_result(listing, None, 10)
        kind = pick(out.decode("utf-8", "replace")) if ok else None
        if kind:
            ok, _, data, _ = system.run_result(read(kind), None, 30)
            if ok and data:
                return data
    return b""


def image():
    """The bytes of the picture on the clipboard."""
    data = mac() if sys.platform == "darwin" else linux()
    if not data:
        fail(NONE)
    return data
