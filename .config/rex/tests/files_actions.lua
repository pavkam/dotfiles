-- Files Rex actions: the pane openers accept the empty args table Rex passes,
-- and the agent API lists, describes, copies and moves with JSON-ready tables.
-- Run with rex do (real rex.exec); actions and splits are recorded, not shown.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local checks = 0
local function check(ok, msg) checks = checks + 1 assert(ok, msg) end

local real = rex
local actions, splits, bindings = {}, {}, {}
local scratch = assert(real.exec({ "mktemp", "-d" })).stdout:gsub("%s+$", "")
local cwd, remote_git = scratch
local fake = setmetatable({
  action = function(spec) actions[spec.name] = spec end,
  bind = function(key, name) bindings[key] = name end,
  block = { call = function(_, method, args)
    assert(method == "list_dir")
    if args.prefix then
      assert(args.files and args.block_id == "work")
      if args.path == "/repo" and remote_git then
        return { entries = { { name = ".git", file = remote_git == "file" } } }
      elseif args.path == "/repo/.git" and remote_git == "directory" then
        return { entries = { { name = "HEAD", file = true } } }
      end
      return { entries = { { name = ".gitignore", file = true } } }
    end
    return { status = "ok", path = cwd }
  end },
  session = {
    view = function() return { windows = { { layers = {
      { kind = "tiled", layout = { split = { split_id = "split:tab", direction = "vertical" } },
        blocks = { { block_id = "work" } } },
    } } } } end,
    new_split = function(spec) splits[#splits + 1] = spec return { block_ids = { "files-" .. #splits } } end,
  },
}, { __index = real })
local sidebar = {
  terminal = "com.superlogical.terminal",
  source = function() return { block_id = "work" } end,
  has_status = function() return false end,
}
rex = fake
local host = ui.host
ui.host = setmetatable({ where = function() return { kind = "local", cwd = scratch, id = "local" } end }, { __index = host })
dofile(root .. "/plugins/files/init.lua").setup{ sidebar = sidebar, browser = root .. "/plugins/files/browser.lua",
  ui = ui, log_key = "ctrl+space>g" }

-- Rex passes {} when an action has no arguments.
for _, name in ipairs({ "open_files", "open_files_tree" }) do
  local ok, err = pcall(actions[name].run, { block_id = "work" }, {})
  check(ok, name .. " with empty args: " .. tostring(err))
end
check(#splits == 2, "Each opener splits once")
for _, split in ipairs(splits) do
  check(split.anchor_id == "split:tab" and split.direction == "horizontal" and split.side == "after",
    "Files opens as a full-height right column")
end

-- Rex carries the entire split in one control event, even with multiple argv
-- parts. Leave room for the event envelope, paths and future viewer growth.
actions.open_files.run({ block_id = "work", server = "remote" }, {})
local remote = splits[#splits]
local bytes = #assert(real.json.encode(remote))
check(bytes < 768 * 1024, "Remote Files split needs headroom below Rex's 1 MiB limit, got " .. bytes .. " bytes")

check(bindings["ctrl+space>g"] == "open_git_log")
local function log(server, expected)
  local before = #splits
  local ok, err = pcall(actions.open_git_log.run, { block_id = "work", server = server }, {})
  if expected then
    check(ok and #splits == before + 1, "Open exactly one pane on Git Log")
  else
    check(not ok and err == "Not in a Git working tree" and #splits == before, "Notice only outside Git")
  end
end
log(nil, false)
cwd = "/repo/nested"
log("remote", false)
remote_git = "empty"
log("remote", false)
for _, kind in ipairs({ "file", "directory" }) do
  remote_git = kind
  log("remote", true)
end
cwd = scratch

local function run(name, args)
  local ok, result = pcall(actions[name].run, { block_id = "work" }, args)
  check(ok, name .. ": " .. tostring(result))
  return result
end
assert(real.exec({ "sh", "-c", 'mkdir -p "$1/src" "$1/dst" && printf hello > "$1/src/a.txt" && printf two > "$1/src/b.txt"', "sh", scratch }))
local listed = run("files_list", { path = "src" })
check(listed.count == 2 and listed.entries[1].name == "a.txt" and listed.host == "local", "Relative paths use the pane's directory")
local info = run("files_info", { path = scratch .. "/src/a.txt" })
check(info.kind == "file" and info.size == 5, "Describe one entry")
local copied = run("files_copy", { from = "src/a.txt\nsrc/b.txt", to = "dst" })
check(copied.ok and copied.completed == 2 and copied.results[2].to == scratch .. "/dst/b.txt", "Copy each source")
local again = run("files_copy", { from = "src/a.txt", to = "dst" })
check(not again.ok and again.results[1].error:find("exists"), "Never overwrite")
local moved = run("files_move", { from = "dst/b.txt", to = "src", name = "b2.txt" })
check(moved.ok and moved.results[1].to == scratch .. "/src/b2.txt", "Move under a new name")
check(not pcall(actions.files_copy.run, { block_id = "work" }, { from = "src/a.txt\nsrc/b2.txt", to = "dst", name = "x" }),
  "name needs a single source")
local revealed = run("files_reveal", { path = "src/a.txt" })
check(revealed.location == scratch .. "/src" and revealed.selected == scratch .. "/src/a.txt", "Reveal opens the parent")
local last = splits[#splits].layout.block.options.command
check(type(last) == "table", "Reveal opens a Files pane")
assert(real.exec({ "git", "init", "-q", scratch }).ok)
cwd = scratch .. "/src"
log(nil, true)
local command = splits[#splits].layout.block.options.command
local options = assert(real.json.decode(command[#command]))
check(options.git_log and options.manager and options.path == cwd and options.work_block == "work",
  "Open the Git Log tab within Files and retain the original subdirectory")
real.exec({ "rm", "-rf", scratch })
rex, ui.host = real, host
print("Files actions passed (" .. checks .. " checks)")
