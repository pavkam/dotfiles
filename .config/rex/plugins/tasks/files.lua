-- Directory-backed Tasks board. A complete redo journal precedes any publication.
local json = require("json")
local sha256 = require("sha256")
local system = require("tasks_system")
local sha256_tool = require("dot.tools.sha256")
local trim = require("task_values").trim
local files = {}

files.defaults = {
    title = "", description = "", icon = "", color = "", status = "",
    owner_block = "", owner_agent = "", owner_pane_name = "", effective_status = "",
    satisfied = 0, completed = 0, total = 0, deleted = 0, version = 0,
    block_id = "", agent = "", pane_name = "", priority = 0,
}
local auxiliary = {
    "dependencies", "watches", "watchers", "coordinators", "artifacts", "task_scopes",
    "reminders", "reminder_deliveries", "project_read_positions",
}
local structure = {id = true, kind = true, parent = true, project = true, lane = true}
local item_nullable = {parent = true, project = true, lane = true, superseded_by = true}
local event_nullable = {parent = true, project = true, lane = true}
local kinds = {"project", "lane", "task"}
local batch_size = 256

local function fail(message)
    error(message, 0)
end

local function sorted_keys(t)
    local keys = {}
    for k in pairs(t) do keys[#keys + 1] = k end
    table.sort(keys)
    return keys
end

local function object(t)
    if type(t) ~= "table" or getmetatable(t) ~= nil or json.is_array(t) then fail("Expected an object") end
    return t
end

local function id_number(text)
    local id = tonumber(text)
    if math.type(id) ~= "integer" or id < 1 then fail("directory ID must be a positive integer") end
    return id
end

local function merged(defaults, fields, nullable)
    local row = {}
    for k, v in pairs(defaults) do row[k] = v end
    for k, v in pairs(fields) do
        if not (nullable[k] and v == json.null) then row[k] = v end
    end
    return row
end

local function item_fields(fields)
    local row = merged(files.defaults, fields, item_nullable)
    if row.kind == "task" and (row.status == "" or not row.status) then row.status = "backlog" end
    return row
end

local function encode(t)
    return json.encode(t, true) .. "\n"
end

local function document(item)
    local fields = {}
    for k, v in pairs(item) do
        local default = files.defaults[k]
        if not structure[k] and v ~= default and not (v == false and default == 0)
            and not (item_nullable[k] and v == json.null) then
            fields[k] = v
        end
    end
    if item.kind ~= "comment" then return encode(fields) end
    local body = fields.description or ""
    fields.description = nil
    local lines = {"---\n"}
    for _, k in ipairs(sorted_keys(fields)) do
        lines[#lines + 1] = k .. ": " .. json.inline(fields[k]) .. "\n"
    end
    return table.concat(lines) .. "---\n" .. body
end

local function read_comment(text)
    if not utf8.len(text) then fail("Invalid UTF-8 in comment") end
    local _, first = text:find("^%-%-%-\r?\n")
    if not first then fail("Expected YAML front matter") end
    local fields, pos = {}, first + 1
    while pos <= #text do
        local stop = text:find("\n", pos, true) or (#text + 1)
        local line = text:sub(pos, stop - 1):gsub("\r$", "")
        pos = stop + 1
        if line == "---" then
            fields.description = text:sub(pos)
            return fields
        end
        if line:sub(1, 1) ~= "#" and trim(line) ~= "" then
            -- The whole document is valid UTF-8. Preserve non-ASCII field names
            -- such as "priorité" along with the standard tracker metadata.
            local key, literal = line:match("^([a-zA-Z_][a-zA-Z_0-9\128-\255]*):(.*)$")
            if not key then fail("Expected a scalar front matter field") end
            literal = trim(literal)
            local ok, value = pcall(json.decode, literal)
            if not ok then
                value = literal
                if value:sub(1, 1) == "'" and value:sub(-1) == "'" then
                    value = value:sub(2, -2):gsub("''", "'")
                end
            end
            fields[key] = value
        end
    end
    fail("Unterminated comment front matter")
end

local function fingerprint(row, data, digest)
    return json.array({digest or sha256.sum(data), row.kind, row.project or json.null, row.lane or json.null,
        row.parent or json.null, row.title})
end

-- SHA-256 of many strings with one sha256sum (or shasum) process instead of the
-- pure-Lua digest per item, which dominated every board read. Returns nil when
-- neither tool exists, and callers fall back to sha256.sum.
local function batch_digests(strings)
    if #strings < 8 or not sha256_tool.available(system.os) then return nil end
    local names = {}
    local ok, digests = pcall(function()
        for i, text in ipairs(strings) do
            local name = os.tmpname()
            names[i] = name
            local file = assert(io.open(name, "wb"))
            file:write(text)
            file:close()
        end
        return sha256_tool.files(system.os, names)
    end)
    for _, name in ipairs(names) do os.remove(name) end
    if not ok or not digests or #digests ~= #strings then return nil end
    return digests
end

local function same_fingerprint(a, b)
    if not json.is_array(a) or #a ~= #b then return false end
    for i = 1, #b do if a[i] ~= b[i] then return false end end
    return true
end

local function empty(path)
    local db = {path = path, items = {}, events = {}, state = {}, revision = 0}
    for _, key in ipairs(auxiliary) do db.state[key] = json.array() end
    return db
end

-- The board directory for path, created owner-only (with a .gitignore of *)
-- when write is set. Links are never followed into the board, and the
-- returned path is physical. A read before the board exists returns false.
local function prepare(path, write)
    if type(path) ~= "string" or path:sub(1, 1) ~= "/" or path:find("%z") then
        fail("Expected an absolute Tasks board path")
    end
    path = path:gsub("/+$", "")
    local parent, name = path:match("^(.*)/([^/]+)$")
    if not name or name == "." or name == ".." then fail("Unsafe board path") end
    parent = parent ~= "" and parent or "/"
    local above = system.os:stat(parent)
    if not above or above.type ~= "dir" then
        if not write and not above then return path, false end
        assert(system.mkdir(parent, "700"))
    end
    local real = assert(system.realpath(parent))
    local board = (real == "/" and "" or real) .. "/" .. name
    local found = system.lstat(board)
    if found and found.type == "link" then fail("Expected a board directory, found a symbolic link") end
    if not found or found.type ~= "dir" then
        if found then fail("Expected a board directory: " .. parent .. "/" .. name) end
        if not write then return path, false end
        if system.os:mkdir(board, { mode = "700" }) and not found then
            system.os:create_new(board .. "/.gitignore", "*\n", "600")
        end
    end
    found = system.lstat(board)
    if not found or found.type ~= "dir" then fail("Unsafe board path") end
    local lock = system.lstat(board .. "/.lock")
    if lock and lock.type ~= "file" then fail("Unsafe board path: .lock") end
    return board, true
end

-- Interpret only board paths. find never follows links, even when a checkout
-- introduces a symlink in place of a whole project or comments directory.
local function classify(name)
    if name == ".board.json" or name == ".pending.json" or name == ".gitignore" then
        return "file"
    end
    if name == ".history" then return "dir" end
    if name:match("^%.history/[^/]*%.json$") then return "history" end
    local rest = name
    for depth, kind in ipairs(kinds) do
        if rest:match("^[1-9][0-9]*$") then return "item_dir", depth end
        rest = rest:match("^[1-9][0-9]*/(.+)$")
        if not rest then return end
        if rest == kind .. ".json" then return "item" end
        -- The historical journal also accepts these basenames at other depths.
        if rest == "project.json" or rest == "lane.json" or rest == "task.json" then return "unused_record" end
        if rest == "comments" then return "dir" end
        if rest:match("^comments/[1-9][0-9]*%.md$") then return "comment" end
    end
end

local function batches(names, invoke)
    local chunk, bytes = {}, 0
    for _, name in ipairs(names) do
        if #chunk >= 1000 or bytes + #name > 64000 then
            invoke(chunk)
            chunk, bytes = {}, 0
        end
        chunk[#chunk + 1] = name
        bytes = bytes + #name + 1
    end
    if #chunk > 0 then invoke(chunk) end
end

local node_types = {d = "dir", f = "file", l = "link", s = "special"}

-- Every board path under root, to depth 5, never following links. Only item
-- directories ([1-9]...), comments and .history are entered; other
-- directories are listed but not descended. versions: true or a set of names
-- whose stamp (mode, inode, size, mtime to the nanosecond) to record.
local function walk(root, relative, depth, visit)
    local here = relative and root .. "/" .. relative or root
    for _, name in ipairs(assert(system.list(here))) do
        local path = relative and relative .. "/" .. name or name
        local info = system.lstat(root .. "/" .. path)
        if info then
            visit(path, info)
            if info.type == "dir" and depth < 5
                and (name:match("^[1-9]") or name == "comments" or name == ".history") then
                walk(root, path, depth + 1, visit)
            end
        end
    end
end

local function snapshot(root, versions)
    if system.is_link(root) or system.realpath(root) ~= root then fail("Unsafe board path") end
    local entries = {}
    walk(root, nil, 1, function(relative, info)
        local role, depth = classify(relative)
        if role then
            if role == "history" and not relative:match("^%.history/[0-9]+%.json$") then
                fail("Invalid history batch: " .. relative)
            end
            local entry = {role = role, depth = depth, type = info.type}
            if info.type == "file" and (versions == true or (versions and versions[relative])) then
                entry.stamp = ("%x %d %d %d.%09d"):format(info.raw_mode, info.ino, info.size, info.mtime,
                    info.mtime_nsec)
            end
            entries[relative] = entry
        end
    end)
    return entries
end

local function safe(entries, path, expected)
    local prefix = ""
    for component in path:gmatch("[^/]+") do
        prefix = prefix == "" and component or prefix .. "/" .. component
        local node = entries[prefix]
        if node and (node.type == "link" or (prefix ~= path and node.type ~= "dir")
            or (prefix == path and expected and node.type ~= expected)) then
            fail("Unsafe board path: " .. prefix)
        end
    end
    return entries[path]
end

local function read_file(db, entries, path)
    if not safe(entries, path, "file") then fail("Cannot read " .. db.path .. "/" .. path) end
    return assert(system.read(db.path .. "/" .. path), "Cannot read " .. db.path .. "/" .. path)
end

local function load(db, entries)
    local disk = {entries = entries, state = "", documents = {}, fingerprints = {}, paths = {},
        last_event = 0, event_nulls = {}, archived = {}}
    if safe(entries, ".board.json", "file") then
        disk.state = read_file(db, entries, ".board.json")
        for k, v in pairs(object(json.decode(disk.state))) do db.state[k] = v end
    end
    safe(entries, ".history")
    local dirs, comments, history = {}, {}, {}
    for path, node in pairs(entries) do
        if node.role == "item_dir" then
            safe(entries, path)
            if node.type == "dir" then dirs[#dirs + 1] = path end
        elseif node.role == "dir" then
            safe(entries, path)
        elseif node.role == "comment" then
            comments[#comments + 1] = path
        elseif node.role == "history" then
            history[#history + 1] = path
        end
    end
    table.sort(history, function(a, b) return tonumber(a:match("%d+")) < tonumber(b:match("%d+")) end)
    for _, path in ipairs(history) do
        local events = json.decode(read_file(db, entries, path))
        if not json.is_array(events) then fail("Expected a history batch array") end
        for _, event in ipairs(events) do
            object(event)
            local nulls = {}
            for k in pairs(event_nullable) do
                if event[k] == json.null then event[k], nulls[k] = nil, true end
            end
            local id = event.id
            if math.type(id) ~= "integer" or id < 1 then fail("Invalid history event ID") end
            db.events[id], disk.event_nulls[id] = event, nulls
            disk.last_event = math.max(disk.last_event, id)
        end
    end

    local pending_digests = {} -- {key, row, document}, hashed together after loading
    local function read_item(path, id, kind, parent)
        if db.items[id] then fail(("Duplicate item ID #%d at %s/%s"):format(id, db.path, path)) end
        local text = read_file(db, entries, path)
        local ok, data = pcall(kind == "comment" and read_comment or json.decode, text)
        if not ok then fail("Cannot read " .. db.path .. "/" .. path .. ": " .. data) end
        object(data).kind = kind
        local row = item_fields(data)
        row.id, row.kind, row.parent = id, kind, parent and parent.id
        row.project = parent and parent.project or id
        row.lane = kind == "lane" and id or (parent and parent.lane)
        local original = document(row)
        db.items[id], disk.paths[id], disk.documents[id] = row, path, original
        pending_digests[#pending_digests + 1] = {tostring(id), row, original}
        return row
    end

    table.sort(dirs) -- Every parent path is a strict prefix of its descendants.
    local parents = {}
    for _, dir in ipairs(dirs) do
        local parent, name = dir:match("^(.*)/([^/]+)$")
        local kind = kinds[entries[dir].depth]
        parents[dir] = read_item(dir .. "/" .. kind .. ".json", id_number(name or dir), kind, parents[parent])
    end
    table.sort(comments)
    for _, path in ipairs(comments) do
        local dir, name = path:match("^(.*)/comments/(%d+)%.md$")
        read_item(path, id_number(name), "comment", assert(parents[dir]))
    end
    local documents = {}
    for i, pending in ipairs(pending_digests) do documents[i] = pending[3] end
    local digests = batch_digests(documents)
    for i, pending in ipairs(pending_digests) do
        disk.fingerprints[pending[1]] = fingerprint(pending[2], pending[3], digests and digests[i])
    end

    db.revision = math.max(disk.last_event, db.state.event_floor or 0)
    for key, raw in pairs(db.state.removed_files or {}) do
        local id = id_number(key)
        if db.items[id] then
            db.state.removed_files[key] = nil -- A checkout restored this record.
        else
            db.items[id] = item_fields(object(raw))
            disk.archived[key] = raw
        end
    end
    return disk
end

local function edits(db, disk)
    local previous = db.state.fingerprints or {}
    local removed, changed = {}, {}
    for key in pairs(previous) do
        if not disk.fingerprints[key] then removed[#removed + 1] = id_number(key) end
    end
    for key, index in pairs(disk.fingerprints) do
        if not same_fingerprint(previous[key], index) then changed[#changed + 1] = id_number(key) end
    end
    if #changed == 0 and #removed == 0 then return end
    table.sort(removed)
    table.sort(changed)
    return {removed = removed, changed = changed}
end

local function reconcile(db, edits)
    local previous = db.state.fingerprints or {}
    local tracker = require("engine").new(db, "files", "File edit", "")
    for _, id in ipairs(edits.removed) do tracker:archive_file(id, previous[tostring(id)]) end
    for _, id in ipairs(edits.changed) do tracker:record_file_edit(db.items[id], previous[tostring(id)] == nil) end
    tracker:refresh(sorted_keys(db.items))
end

local function item_path(row)
    local path = tostring(row.project)
    if row.lane then path = path .. "/" .. row.lane end
    if row.kind == "task" then path = path .. "/" .. row.id end
    return path
end

local function collect(db, disk)
    local changes, archived = {}, db.state.removed_files or {}
    for id, row in pairs(db.items) do
        local key = tostring(id)
        if archived[key] then
            -- Keep JSON nulls in state, independently of nils in the engine's row.
            local raw = disk.archived[key]
            if raw then
                -- A historical archive can omit fields now supplied as defaults.
                -- Overlay actual changes on the original serialized fields.
                local initial = item_fields(raw)
                for k, v in pairs(row) do
                    if v ~= initial[k] then raw[k] = v end
                end
                for k in pairs(initial) do
                    if row[k] == nil then raw[k] = item_nullable[k] and json.null or nil end
                end
                archived[key] = raw
            else
                local record = {}
                for k, v in pairs(row) do record[k] = v end
                for k in pairs(item_nullable) do if row[k] == nil then record[k] = json.null end end
                archived[key] = record
            end
        else
            local data = document(row)
            if data ~= disk.documents[id] then
                local path
                if row.kind == "comment" then
                    path = item_path(assert(db.items[row.parent])) .. "/comments/" .. id .. ".md"
                else
                    path = item_path(row) .. "/" .. row.kind .. ".json"
                end
                if disk.paths[id] and disk.paths[id] ~= path then fail("Item path changed during request: " .. path) end
                if not disk.paths[id] and disk.entries[path] then fail("File changed during this request: " .. path) end
                changes[path] = data
                disk.fingerprints[key] = fingerprint(row, data)
            end
        end
    end
    db.state.fingerprints = disk.fingerprints
    local batches_to_save = {}
    for id in pairs(db.events) do
        if id > disk.last_event then batches_to_save[id // batch_size] = true end
    end
    for batch in pairs(batches_to_save) do
        local events, start = json.array(), batch * batch_size
        for offset = 0, batch_size - 1 do
            local id = start + offset
            if db.events[id] then
                local row = {}
                for k, v in pairs(db.events[id]) do row[k] = v end
                for k in pairs(disk.event_nulls[id] or event_nullable) do
                    if row[k] == nil then row[k] = json.null end
                end
                events[#events + 1] = row
            end
        end
        changes[".history/" .. batch .. ".json"] = encode(events)
    end
    local state = encode(db.state)
    if state ~= disk.state then changes[".board.json"] = state end
    return changes
end

local function journal_file(name)
    if name == ".board.json" or name == ".gitignore" or name:match("^%.history/[0-9]+%.json$") then return true end
    local role = classify(name)
    return role == "item" or role == "unused_record" or role == "comment"
end

local function validate(entries, changes, old)
    for name, data in pairs(object(changes)) do
        if not journal_file(name) or type(data) ~= "string" then fail("Invalid file in Tasks transaction") end
        local current = safe(entries, name, "file")
        local original = old and old[name]
        if old and (current and current.stamp) ~= (original and original.stamp) then
            fail("File changed during this request. Retry after reading " .. name)
        end
    end
end

-- A checkout need not honor the board lock. Recheck physical components at
-- the point of publication, including when replaying an interrupted journal.
local function prepare_target(root, name)
    local function unsafe() fail("Unsafe board path: " .. name) end
    if system.is_link(root) or system.realpath(root) ~= root then unsafe() end
    local dir, parts = root, {}
    for part in name:gmatch("[^/]+") do parts[#parts + 1] = part end
    for i = 1, #parts - 1 do
        local next_dir = dir .. "/" .. parts[i]
        local found = system.lstat(next_dir)
        if found and found.type == "link" then unsafe() end
        if not found or found.type ~= "dir" then
            assert(system.os:mkdir(next_dir, { mode = "700" }))
            system.fsync(dir)
        end
        dir = next_dir
    end
    local target = system.lstat(dir .. "/" .. parts[#parts])
    if target and target.type ~= "file" then unsafe() end
end

local function publish(root, changes)
    for _, name in ipairs(sorted_keys(changes)) do
        prepare_target(root, name)
        system.atomic(root .. "/" .. name, changes[name])
    end
    assert(os.remove(root .. "/.pending.json"))
    assert(system.fsync(root))
end

function files.transaction(boardpath, write, fn)
    local path, exists = prepare(boardpath, write)
    local db = empty(path)
    if not exists then return fn(db) end
    return system.lock(path .. "/.lock", function()
        local entries = snapshot(path, write)
        if safe(entries, ".pending.json", "file") then
            local changes = json.decode(read_file(db, entries, ".pending.json"))
            validate(entries, changes)
            publish(path, changes)
            entries = snapshot(path, write)
        end
        local disk = load(db, entries)
        local edited = edits(db, disk)
        -- Unchanged reads need only names, types, and document bytes. When a
        -- read discovers an edit it becomes a writer: take a fresh, versioned
        -- snapshot before reconciliation, just as for an explicit mutation.
        if edited and not write then
            db = empty(path)
            disk = load(db, snapshot(path, true))
            edited = edits(db, disk)
        end
        if edited then reconcile(db, edited) end
        local result = fn(db)
        if write or edited then
            local changes = collect(db, disk)
            if next(changes) then
                local current = snapshot(path, changes)
                if safe(current, ".pending.json", "file") then fail("Unexpected pending Tasks transaction") end
                validate(current, changes, disk.entries)
                system.atomic(path .. "/.pending.json", encode(changes))
                publish(path, changes)
            end
        end
        return result
    end)
end

return files
