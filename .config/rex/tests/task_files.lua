-- Run with: lua .config/rex/tests/task_files.lua
local tests = assert(arg[0]:match("^(.*)/"))
package.path = tests .. "/../plugins/tasks/?.lua;" .. package.path
local files, json, sha256, system = require("files"), require("json"), require("sha256"), require("tasks_system")

local function rejects(pattern, fn, ...)
    local ok, err = pcall(fn, ...)
    assert(not ok and tostring(err):match(pattern), "Expected " .. pattern .. ", got " .. tostring(err))
end

assert(sha256.sum("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
assert(sha256.sum("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
assert(sha256.sum(string.rep("a", 1000000)) == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
assert(json.encode(json.array()) == "[]" and json.encode({}) == "{}")
assert(json.encode(json.decode('{"items":[],"a":[null,false,true]}'), true) ==
    '{\n  "a": [\n    null,\n    false,\n    true\n  ],\n  "items": []\n}')
assert(json.decode('"\\ud83d\\ude80"') == "🚀")
assert(json.encode(json.decode('"\\b\\f\\n\\r\\t\\u0001\\u0000\\/\\\\\\""')) == '"\\b\\f\\n\\r\\t\\u0001\\u0000/\\\\\\""')
assert(json.encode(json.decode('[1,-0.0,1e-5,1e15,1e16,1.0000000000000002,9223372036854775808]')) ==
    '[1,-0.0,1e-05,1000000000000000.0,1e+16,1.0000000000000002,9223372036854775808]')
assert(json.decode("9223372036854775807") == math.maxinteger)
assert(json.inline(json.decode('{"z":1,"a":[1,2]}')) == '{"z": 1, "a": [1, 2]}')
for _, invalid in ipairs({'[]!', '01', '1.', '.5', '--1', '1e+', '[1,]', '[,1]', '{"a":}', '{"a":1,}',
    'nul', '"\\x00"', '"\\ud800"', '"\\udc00"', '"\0"', '"\255"', '1e9999'}) do
    rejects(".", json.decode, invalid)
end
local cyclic = {}
cyclic.self = cyclic
rejects("Cycle", json.encode, cyclic)
rejects(".", json.encode, json.array({[2] = "hole"}))

local root = assert(system.run({"mktemp", "-d"})):gsub("\n$", "")
local function write(path, data)
    local f = assert(io.open(path, "wb"))
    assert(f:write(data))
    assert(f:close())
end

local function test_board()
    local path = root .. "/space ' and newline\n/.tasks"
    files.transaction(path, false, function(db)
        assert(not next(db.items) and not next(db.events) and db.revision == 0)
        assert(json.encode(db.state.watches) == "[]")
    end)
    assert(system.run({"test", "!", "-e", root .. "/space ' and newline\n"}))

    local function create(db)
        for id, kind in ipairs({"project", "lane", "task", "comment"}) do
            local row = {}
            for k, v in pairs(files.defaults) do row[k] = v end
            row.id, row.project, row.kind = id, 1, kind
            if id > 1 then row.lane, row.parent = 2, id - 1 end
            if id == 4 then
                row.description = "Checked **both** paths.\r\n---\n✓"
                row["priorité"] = "haute"
                row.extra = json.decode('{"z":1,"a":[null,2]}')
            else
                row.title = "Day " .. id
            end
            if id == 3 then row.status = "backlog" end
            db.items[id] = row
        end
        for _, id in ipairs({9, 256, 255}) do
            db.events[id] = {id = id, item = 1, project = 1, changes = {title = json.array({json.null, "Day 1"})}}
        end
    end
    files.transaction(path, true, create)
    local board, project, note = path .. "/.board.json", path .. "/1/project.json", path .. "/1/2/3/comments/4.md"
    assert(system.read(path .. "/.gitignore") == "*\n")
    assert(system.read(project) == '{\n  "title": "Day 1"\n}\n')
    assert(system.read(note) == '---\nextra: {"z": 1, "a": [null, 2]}\npriorité: "haute"\n---\nChecked **both** paths.\r\n---\n✓')
    local state = json.decode(system.read(board))
    assert(state.fingerprints["1"][1] == sha256.sum(system.read(project)))
    local bucket = json.decode(system.read(path .. "/.history/0.json"))
    assert(bucket[1].id == 9 and bucket[2].id == 255)
    assert(bucket[1].lane == json.null and bucket[1].parent == json.null)
    assert(json.decode(system.read(path .. "/.history/1.json"))[1].id == 256)

    -- A transaction returning normally ingests external edits. Failed callbacks
    -- and failed optimistic checks leave the prior board revision intact.
    local calls = {}
    package.loaded.engine = {new = function(db, block, agent, pane)
        assert(block == "files" and agent == "File edit" and pane == "")
        return {
            archive_file = function(_, id, index)
                calls[#calls + 1] = "archive " .. id
                assert(id == 4 and index[2] == "comment")
                db.items[id] = {id = id, project = 1, lane = 2, parent = 3, kind = "comment", title = "", deleted = 1}
                db.state.removed_files = {[tostring(id)] = db.items[id]}
            end,
            record_file_edit = function(_, row, new)
                calls[#calls + 1] = (new and "create " or "edit ") .. row.id
                row.version = 257
            end,
            refresh = function(_, ids)
                assert(table.concat(ids, ",") == "1,2,3,4,8")
                calls[#calls + 1] = "refresh"
            end,
        }
    end}
    local before = system.read(board)
    files.transaction(path, true, function(db)
        assert(db.items[1].lane == nil and db.items[1].superseded_by == nil)
        assert(db.items[4]["priorité"] == "haute")
        assert(db.events[9].parent == nil and db.events[9].changes.title[1] == json.null)
        assert(db.revision == 256 and db.items[4].description:find("\r\n", 1, true))
    end)
    assert(#calls == 0 and system.read(board) == before)
    rejects("rollback", files.transaction, path, true, function(db)
        db.items[1].title = "Rolled back"
        error("rollback")
    end)
    rejects("File changed during", files.transaction, path, true, function(db)
        db.items[1].title = "Stale edit"
        write(project, '{"title":"External"}')
    end)
    assert(system.read(board) == before and system.read(project) == '{"title":"External"}')
    assert(os.remove(note))
    assert(system.run({"mkdir", path .. "/8"}))
    write(path .. "/8/project.json", '{"title":"Another"}')
    files.transaction(path, false, function(db)
        assert(db.items[1].title == "External" and db.items[4].deleted == 1 and db.items[8].title == "Another")
    end)
    assert(table.concat(calls, ",") == "archive 4,edit 1,create 8,refresh")
    assert(json.decode(system.read(board)).removed_files["4"].superseded_by == json.null)
    files.transaction(path, false, function(db) assert(db.items[4].superseded_by == nil) end)
    assert(#calls == 4)

    local atomic = system.atomic
    system.atomic = function(target, data)
        if target:match("/1/project%.json$") then error("simulated interruption") end
        return atomic(target, data)
    end
    rejects("simulated interruption", files.transaction, path, true, function(db) db.items[1].title = "Recovered" end)
    system.atomic = atomic
    assert(system.read(path .. "/.pending.json"))
    files.transaction(path, false, function(db) assert(db.items[1].title == "Recovered") end)
    assert(not system.read(path .. "/.pending.json") and #calls == 4)

    local pending = path .. "/.pending.json"
    write(pending, json.encode({[".gitignore"] = "changed", ["../escape"] = "bad"}))
    rejects("Invalid file", files.transaction, path, false, function() end)
    assert(system.read(path .. "/.gitignore") == "*\n")
    assert(os.remove(pending))
    assert(system.run({"ln", "-s", root, path .. "/9"}))
    write(pending, json.encode({["9/project.json"] = "bad"}))
    rejects("Unsafe board path", files.transaction, path, false, function() end)
    assert(not system.read(root .. "/project.json"))
    assert(os.remove(pending))
    rejects("Unsafe board path", files.transaction, path, false, function() end)
    assert(os.remove(path .. "/9"))
    assert(system.run({"ln", "-s", root .. "/missing", pending}))
    rejects("Unsafe board path", files.transaction, path, false, function() end)
    assert(os.remove(pending))

    assert(system.run({"ln", "-s", path, root .. "/linked"}))
    rejects("symbolic link", files.transaction, root .. "/linked", false, function() end)
    assert(system.run({"mkdir", path .. "/8/3"}))
    write(path .. "/8/3/lane.json", '{}')
    rejects("Duplicate item ID #3", files.transaction, path, false, function() end)
end

local ok, err = xpcall(test_board, debug.traceback)
assert(system.run({"rm", "-rf", root}))
assert(ok, err)
print("Tasks JSON, SHA-256, snapshots, rollback, and recovery passed")
