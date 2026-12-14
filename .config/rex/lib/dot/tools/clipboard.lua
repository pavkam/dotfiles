-- The system clipboard: the Mac pasteboard (osascript JXA), Wayland
-- (wl-paste) or X11 (xclip, xsel). Detection is plain Lua; reading runs the
-- one tool directly.
local M = {}

-- Native Copy leaves the pasteboard untouched without a selection, so callers
-- compare revisions to notice a repeated copy of the same text.
M.pasteboard_script = [[
function run(argv) {
  ObjC.import("AppKit");
  const board = $.NSPasteboard.generalPasteboard;
  const revision = String(board.changeCount);
  if (argv[0] === "revision" || argv[0] === revision) {
    return JSON.stringify({revision: revision});
  }
  const text = ObjC.unwrap(board.stringForType($.NSPasteboardTypeString));
  if (String(board.changeCount) !== revision) throw Error("Clipboard changed while reading");
  return JSON.stringify({revision: revision, text: text || null});
}
]]

function M.has_pasteboard(sys_backend) return sys_backend:which("/usr/bin/osascript") ~= nil end

-- mode: "read", "revision" or a revision to compare. Returns the decoded
-- { revision, text } table, or nil and a message.
function M.pasteboard(sys_backend, mode, decode)
  local result = sys_backend:run({ "/usr/bin/osascript", "-l", "JavaScript", "-e", M.pasteboard_script, mode },
    { timeout = 4 })
  if not result.ok then return nil, result.stderr ~= "" and result.stderr or "Cannot read the Mac clipboard" end
  local contents = decode(result.stdout)
  if type(contents) ~= "table" or not contents.revision then return nil, "Cannot read the Mac clipboard" end
  return contents
end

-- The reader for a Linux desktop session, or nil on a headless host.
function M.linux_argv(sys_backend)
  if (sys_backend:getenv("WAYLAND_DISPLAY") or "") ~= "" and sys_backend:which("wl-paste") then
    return { "wl-paste", "--no-newline" }
  end
  if (sys_backend:getenv("DISPLAY") or "") ~= "" then
    if sys_backend:which("xclip") then return { "xclip", "-selection", "clipboard", "-o" } end
    if sys_backend:which("xsel") then return { "xsel", "--clipboard", "--output" } end
  end
end

-- The writer for this machine's clipboard (stdin is the text), or nil.
function M.write_argv(sys_backend)
  if sys_backend:which("pbcopy") then return { "pbcopy" } end
  if (sys_backend:getenv("WAYLAND_DISPLAY") or "") ~= "" and sys_backend:which("wl-copy") then return { "wl-copy" } end
  if (sys_backend:getenv("DISPLAY") or "") ~= "" then
    if sys_backend:which("xclip") then return { "xclip", "-selection", "clipboard" } end
    if sys_backend:which("xsel") then return { "xsel", "--clipboard", "--input" } end
  end
end

-- Clipboard text on a Linux desktop, or nil and a message.
function M.read_linux(sys_backend)
  local argv = M.linux_argv(sys_backend)
  if not argv then return nil, "No clipboard on this host" end
  local result = sys_backend:run(argv, { timeout = 4 })
  if result.ok then return result.stdout end
  return nil, "No clipboard on this host"
end

return M
