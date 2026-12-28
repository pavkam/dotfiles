-- Rows and ranking of the start menu.
-- Run with: busted (from .config/rex)
local items = dofile("plugins/start_menu/items.lua")

local function repo(name, worktrees)
  return { path = "/home/me/dev/" .. name, name = name, folder = "~/dev", branch = "main", worktrees = worktrees or {} }
end

local function data()
  return {
    home = "/home/me", limits = { repos = 12, sessions = 6 },
    repos = { repo("api", { repo("api-fix"), repo("api-next") }), repo("website"), repo("rapid") },
    commands = { { name = "Home (~)", run = "", cwd = "/home/me" }, { name = "htop", run = "htop", cwd = "/home/me" } },
    sessions = {
      { agent = "claude", id = "1", title = "Fix the login page", cwd = "/home/me/dev/website", branch = "main" },
      { agent = "codex", id = "2", title = "Tidy up", cwd = "/home/me/dev/api", branch = "api-next" },
    },
  }
end

local function list(rows, field)
  local result = {}
  for i, row in ipairs(rows) do result[i] = row[field or "name"] end
  return result
end

describe("start menu rows", function()
  it("lists repositories, commands, then sessions", function()
    assert.same({ "api", "website", "rapid", "Home (~)", "htop", "Fix the login page", "Tidy up" },
      list(items.recent(data(), 0)))
  end)

  it("numbers what a digit opens and skips worktrees", function()
    local rows = items.recent(data(), 1)
    assert.same({ "api", "api-fix", "website" }, { rows[1].name, rows[2].name, rows[3].name })
    assert.same({ "1", nil, "2" }, { rows[1].key, rows[2].key, rows[3].key })
    assert.equal(1, rows[2].more)
  end)

  it("stops numbering at 9", function()
    local many = data()
    for i = 1, 9 do many.repos[#many.repos + 1] = repo("extra" .. i) end
    local rows = items.recent(many, 0)
    assert.equal("9", rows[9].key)
    assert.is_nil(rows[10].key)
  end)

  it("keeps to the configured limits", function()
    local few = data()
    few.limits = { repos = 1, sessions = 0 }
    assert.same({ "api", "Home (~)", "htop" }, list(items.recent(few, 0)))
  end)

  it("lists worktrees only where they fit", function()
    -- 3 repositories, 2 commands and 2 sessions with their headings take 12 rows.
    assert.equal(0, items.worktrees_that_fit(data(), 12, false))
    assert.equal(1, items.worktrees_that_fit(data(), 13, false))
    assert.equal(3, items.worktrees_that_fit(data(), 14, false))
    assert.equal(3, items.worktrees_that_fit(data(), 9, true))
  end)
end)

describe("start menu search", function()
  it("ranks a name's start above a match inside it", function()
    assert.same({ "api", "rapid" }, { list(items.search(data(), "api"))[1], list(items.search(data(), "api"))[4] })
  end)

  it("finds worktrees and sessions beyond the limits", function()
    local few = data()
    few.limits = { repos = 1, sessions = 1 }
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
    local rows = items.recent(data(), 1)
    assert.same({ kind = "repo", path = "/home/me/dev/api-fix" }, items.choice(rows[2]))
    assert.same({ kind = "cmd", cwd = "/home/me", run = "htop" }, items.choice(rows[6]))
    assert.same({ kind = "session", agent = "claude", id = "1", cwd = "/home/me/dev/website" }, items.choice(rows[7]))
  end)
end)
