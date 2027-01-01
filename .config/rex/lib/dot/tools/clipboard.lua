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

-- Base64 in plain Lua (5.1 has no bit operators), for the tools that hand over bytes as text.
local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local encode_char, decode_byte = {}, {}
for i = 1, 64 do
  local char = alphabet:sub(i, i)
  encode_char[i - 1], decode_byte[char:byte()] = char, i - 1
end

function M.base64_encode(bytes)
  local floor = math.floor
  local whole = #bytes - #bytes % 3
  local out = bytes:sub(1, whole):gsub("...", function(triple)
    local a, b, c = triple:byte(1, 3)
    local n = a * 65536 + b * 256 + c
    return encode_char[floor(n / 262144)] .. encode_char[floor(n / 4096) % 64]
      .. encode_char[floor(n / 64) % 64] .. encode_char[n % 64]
  end)
  local rest = #bytes - whole
  if rest == 1 then
    local n = bytes:byte(whole + 1) * 65536
    out = out .. encode_char[floor(n / 262144)] .. encode_char[floor(n / 4096) % 64] .. "=="
  elseif rest == 2 then
    local a, b = bytes:byte(whole + 1, whole + 2)
    local n = a * 65536 + b * 256
    out = out .. encode_char[floor(n / 262144)] .. encode_char[floor(n / 4096) % 64]
      .. encode_char[floor(n / 64) % 64] .. "="
  end
  return out
end

-- The bytes of base64 text (line breaks are ignored), or nil and a message.
function M.base64_decode(text)
  local clean = text:gsub("%s+", "")
  if clean:find("[^%w%+/=]") or clean:find("=[^=]") or #clean % 4 == 1 then return nil, "Invalid image data" end
  clean = clean:gsub("=+$", "")
  local floor, char = math.floor, string.char
  local whole = #clean - #clean % 4
  local out = clean:sub(1, whole):gsub("....", function(quad)
    local a, b, c, d = quad:byte(1, 4)
    local n = decode_byte[a] * 262144 + decode_byte[b] * 4096 + decode_byte[c] * 64 + decode_byte[d]
    return char(floor(n / 65536), floor(n / 256) % 256, n % 256)
  end)
  local rest = #clean - whole
  if rest == 2 then
    local a, b = clean:byte(whole + 1, whole + 2)
    out = out .. char(floor((decode_byte[a] * 64 + decode_byte[b]) / 16))
  elseif rest == 3 then
    local a, b, c = clean:byte(whole + 1, whole + 3)
    local n = decode_byte[a] * 4096 + decode_byte[b] * 64 + decode_byte[c]
    out = out .. char(floor(n / 1024), floor(n / 4) % 256)
  end
  return out
end

-- How many bytes base64 text stands for.
function M.base64_size(text)
  local clean = text:gsub("%s+", "")
  local padding = #(clean:match("=*$"))
  return math.max(0, math.floor(#clean * 3 / 4) - padding)
end

-- The picture on the Mac pasteboard as base64 text: PNG as it is, anything else
-- that a bitmap can read (TIFF, what a screenshot or a copied picture leaves)
-- converted to PNG. Empty output means there is no picture.
M.image_script = [[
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
]]

-- The type to read among those a clipboard offers: PNG if there is one, else the
-- first other picture. An SVG is text that scripts can live in, so it never counts.
function M.pick_image_type(listing)
  local first
  for line in (listing or ""):gmatch("[^\r\n]+") do
    local kind = line:match("^%s*(image/[%w%.%+%-_]+)%s*$")
    if kind and not kind:lower():find("svg", 1, true) then
      if kind:lower() == "image/png" then return kind end
      first = first or kind
    end
  end
  return first
end

local none = "No image on the clipboard"

-- The clipboard's picture as base64 text (no line breaks), its type and its size in bytes,
-- or nil and a message. Bytes travel as text through the tool's own base64, so that
-- a runner that only carries text still hands them over whole. Nothing is sent anywhere.
function M.read_image_base64(sys_backend)
  if M.has_pasteboard(sys_backend) then
    local result = sys_backend:run({ "/usr/bin/osascript", "-l", "JavaScript", "-e", M.image_script },
      { timeout = 15 })
    if not result.ok then return nil, result.stderr ~= "" and result.stderr or "Cannot read the Mac clipboard" end
    local data = result.stdout:gsub("%s+", "")
    if data == "" then return nil, none end
    return data, "image/png", M.base64_size(data)
  end
  local listing, pipeline
  local wayland = (sys_backend:getenv("WAYLAND_DISPLAY") or "") ~= "" and sys_backend:which("wl-paste")
  local x11 = (sys_backend:getenv("DISPLAY") or "") ~= "" and sys_backend:which("xclip")
  if wayland then
    listing = sys_backend:run({ "wl-paste", "--list-types" }, { timeout = 4 })
    pipeline = 'wl-paste --type "$1" | base64 | tr -d "\\n"'
  elseif x11 then
    listing = sys_backend:run({ "xclip", "-selection", "clipboard", "-t", "TARGETS", "-o" }, { timeout = 4 })
    pipeline = 'xclip -selection clipboard -t "$1" -o | base64 | tr -d "\\n"'
  else
    return nil, "No clipboard on this host"
  end
  -- An empty clipboard makes both tools fail, which is the same answer as text only.
  local kind = listing.ok and M.pick_image_type(listing.stdout)
  if not kind then return nil, none end
  local result = sys_backend:run({ "sh", "-c", pipeline, "sh", kind }, { timeout = 15 })
  local data = result.ok and result.stdout:gsub("%s+", "") or ""
  if data == "" then return nil, "Cannot read the image from the clipboard" end
  return data, kind, M.base64_size(data)
end

-- The clipboard's picture as raw bytes and its type, or nil and a message.
function M.read_image(sys_backend)
  local data, kind = M.read_image_base64(sys_backend)
  if not data then return nil, kind end
  local bytes, problem = M.base64_decode(data)
  if not bytes then return nil, problem end
  return bytes, kind
end

return M
