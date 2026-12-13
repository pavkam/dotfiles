-- Directory-backed Tasks board. A complete redo journal precedes any publication.
local json = require("json")
local sha256 = require("sha256")
local system = require("system")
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
local hasher
local function batch_digests(strings)
    if #strings < 8 then return nil end
    if hasher == nil then
        hasher = (os.execute("command -v sha256sum >/dev/null 2>&1") == true and {"sha256sum"})
            or (os.execute("command -v shasum >/dev/null 2>&1") == true and {"shasum", "-a", "256"}) or false
    end
    if not hasher then return nil end
    local names, argv = {}, {}
    for _, word in ipairs(hasher) do argv[#argv + 1] = word end
    local ok, out = pcall(function()
        for i, text in ipairs(strings) do
            local name = os.tmpname()
            names[i] = name
            local file = assert(io.open(name, "wb"))
            file:write(text)
            file:close()
            argv[#argv + 1] = name
        end
        return system.run(argv)
    end)
    for _, name in ipairs(names) do os.remove(name) end
    if not ok or not out then return nil end
    local digests, i = {}, 0
    for hex in out:gmatch("(%x+)%s+[^\n]*\n") do
        i = i + 1
        digests[i] = hex
    end
    return i == #strings and digests or nil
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

local prepare_script = [[
set -eu
parent=$1
name=$2
if [ ! -d "$parent" ]; then
    if [ "$3" = read ] && [ ! -e "$parent" ]; then printf M; exit 0; fi
    (umask 077 && mkdir -p "$parent")
fi
cd -P "$parent"
if [ -L "./$name" ]; then echo "Expected a board directory, found a symbolic link" >&2; exit 1; fi
if [ ! -d "./$name" ]; then
    if [ -e "./$name" ]; then echo "Expected a board directory: $1/$name" >&2; exit 1; fi
    if [ "$3" = read ]; then printf M; exit 0; fi
    if (umask 077 && mkdir "./$name") 2>/dev/null; then
        (umask 077; set -C; printf '*\n' > "./$name/.gitignore")
    fi
fi
if [ -L "./$name" ] || [ ! -d "./$name" ]; then echo "Unsafe board path" >&2; exit 1; fi
if [ -L "./$name/.lock" ] || { [ -e "./$name/.lock" ] && [ ! -f "./$name/.lock" ]; }; then
    echo "Unsafe board path: .lock" >&2; exit 1
fi
printf 'D%s/%s' "${PWD%/}" "$name"
]]

local function prepare(path, write)
    if type(path) ~= "string" or path:sub(1, 1) ~= "/" or path:find("%z") then
        fail("Expected an absolute Tasks board path")
    end
    path = path:gsub("/+$", ""):gsub("(/%.tasks)/tasks%.sqlite3$", "%1")
    local parent, name = path:match("^(.*)/([^/]+)$")
    if not name or name == "." or name == ".." then fail("Unsafe board path") end
    local result = assert(system.run({"sh", "-c", prepare_script, "tasks", parent ~= "" and parent or "/",
        name, write and "write" or "read"}))
    if result == "M" then return path, false end
    return result:sub(2), true
end

-- Interpret only board paths. find never follows links, even when a checkout
-- introduces a symlink in place of a whole project or comments directory.
local function classify(name)
    if name == ".board.json" or name == ".pending.json" or name == ".gitignore" or name == "tasks.sqlite3" then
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

local find_script = [[
set -eu
if [ -L "$1" ]; then echo "Unsafe board path" >&2; exit 1; fi
cd -P "$1"
if [ "$PWD" != "$1" ]; then echo "Unsafe board path" >&2; exit 1; fi
exec find -P . -maxdepth 5 \
    \( ! -type d -o -name . -o -name '[1-9]*' -o -name comments -o -name .history -o -prune \) \
    \( -type f -exec printf 'f%s\0' {} + -o -type d -exec printf 'd%s\0' {} + \
       -o -type l -exec printf 'l%s\0' {} + -o -exec printf 's%s\0' {} + \)
]]
local stat_script = [[
set -eu
cd -P "$1"
if [ "$PWD" != "$1" ]; then echo "Unsafe board path" >&2; exit 1; fi
shift
if stat -c %f . >/dev/null 2>&1; then
    exec stat -c 'G%f %i %s %y' "$@"
else
    exec stat -f 'B%p %i %z %.9Fm' "$@"
fi
]]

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

local function snapshot(root, versions)
    local listing = assert(system.run({"sh", "-c", find_script, "tasks", root}))
    local entries, names = {}, {}
    for tag, relative in listing:gmatch("([dfls])%./([^%z]+)%z") do
        local role, depth = classify(relative)
        if role then
            if role == "history" and not relative:match("^%.history/[0-9]+%.json$") then
                fail("Invalid history batch: " .. relative)
            end
            entries[relative] = {role = role, depth = depth, type = node_types[tag]}
            if tag == "f" and (versions == true or (versions and versions[relative])) then
                names[#names + 1] = relative
            end
        end
    end
    -- stat emits metadata only, in argument order. Paths (including the board's
    -- parent) never enter its line protocol. Keep well below either OS's ARG_MAX.
    batches(names, function(chunk)
        local argv = {"sh", "-c", stat_script, "tasks", root}
        for _, name in ipairs(chunk) do argv[#argv + 1] = name end
        local stats = assert(system.run(argv))
        local count = 0
        for line in stats:gmatch("[^\n]+") do
            count = count + 1
            local style, mode = line:match("^([BG])(%x+) ")
            local bits = assert(tonumber(mode, style == "B" and 8 or 16)) & 0xf000
            local entry = assert(entries[chunk[count]])
            entry.stamp = line
            entry.type = ({[0x4000] = "dir", [0x8000] = "file", [0xa000] = "link"})[bits] or "special"
        end
        assert(count == #chunk, "Incomplete Tasks directory scan")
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
    elseif safe(entries, "tasks.sqlite3", "file") then
        fail("Convert the legacy Tasks SQLite board to the directory format before opening it")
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
local prepare_target = [[
set -eu
target=$2
unsafe() { echo "Unsafe board path: $target" >&2; exit 1; }
if [ -L "$1" ]; then unsafe; fi
cd -P "$1"
if [ "$PWD" != "$1" ]; then unsafe; fi
rest=$2
while [ "${rest#*/}" != "$rest" ]; do
    dir=${rest%%/*}
    rest=${rest#*/}
    if [ -L "$dir" ]; then unsafe; fi
    if [ ! -d "$dir" ]; then
        (umask 077; mkdir "$dir")
        sync . 2>/dev/null || sync
    fi
    cd -P "./$dir"
done
if [ -L "$rest" ] || { [ -e "$rest" ] && [ ! -f "$rest" ]; }; then unsafe; fi
]]

local function publish(root, changes)
    for _, name in ipairs(sorted_keys(changes)) do
        assert(system.run({"sh", "-c", prepare_target, "tasks", root, name}))
        system.atomic(root .. "/" .. name, changes[name])
    end
    assert(os.remove(root .. "/.pending.json"))
    assert(system.run({"sh", "-c", 'sync "$1" 2>/dev/null || sync', "tasks", root}))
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
