-- Notes for agents: add, list and read notes in the shared Notes store, as
-- plain tables for rex do --json. run(op, stdin) runs the backend's notes
-- module wherever the store lives (this machine or the master host); writes
-- take its lock.
local M = {}

function M.new(run, decode)
  local api = {}

  local function load()
    local result, err = run("list")
    if not result or not result.ok then return nil, err or (result and result.stderr) or "Cannot read Notes" end
    local text = result.stdout or ""
    if not text:find("%S") then return {} end
    local ok, notes = pcall(decode, text)
    if not ok or type(notes) ~= "table" then return nil, "Invalid Notes file" end
    return notes
  end

  local function summary(note)
    local title, body = note.text:match("^([^\n]*)\n?(.*)$")
    return { id = note.id, title = title ~= "" and title or "Unnamed", preview = (body or ""):sub(1, 120),
      created_at = note.created_at, updated_at = note.updated_at }
  end

  -- The first line is the title, as in the Notes pane.
  function api.add(args)
    local body = tostring(args.text or "")
    if not body:find("%S") then return nil, "Pass text=<note body>" end
    local title = tostring(args.title or ""):gsub("[\r\n\t]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    local text = title ~= "" and (title .. "\n" .. body) or body
    local result, err = run("add", text)
    if not result or not result.ok then return nil, err or (result and result.stderr) or "Cannot save the note" end
    local id = (result.stdout or ""):match("%x+")
    return { saved = true, id = id, title = summary({ id = id, text = text }).title }
  end

  -- Newest first. query matches every word, case-insensitively, anywhere.
  function api.list(args)
    local notes, err = load()
    if not notes then return nil, err end
    local words = {}
    for word in tostring(args.query or ""):lower():gmatch("%S+") do words[#words + 1] = word end
    local rows, limit = {}, tonumber(args.limit) or 50
    for _, note in ipairs(notes) do
      local text, ok = note.text:lower(), true
      for _, word in ipairs(words) do if not text:find(word, 1, true) then ok = false break end end
      if ok and #rows < limit then rows[#rows + 1] = summary(note) end
    end
    return { count = #rows, notes = rows }
  end

  function api.read(args)
    local notes, err = load()
    if not notes then return nil, err end
    for _, note in ipairs(notes) do
      if note.id == args.id then
        local row = summary(note)
        row.text = note.text
        return row
      end
    end
    return nil, "No note " .. tostring(args.id)
  end

  return api
end

return M
