-- Board location, repository identity, transaction recovery and board stamps.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")
local repository = require("repository")
local dir, file, path = require("pl.dir"), require("pl.file"), require("pl.path")

describe("Tasks repository", function()
  local base, cleanup, first, second

  before_each(function()
    base, cleanup = tasks.tmpdir()
    first, second = base .. "/game", base .. "/tools"
    tasks.git("init", "-q", first)
    tasks.git("init", "-q", second)
    tasks.env = { XDG_STATE_HOME = base .. "/state", REX_TASK_REPOSITORY = first }
  end)

  after_each(function()
    tasks.env = {}
    cleanup()
  end)

  describe("board location", function()
    local linked

    before_each(function()
      tasks.git("-C", first, "commit", "--allow-empty", "-qm", "init")
      linked = base .. "/linked tree"
      tasks.git("-C", first, "worktree", "add", "--detach", "-q", linked)
    end)

    it("is the main worktree root from subdirectories and linked worktrees", function()
      for _, stray in ipairs({ linked .. "/.tasks", linked .. "/src/.tasks", first .. "/src/.tasks" }) do
        assert(dir.makepath(stray))
      end
      for _, directory in ipairs({ first, first .. "/src", linked, linked .. "/src" }) do
        assert.are.equal(first, repository.root(directory))
      end
      assert.are.equal(first .. "/.tasks", tasks.board(linked .. "/src"))
    end)

    it("resolves symlinked directories to the physical checkout", function()
      assert(require("posix.unistd").link(linked, base .. "/alias", true))
      assert.are.equal(first, repository.root(base .. "/alias"))
    end)

    it("reports why a directory cannot be resolved", function()
      local ok, err = pcall(repository.root, base .. "/missing")
      assert.is_false(ok)
      assert.matches("Cannot resolve the board for .*/missing: .*No such file", err)
      ok, err = pcall(repository.root, first .. "/.git/HEAD")
      assert.is_false(ok)
      assert.matches("Not a directory", err)
    end)

    it("writes a first board to the main checkout, ignored by git", function()
      local nested = linked .. "/nested"
      assert(dir.makepath(nested))
      tasks.tracker("block:worker", "Worker", nested)({ op = "create", kind = "project", title = "Game" })
      assert.are.equal(1, tasks.tracker(nil, nil, first)({ op = "list", kind = "project" }).count)
      assert.are.equal(0, tasks.tracker(nil, nil, second)({ op = "list", kind = "project" }).count)
      assert.are.equal(base .. "/.tasks", tasks.board(base))
      tasks.git("-C", first, "check-ignore", "-q", ".tasks/1/project.json")
      assert.is_false(path.exists(linked .. "/.tasks"))
    end)
  end)

  it("serves a folder board edited outside Tasks", function()
    local directory = base .. "/plain folder"
    local board = directory .. "/.tasks"
    local task = board .. "/30/41/57"
    tasks.write(board .. "/30/project.json", '{"title":"Planning"}')
    tasks.write(board .. "/30/41/lane.json", '{"title":"Build"}')
    local detail = task .. "/task.json"
    tasks.write(detail, '{"title":"Ship","status":"todo"}')
    local nested = directory .. "/src"
    assert(dir.makepath(nested))
    local run = tasks.tracker("block:worker", "Worker", nested)

    local tree = run({ op = "screen", tab = "tree" })
    local ids = {}
    for i, row in ipairs(tree.items) do ids[i] = row.id end
    assert.are.same({ 30, 41, 57 }, ids)

    tasks.write(detail, '{"title":"Shipped","status":"done"}')
    local updated = run({ op = "screen", tab = "tree", since = tree.revision })
    assert.are.equal("done", updated.items[1].effective_status)
    assert.are.equal("Shipped", updated.items[3].title)

    local body = "Tested **both** paths.\r\n---\n✓"
    local note = run({ op = "create", kind = "comment", parent = 57, description = body })
    local comment = ("%s/comments/%d.md"):format(task, note.id)
    local raw = assert(file.read(comment, true))
    assert.are.equal("---\n", raw:sub(1, 4))
    assert.are.equal(body, raw:sub(-#body))
    assert.are.equal(body, run({ op = "get", id = note.id }).description)
    assert.are.equal(board, tasks.board(nested))

    assert(os.remove(comment))
    assert.is_true(run({ op = "screen", id = note.id }).deleted)
    assert.are.equal("deleted", run({ op = "history", id = note.id, limit = 1 }).items[1].action)
    assert.is_false(path.exists(comment))
    assert.is_true(run({ op = "create", kind = "comment", parent = 57, description = "Ready" }).id > note.id)
  end)

  it("recovers an interrupted publication before the next read", function()
    -- Fail after the real Lua writer durably publishes its transaction journal.
    local fault = [[
      package.path=arg[1].."/?.lua;"..package.path
      local sys=require("tasks_system")
      local atomic=sys.atomic
      function sys.atomic(path,data)
        if path:match("/project%.json$") then error("interrupted") end
        return atomic(path,data)
      end
      require("files").transaction(arg[2],true,function(db)
        require("engine").new(db,"block:worker","Worker",""):run({op="create",kind="project",title="Recovered"})
      end)
    ]]
    local ok, err = pcall(tasks.run, { "lua", "-", tasks.plugin, first .. "/.tasks" }, fault)
    assert.is_false(ok)
    assert.matches("interrupted", err)
    local run = tasks.tracker("block:worker", "Worker", first)
    assert.are.equal("Recovered", run({ op = "get", id = 1 }).title)
    assert.is_false(path.exists(first .. "/.tasks/.pending.json"))
    assert.are.equal(1, run({ op = "list", kind = "project" }).count)
  end)

  it("never skips a change when a long poll carries the board stamp", function()
    local run = tasks.tracker("block:12345678-1234-1234-1234-123456789abc", "Worker", first)
    run({ op = "create", kind = "project", title = "Stamped" })
    local start = run({ op = "revision", since = 0, timeout = 1 })
    assert.matches("^" .. ("%x"):rep(64) .. "$", start.stamp or "")
    local quiet = run({ op = "revision", since = start.revision, timeout = 1, stamp = start.stamp })
    assert.are.equal(start.revision, quiet.revision)
    assert.are.equal(start.stamp, quiet.stamp)
    run({ op = "create", kind = "project", title = "Changed" })
    local moved = run({ op = "revision", since = start.revision, timeout = 1, stamp = start.stamp })
    assert.is_true(moved.revision > start.revision)
    assert.are_not.equal(start.stamp, moved.stamp)
  end)
end)

describe("Tasks repository identity", function()
  local base, cleanup

  before_each(function() base, cleanup = tasks.tmpdir() end)
  after_each(function() cleanup() end)

  it("normalizes every form of one origin to one name", function()
    for _, url in ipairs({ "git@GitHub.com:Org/Repo.git", "ssh://git@github.com:22/Org/Repo",
      "https://user:secret@github.com/Org/Repo/", "https://github.com/Org/Repo.git", "ssh://github.com/Org//Repo.git/" }) do
      assert.are.equal("github.com/Org/Repo", repository.normalize_origin(url))
    end
    assert.are.equal("host/repo", repository.normalize_origin("git@host:~/repo.git"))
    assert.are.equal("file:/srv/git/x", repository.normalize_origin("/srv/git/x.git"))
    assert.are.equal("file:/srv/git/x", repository.normalize_origin("file:///srv/git/x.git/"))
    assert.is_nil(repository.normalize_origin("   "))
  end)

  it("shares a key across clones and worktrees and falls back without an origin", function()
    local main = base .. "/main"
    tasks.git("init", "-q", main)
    tasks.git("-C", main, "commit", "--allow-empty", "-qm", "root")
    tasks.git("-C", main, "remote", "add", "origin", "git@github.com:Org/Game.git")
    local clone = base .. "/elsewhere/game"
    tasks.git("clone", "-q", main, clone)
    tasks.git("-C", clone, "remote", "set-url", "origin", "https://github.com/Org/Game")
    local linked = base .. "/linked"
    tasks.git("-C", main, "worktree", "add", "--detach", "-q", linked)

    local id = repository.identity(main)
    assert.are.equal("github.com/Org/Game", id.origin)
    assert.are.equal(40, #id.root)
    assert.are.equal("git:github.com/Org/Game#" .. id.root, id.key)
    assert.are.equal(id.key, repository.identity(clone).key, "a clone elsewhere shares the board")
    assert.are.equal(id.key, repository.identity(linked).key, "a worktree shares the board")
    tasks.git("-C", clone, "remote", "remove", "origin")
    assert.are.equal("root:" .. id.root, repository.identity(clone).key, "no origin falls back to the root commit")
    assert(dir.makepath(base .. "/plain"))
    assert.matches("^path:", repository.identity(base .. "/plain").key, "no git keeps the path board")
  end)
end)
