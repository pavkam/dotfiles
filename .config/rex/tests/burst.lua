-- Capture a pane's distinct screens with exact timings, for screens.py --burst.
-- Args: block, out (JSON lines path), data (bytes to type after the first
-- capture), frames (distinct frames to keep), seconds (time limit).
local args = rex.args
local terminal = "com.superlogical.terminal"
local function capture(format)
  local reply = rex.block.call(terminal, "format", { block_id = args.block, format = format, extra_palette = format == "html" })
  local content = reply and reply.content
  if not content and reply and reply.blob then
    local blob = rex.block.call(terminal, "blob_read", { block_id = args.block, blob = reply.blob })
    content = blob and blob.content
  end
  return content or ""
end

local frames, limit = {}, tonumber(args.frames) or 30
local deadline = os.clock() + (tonumber(args.seconds) or 2)
local start, last, sent = os.clock(), nil, false
while #frames < limit and os.clock() < deadline do
  local html = capture("html")
  local now = os.clock()
  if html ~= last then
    frames[#frames + 1] = { ms = math.floor((now - start) * 1000 + 0.5), text = capture("text"), html = html }
    last = html
  end
  if not sent then
    sent = true
    if args.data and args.data ~= "" then rex.block.call(terminal, "write", { block_id = args.block, data = args.data }) end
    start = os.clock()
    frames[1].ms = 0
  end
  rex.sleep(0.004)
end
local file = assert(io.open(args.out, "w"))
for _, frame in ipairs(frames) do file:write(rex.json.encode(frame), "\n") end
file:close()
print(#frames)
