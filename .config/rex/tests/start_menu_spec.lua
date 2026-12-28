-- Rows and ranking of the start menu.
-- Run with: busted (from .config/rex)
local items = dofile("plugins/start_menu/items.lua")

local function repo(name, worktrees)
  return { path = "/home/me/dev/" .. name, name = name, folder = "~/dev", branch = "main", worktrees = worktrees or {} }
end

local function data()
  return {
    home = "/home/me", scanned = true, limits = { repos = { 5, 12 }, sessions = { 3, 6 } },
    repos = { repo("api", { repo("api-fix"), repo("api-next") }), repo("website"), repo("rapid") },
    commands = { { name = "Home (~)", run = "", cwd = "/home/me" }, { name = "htop", run = "htop", cwd = "/home/me" } },
    sessions = {
      { agent = "claude", id = "1", title = "Fix the login page", cwd = "/home/me/dev/website", branch = "main" },
      { agent = "codex", id = "2", title = "Tidy up", cwd = "/home/me/dev/api", branch = "api-next" },
    },
  }
end

local function all(trees) return { repos = 12, sessions = 6, trees = trees or 0 } end

local function list(rows, field)
  local result = {}
  for i, row in ipairs(rows) do result[i] = row[field or "name"] end
  return result
end

describe("start menu rows", function()
  it("lists repositories, commands, then sessions", function()
    assert.same({ "api", "website", "rapid", "Home (~)", "htop", "Fix the login page", "Tidy up" },
      list(items.recent(data(), all())))
  end)

  it("numbers what a digit opens and skips worktrees", function()
    local rows = items.recent(data(), all(1))
    assert.same({ "api", "api-fix", "website" }, { rows[1].name, rows[2].name, rows[3].name })
    assert.same({ "1", nil, "2" }, { rows[1].key, rows[2].key, rows[3].key })
    assert.equal(1, rows[2].more)
  end)

  it("stops numbering at 9", function()
    local many = data()
    for i = 1, 9 do many.repos[#many.repos + 1] = repo("extra" .. i) end
    local rows = items.recent(many, all())
    assert.equal("9", rows[9].key)
    assert.is_nil(rows[10].key)
  end)

  it("numbers nothing before the first scan, when rows still move", function()
    local early = data()
    early.scanned = false
    assert.is_nil(items.recent(early, all())[1].key)
  end)
end)

describe("start menu plan", function()
  local function busy()
    local many = data()
    many.repos = {}
    for i = 1, 14 do many.repos[i] = repo("r" .. i, { repo("w" .. i) }) end
    for i = 3, 8 do many.sessions[i] = { agent = "claude", id = tostring(i), title = "s" .. i, cwd = "/", branch = "" } end
    return many
  end

  it("starts at 5 repositories and 3 sessions in a short pane", function()
    assert.same({ repos = 5, sessions = 3, trees = 0 }, items.plan(busy(), 10))
  end)

  it("adds rows only while every command and session still fits", function()
    -- 5 repositories, 2 commands, 3 sessions, two headings and the gap between them take 15 rows.
    assert.same({ repos = 5, sessions = 3, trees = 0 }, items.plan(busy(), 15))
    assert.same({ repos = 6, sessions = 4, trees = 0 }, items.plan(busy(), 17))
    assert.same({ repos = 12, sessions = 6, trees = 0 }, items.plan(busy(), 30))
    assert.same({ repos = 12, sessions = 6, trees = 3 }, items.plan(busy(), 37))
  end)

  it("gives columns side by side the full height each", function()
    assert.same({ repos = 8, sessions = 6, trees = 0 }, items.plan(busy(), 12, true))
  end)

  it("keeps a number set in the config", function()
    local few = busy()
    few.limits = { repos = { 1, 1 }, sessions = { 0, 0 } }
    local plan = items.plan(few, 50)
    assert.same({ 1, 0 }, { plan.repos, plan.sessions })
    plan.trees = 0
    assert.same({ "r1", "Home (~)", "htop" }, list(items.recent(few, plan)))
  end)
end)

describe("start menu pins", function()
  local function pinned()
    local menu = data()
    menu.commands = { { name = "Home", run = "", cwd = "/home/me", pinned = true }, { name = "htop", run = "htop", cwd = "/home/me" } }
    table.insert(menu.repos, 1, repo(".dotfiles", { repo("fix") }))
    menu.repos[1].pinned = true
    return menu
  end

  it("lists Home and the dotfiles first", function()
    local rows = items.recent(pinned(), all())
    assert.same({ "Home", ".dotfiles", "api", "website", "rapid", "htop" }, { (table.unpack or unpack)(list(rows), 1, 6) })
    assert.same({ "1", "2", "3" }, { rows[1].key, rows[2].key, rows[3].key })
  end)

  it("lists the dotfiles on top of the configured number", function()
    local few = pinned()
    few.limits = { repos = { 1, 1 }, sessions = { 0, 0 } }
    assert.same({ "Home", ".dotfiles", "api", "htop" }, list(items.recent(few, { repos = items.plan(few, 50).repos, sessions = 0, trees = 0 })))
    few.limits.repos = { 0, 0 }
    assert.same({ "Home", ".dotfiles", "htop" }, list(items.recent(few, { repos = items.plan(few, 50).repos, sessions = 0, trees = 0 })))
  end)

  it("keeps one agent for a repository and its worktrees", function()
    local rows = items.recent(pinned(), all(1))
    assert.same({ "/home/me", "/home/me/dev/.dotfiles", "/home/me/dev/.dotfiles" },
      { items.folder(rows[1]), items.folder(rows[2]), items.folder(rows[3]) })
    assert.same({ kind = "repo", path = "/home/me/dev/fix", repo = "/home/me/dev/.dotfiles" }, items.choice(rows[3]))
    assert.is_nil(items.folder(items.search(pinned(), "htop")[1]))
    assert.is_nil(items.folder(items.search(pinned(), "login")[1]))
  end)
end)

describe("start menu search", function()
  it("ranks a name's start above a match inside it", function()
    assert.same({ "api", "rapid" }, { list(items.search(data(), "api"))[1], list(items.search(data(), "api"))[4] })
  end)

  it("finds worktrees and sessions beyond the limits", function()
    local few = data()
    few.limits = { repos = { 1, 1 }, sessions = { 1, 1 } }
    assert.same({ "repo:/home/me/dev/api-next", "session:codex:2" }, list(items.search(few, "apinext"), "id"))
  end)

  it("finds sessions by title and folder", function()
    assert.equal("session:claude:1", items.search(data(), "login")[1].id)
    assert.same({ "website", "Fix the login page" }, list(items.search(data(), "website")))
  end)

  it("puts a typed folder path first", function()
    assert.equal("Home (~)", items.search(data(), "~")[1].name)
  end)

  it("numbers nothing and finds nothing for nonsense", function()
    assert.is_nil(items.search(data(), "api")[1].key)
    assert.same({}, items.search(data(), "zzzz"))
  end)

  it("matches across word starts and not out of order", function()
    assert.is_true(items.fuzzy("sm", "start-menu") > items.fuzzy("sm", "passes them"))
    assert.is_nil(items.fuzzy("ms", "sm"))
  end)
end)

describe("start menu choice", function()
  it("names what the backend opens", function()
    local rows = items.recent(data(), all(1))
    assert.same({ kind = "repo", path = "/home/me/dev/api-fix", repo = "/home/me/dev/api" }, items.choice(rows[2]))
    assert.same({ kind = "cmd", cwd = "/home/me", run = "htop" }, items.choice(rows[6]))
    assert.same({ kind = "session", agent = "claude", id = "1", cwd = "/home/me/dev/website" }, items.choice(rows[7]))
  end)
end)
