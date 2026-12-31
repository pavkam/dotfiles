-- A local board can wait 12 seconds for the lock before it even starts
-- reading the snapshot. Allow time for both, including after a long poll.
local store = {}

function store.options(input, remote, wait)
  return { stdin = input, timeout = (remote and 24 or 20) + (wait or 0) }
end

local function busy(result, err)
  local text = err and err:find("%S") and err or (result and result.stderr) or ""
  return not (result and result.ok) and text:find("Could not acquire Tasks lock:", 1, true)
end

-- One more attempt for an interactive read that never got the board lock.
-- Background polls already retry. Writes must never be replayed.
function store.read(view, argv, options, done, foreground)
  if not foreground then return view:read_async(argv, options, done, false) end
  return view:read_async(argv, options, function(result, err)
    if not busy(result, err) then return done(result, err) end
    local notice = view:notify("Task board busy · Retrying", "warning")
    return view:read_async(argv, options, function(reply, problem)
      if view.notice == notice then view:notify(nil) end
      return done(reply, problem)
    end, true)
  end, true)
end

-- The same for a query, whose exec suspends until the reply is there.
function store.fetch(exec, argv, options, view)
  local result, err = exec(argv, options)
  if not busy(result, err) then return result, err end
  local notice = view:notify("Task board busy · Retrying", "warning")
  result, err = exec(argv, options)
  if view.notice == notice then view:notify(nil) end
  return result, err
end

-- A connection that can work again without anybody's help. A key or a name that
-- was rejected can't, also when ssh says that it closed the connection.
local rejected = { "Permission denied", "Too many authentication failures", "Host key verification failed" }
local passing = { "timed out", "Connection refused", "Connection reset", "Connection closed by", "banner exchange",
  "No route to host", "Network is unreachable", "Temporary failure in name resolution",
  -- What the board adds when another computer is away or went quiet.
  "Nothing was changed.", "Check the board before you repeat a change." }
local function has(text, words)
  for _, word in ipairs(words) do if text:find(word, 1, true) then return true end end
  return false
end

-- All that a failed command said. The backend may explain itself on stdout.
local function said(result, err)
  local stdout = result and result.stdout
  return table.concat({ err or "", result and result.stderr or "", type(stdout) == "string" and stdout or "" }, "\n")
end

-- The second result identifies failures that can pass, which are tried again.
function store.problem(result, err)
  if result and result.timed_out then return "Task board took too long. Refresh before retrying.", true end
  if busy(result, err) then return "Task board is busy", true end
  local all = said(result, err)
  local passes = has(all, passing) and not has(all, rejected)
  local text = err and err:find("%S") and err or result and result.stderr
  return text and text:find("%S") and text or nil, passes
end

-- An ID that no other request has, or nil. There is no weaker source to use.
function store.request_id()
  local source = io.open("/dev/urandom", "rb")
  local bytes = source and source:read(16)
  if source then source:close() end
  return bytes and #bytes == 16 and (bytes:gsub(".", function(byte) return ("%02x"):format(byte:byte()) end)) or nil
end

-- Whether a board may have taken a write that failed. Only a board that
-- refused it, was busy or was never reached has surely changed nothing.
local unsure = { "Check the board before", "Check it before you repeat a change", "Invalid Tasks reply",
  "Incomplete Tasks reply", "Invalid reply from the board", "Incomplete reply from the board",
  "The reply is too large for mesh", "Could not run the board request" }
local broken = { "connection", "broken pipe", "timed out", "traceback (most recent" }
-- reply is the decoded answer, if there was one.
function store.unconfirmed(result, err, reply)
  if busy(result, err) then return false end
  if not result or result.timed_out then return true end
  -- A command that was killed may have written first, whatever it said.
  if result.code and result.code < 0 then return true end
  local text = said(result, err)
  if has(text, unsure) then return true end
  -- This link can also break after the request went out, whatever the text
  -- says. ssh names itself when it never got a connection.
  local link = text:match("is unreachable; nothing was changed%.(.*)")
  if link then return not (link:find("ssh: ", 1, true) or has(link, rejected)) end
  if result.ok then return not (type(reply) == "table" and reply.error) end
  if text:find("Nothing was changed.", 1, true) then return false end
  -- A link or a program that broke off says nothing about the write, whatever
  -- words it used. A connection that never came about surely wrote nothing.
  if has(text:lower(), broken) then return not (text:find("ssh: ", 1, true) or has(text, rejected)) end
  return not text:find("%S")
end

return store
