-- Host-side CLI data and read-only views for Files.
local M = {}
local styles = {
  success = "success", passed = "success", open = "success", opened = "success", merged = "special",
  failed = "danger", failure = "danger", ["timed out"] = "danger", ["action required"] = "danger",
  running = "accent", ["in progress"] = "accent", pending = "warning", queued = "warning", manual = "warning",
}
local function style(state) return styles[state] or "muted" end

-- Only the explicit reference to this workflow moves into the breadcrumb.
-- Bare issue numbers, release versions and other workflows remain in the title.
-- dot: the separator that provider titles carry, as text.
local function workflow_title(text, id, dot)
  if not id then return text end
  local first, last = text:lower():find("%f[%w_]workflow%s+#" .. id .. "%f[^%w_]")
  if not first or text:sub(last + 1):match("^%.%d") then return text end
  local before, after = text:sub(1, first - 1), text:sub(last + 1)
  local pair = before:sub(-1) .. after:sub(1, 1)
  if pair == "()" or pair == "[]" then before, after = before:sub(1, -2), after:sub(2) end
  before, after = before:gsub("%s+$", ""), after:gsub("^%s+", "")
  if before == "" then return (after:gsub("^[:|,%-]%s*", ""):gsub("^" .. dot .. "%s*", ""):gsub("^—%s*", "")) end
  if after == "" then return (before:gsub("%s*[:|,%-]$", ""):gsub("%s*" .. dot .. "$", ""):gsub("%s*—$", "")) end
  return before .. (after:match("^[:.,]") and "" or " ") .. after
end

-- target: where the Files backend runs (dot.backend), this machine by default.
-- place: the SSH destination of the repository, nil on this machine.
-- owner_of(): the page that shows the project. Its queries and reads end with it.
function M.new(ui, rex, target, place, owner_of)
  target = type(target) == "table" and target or { exec = rex.exec }
  local backend = require("dot.backend")
  local host = { paged = 0 }
  local branch_glyph = ui.glyph("branch", "unicode")
  local G = ui.glyphs
  local status_names = { opened = "Open", merged = branch_glyph .. " Merged" } -- registry glyph; ⑂ lacks font coverage
  local status_marks = { success = { G.check, "Passed" }, passed = { G.check, "Passed" }, failed = { G.cross, "Failed" },
    failure = { G.cross, "Failed" }, running = { G.play, "Running" }, ["in progress"] = { G.play, "Running" },
    draft = { G.diamond, "Draft" } }
  local function state_name(state)
    local mark = status_marks[state]
    return mark and mark[1] + mark[2] or status_names[state] or state:gsub("^%l", string.upper)
  end

  -- A provider request as a function(exec), so the SSH check and an upload before
  -- it never hold up a frame either.
  local function request(timeout, mode, ...)
    local args = { "hosted", mode }
    for _, value in ipairs({...}) do args[#args + 1] = tostring(value) end
    return backend.request(target, "files", args, { timeout = timeout })
  end

  local function decode(result)
    if result and result.ok then
      local ok, data = pcall(rex.json.decode, result.stdout)
      if ok and type(data) == "table" then return data end
    end
    return { error = "Provider request failed. Press " .. (G.key_ctrl + "R to retry.") }
  end

  function host:detect(root, branch, exec)
    local project = decode(request(5, "detect", root, branch)(exec or rex.exec))
    if project.error then return nil, project.error end
    if not project.provider then return false end
    self.project, self.head = project, branch
    return project
  end

  -- After these only the user asks again. Each try counts against their account.
  local function limited(err) return err:find("^Rate limited") ~= nil end
  local function refused(err) return limited(err) or err:find("authentication", 1, true) ~= nil end

  local function heed(data)
    if data.error and refused(data.error) then host.refused = data.error end
  end

  -- One failed section keeps the rows of its last good answer beside the reason.
  local function keep_sections(data, old)
    local failed, total, reason = 0, 0, nil
    for name, section in pairs(data) do
      if type(section) == "table" and section.items then
        total = total + 1
        local err, known = section.error, old and old[name]
        if err then
          failed = failed + 1
          if limited(err) or refused(err) and not reason then reason = err end
          if #section.items == 0 and known and known.items and #known.items > 0 then
            data[name] = { items = known.items, next_cursor = known.next_cursor, error = err }
          end
        end
      end
    end
    -- Without access to one section the others are still worth asking for.
    if reason and (limited(reason) or failed == total) then host.refused = reason end
    return data
  end

  -- An answer of the provider as a query. Its readers share the rows, so a view
  -- that adds to them takes its own copy.
  local function provider_query(mode, ...)
    local project, args = host.project, { n = select("#", ...), ... }
    local key = { "files", "hosted", place or false, project.provider, project.host, project.path,
      project.remote or false, mode }
    for i = 1, args.n do key[#key + 1] = tostring(args[i]) end
    local read = request(24, mode, assert(rex.json.encode(project)), ...)
    local def = { key = key, stale = 60, retry = 0 }
    -- asked: the user wants this very answer, so a refusal of another one does not count.
    function def.fetch(exec, context)
      if host.refused and not def.asked then return nil, host.refused end
      local data = decode(read(exec))
      -- Loading further pages counts as a change, so that this answer replaces
      -- a longer list even when the first page is the same.
      data.paged = host.paged
      if not data.error then return keep_sections(data, context.data) end
      heed(data)
      return nil, data.error
    end
    return def
  end

  local function own(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for key, item in pairs(value) do out[key] = own(item) end
    return out
  end

  -- take(data, error) gets a copy of its own. After a failure data is the last
  -- good answer, or nil when there was none.
  local function observe(owner, name, mode, take, ...)
    owner:observe(name, provider_query(mode, ...), function(data, result) take(data and own(data), result.error) end)
  end

  -- A further page that the user asked for. Another press waits for its answer.
  -- After that nobody observes it, so Ctrl+R reads only the first page again.
  local function read_page(owner, mode, apply, ...)
    local name = "files.page " .. mode .. "/" .. tostring((...) or "")
    if ui.observed(owner, name) then return end
    local def = provider_query(mode, ...)
    def.asked, def.keep = true, 0
    host.paged = host.paged + 1
    owner:observe(name, def, function(data, result)
      owner:unobserve(name)
      apply(data and own(data) or { error = result.error })
    end)
  end

  -- Ctrl+R asks again, whatever the last answer was.
  function host:retry() self.refused = nil end

  -- True until the first answer.
  function host.loading(_, name)
    local owner = owner_of and owner_of()
    local result = owner and ui.observed(owner, name or "files.activity")
    return result ~= nil and result.status == "loading"
  end

  function host.cancel()
    local owner = owner_of and owner_of()
    if not owner then return end
    owner:unobserve("files.activity")
    owner:unobserve("files.related")
    local pages = {}
    for name in pairs(owner.observers or {}) do
      if name:find("^files%.page ") then pages[#pages + 1] = name end
    end
    for _, name in ipairs(pages) do owner:unobserve(name) end
  end

  function host:set_activity(data)
    self.data = data
    self.runs_by_sha = {}
    local seen = {}
    for _, run in ipairs((data.runs or {}).items or {}) do
      if run.sha and run.workflow then
        local key = run.sha .. ":" .. run.workflow
        if not seen[key] then
          local runs = self.runs_by_sha[run.sha] or {}
          runs[#runs + 1] = run
          self.runs_by_sha[run.sha], seen[key] = runs, true
        end
      end
    end
    for _, row in ipairs((data.reviews or {}).items or {}) do
      row.checks = {}
      for _, run in ipairs(self:runs_at(row.sha)) do
        row.checks[#row.checks + 1] = { title = run.title, state = run.state }
      end
    end
  end

  -- view: the list on screen. Without one the rows only mark commits, so one
  -- answer is enough and Ctrl+R in another tab leaves the provider alone.
  function host:activity(view)
    self.view = view or self.view
    if not self.project then return end
    local def = provider_query("activity")
    def.enabled = view ~= nil or not self.data
    owner_of():observe("files.activity", def, function(data, result)
      self.failed = result.error
      if data then self:set_activity(own(data)) end
      if self.view then self.view:update() end
      if data and not view then self:activity() end
    end)
  end

  function host:tag(item)
    if item.kind == "review" then
      return (self.project.provider == "GitHub" and "PR #" or "MR !") .. item.number
    elseif item.kind == "revision" then return "Commit " .. item.number:sub(1, 8)
    elseif item.kind == "issue" then return "#" .. item.number
    elseif item.kind == "run" then return (self.project.provider == "GitHub" and "Run #" or "Pipeline #") .. (item.sequence or item.number)
    elseif item.kind == "group" then return item.title end
    return "Job"
  end

  function host:status(state)
    state = (state or ""):lower():gsub("_", " ")
    return { state_name(state), style(state) }
  end

  function host:runs_at(sha)
    return self.runs_by_sha and self.runs_by_sha[sha] or {}
  end

  function host:issue_refs(message)
    local seen, refs = {}, {}
    for prefix, number in (" " .. (message or "")):gmatch("(.)#(%d+)") do
      if not prefix:match("[%w_/%-]") and not seen[number] then
        refs[#refs + 1], seen[number] = number, true
      end
    end
    return refs, seen
  end

  function host.commit(_, sha, seed, apply, refs, owner)
    observe(owner or owner_of(), "files.related", "commit", function(data, err)
      data = data or { error = err }
      local result, errors = {}, {}
      local kinds = { reviews = "review", issues = "issue", runs = "run" }
      for _, part in ipairs({ "reviews", "issues", "runs" }) do
        local group = data[part]
        local failed = not group and (data.error or "Unavailable") or group and group.error or err
        if failed then errors[#errors + 1] = part .. ": " .. failed end
        if not group or group.error and #group.items == 0 then
          for _, row in ipairs(seed) do
            if row.kind == kinds[part] then result[#result + 1] = row end
          end
        else
          for _, row in ipairs(group.items) do result[#result + 1] = row end
        end
      end
      apply({ items = result, error = #errors > 0 and table.concat(errors, " " .. G.sep:pad()) or nil })
    end, sha, refs or "")
  end

  -- CI follows the exact revision. Open reviews can also follow the tracked source branch.
  function host:related(sha, branch, subject)
    local data = self.data or {}
    local result = {}
    for _, item in ipairs((data.reviews or {}).items or {}) do
      local open = item.state == "open" or item.state == "opened" or item.state == "draft"
      if (sha and (item.sha == sha or item.merged_sha == sha or item.squash_sha == sha))
        or (branch and open and item.same_repo and item.branch == branch) then
        result[#result + 1] = item
      end
    end
    if subject then
      local _, refs = self:issue_refs(subject)
      for _, item in ipairs((data.issues or {}).items or {}) do
        if refs[tostring(item.number)] then result[#result + 1] = item end
      end
    end
    for _, item in ipairs(self:runs_at(sha)) do result[#result + 1] = item end
    return result
  end

  function host:badges(sha, branch, subject)
    local spans, counts = {}, {}
    for _, item in ipairs(self:related(sha, branch, subject)) do
      if item.kind == "run" then
        if counts[item.state] then
          counts[item.state].count = counts[item.state].count + 1
        else
          local badge = { "", style(item.state), count = 1 }
          counts[item.state] = badge
          spans[#spans + 1] = badge
        end
      else
        spans[#spans + 1] = { self:tag(item) .. " " .. state_name(item.state) .. "  ", style(item.state) }
      end
    end
    for state, badge in pairs(counts) do
      badge[1] = "CI " .. state_name(state) .. (badge.count > 1 and " " .. G.cross .. badge.count or "") .. "  "
    end
    -- Name the host once at the head of the row, as the hosted tab does.
    if #spans > 0 and self.project and not (rex.args and rex.args.icons == false) then
      table.insert(spans, 1, { ui.glyph(self.project.provider == "GitHub" and "github" or "gitlab") .. " ", "muted" })
    end
    return spans
  end

  local function search(item)
    local kind = item.kind == "run" and (host.project.provider == "GitHub" and "workflow run" or "pipeline") or item.kind
    return table.concat({ kind, host:tag(item), item.title, item.display_title or "", item.state, state_name(item.state),
      item.branch or "", item.target or "", item.stage or "", item.sequence and "#" .. item.sequence or "",
      "#" .. item.number, item.sha or "" }, " ")
  end
  local function ref_name(ref)
    return (ref or ""):gsub("^refs/merge%-requests/(%d+)/[%a]+$", "MR !%1")
  end
  local function activity_meta(item)
    local info = item.stage or ref_name(item.branch)
    if item.kind == "run" and info == item.title then info = "" end
    if item.target then info = info .. " " .. G.arrow_right + item.target end
    if item.kind == "run" then info = (info ~= "" and info .. "  " or "") .. item.sha:sub(1, 8) end
    local meta = { host:status(item.state) }
    if info ~= "" then meta[#meta + 1] = { "  " .. info, "muted" } end
    if item.kind == "review" then
      for _, run in ipairs(item.checks or host:runs_at(item.sha)) do
        meta[#meta + 1] = { "  CI " .. state_name(run.state), style(run.state) }
      end
    end
    if item.allowed then meta[#meta + 1] = { "  " .. G.sep .. "  allowed to fail", "muted" } end
    if item.duration then meta[#meta + 1] = { "  " .. G.sep .. "  " .. item.duration, "muted" } end
    if item.updated and item.updated ~= "" then meta[#meta + 1] = { "  " .. G.sep .. "  " .. ui.timestamp(item.updated), "muted" } end
    return meta
  end
  local function render(item)
    local tag = item.kind == "run" and "#" .. item.sequence or host:tag(item)
    local title = { { item.title, "title" } }
    if item.kind ~= "job" then table.insert(title, 1, { tag .. "  ", "accent" }) end
    return { title, activity_meta(item) }
  end

  local function project_scope()
    local project = host.project or {}
    return { project.provider or "", project.host or "", project.path or "" }
  end

  local function source_search(section, open, prepare_rows)
    local gh = host.project.provider == "GitHub"
    local names = { reviews = gh and "Pull requests" or "Merge requests", issues = "Issues",
      runs = gh and "Workflow runs" or "Pipelines", activity = "All activity" }
    return {
      title = host.project.provider + G.sep + names[section],
      more_label = "More matches",
      open_label = function(row) return row.kind == "run" and "Open run" or "Details " .. G.arrow_down end,
      placeholder = "Search",
      open = open, copy = function(row) return row.url end,
      scope = project_scope,
      fetch = function(exec, query, cursor)
        local project = assert(rex.json.encode(host.project))
        local visited, after = {}, cursor
        while true do
          if after then visited[after] = true end
          local found, err = ui.search_json(exec, request(24, "search", project, section, query, after), nil, rex)
          if not found and after ~= cursor then return { items = {}, problem = err, next = after } end
          local page = found or { problem = err }
          if page.next and visited[page.next] and not page.problem then page.next = nil end
          local nonempty = page.items and #page.items > 0
          if prepare_rows then page.items = prepare_rows(page.items, query, after == nil) end
          -- Skip pages hidden by the review controls. An empty run
          -- search page keeps its continuation for an explicit Load more.
          local hidden = nonempty and #page.items == 0 and page.next and not page.problem
          if not hidden then
            if page.items then return page end
            return nil, page.problem
          end
          after = page.next
        end
      end,
    }
  end

  function host:overview(open)
    local gh = self.project.provider == "GitHub"
    local specs = {
      { "reviews", gh and "Pull requests" or "Merge requests", branch_glyph, "special", gh and "/pulls" or "/-/merge_requests" },
      { "issues", "Open issues", tostring(G.bullseye), "success", gh and "/issues" or "/-/issues" },
      { "runs", gh and "Workflow runs" or "Pipelines", tostring(G.play), "accent", gh and "/actions" or "/-/pipelines" },
    }
    local show = { merged = true, closed = true }
    local function visible_rows(rows)
      if show.merged and show.closed then return rows end
      local visible = {}
      for _, row in ipairs(rows) do
        if row.kind ~= "review" or show[row.state] ~= false then visible[#visible + 1] = row end
      end
      return visible
    end
    local function summary(row)
      local spans = row.cached and { { "Cached" + G.sep + "", "muted" } } or {}
      if row.kind ~= "job" then
        local tag = row.kind == "run" and "#" .. row.sequence or host:tag(row)
        spans[#spans + 1] = { tag .. "  ", "accent" }
      end
      if row.kind ~= "issue" then
        spans[#spans + 1] = host:status(row.state)
        spans[#spans + 1] = "  "
      end
      if ui.compact() then
        spans[#spans + 1] = { row.title, "title" }
        return spans
      end
      for _, run in ipairs(row.checks or {}) do
        spans[#spans + 1] = { "CI " .. state_name(run.state) .. "  ", style(run.state) }
      end
      spans[#spans + 1] = { row.title, "title" }
      if row.allowed then spans[#spans + 1] = { "  " .. G.sep .. "  allowed to fail", "warning" } end
      local ref = row.stage or ref_name(row.branch)
      if row.target then ref = ref .. " " .. G.arrow_right + row.target end
      if ref ~= "" and ref ~= row.title then spans[#spans + 1] = { "  " .. ref, "muted" } end
      if row.kind == "run" then spans[#spans + 1] = { "  " .. row.sha:sub(1, 8), "muted" } end
      if row.duration then spans[#spans + 1] = { "  " .. row.duration, "muted" } end
      return spans
    end
    local function notice_node(parent, message, error)
      return { id = parent .. ":notice", kind = "notice", title = message, style = error and "warning" or "muted" }
    end
    local function load_more(view, node, visited)
      local section = host.data[node.parent_id]
      if not section or not section.next_cursor then return end
      visited = visited or {}
      visited[section.next_cursor] = true
      read_page(owner_of(), "page", function(more)
        -- A refresh starts again from the first page.
        if host.data[node.parent_id] ~= section then return end
        section.page_error = more.error
        local first
        if not more.error then
          local seen = {}
          for _, row in ipairs(section.items) do seen[row.id] = true end
          for _, row in ipairs(more.items) do
            if not seen[row.id] then
              section.items[#section.items + 1] = row
              seen[row.id] = true
              if node.parent_id ~= "reviews" or show[row.state] ~= false then first = first or row.id end
            end
          end
          section.next_cursor = more.next_cursor
          if visited[section.next_cursor] then section.next_cursor = nil end
          if node.parent_id ~= "issues" then host:set_activity(host.data) end
        end
        local selected = view:current()
        view:update()
        if selected and selected.id == node.id then
          if first then view:select_id(first)
          elseif node.parent_id == "reviews" and section.next_cursor and not more.error then
            load_more(view, node, visited)
          elseif not section.next_cursor then
            local rows = node.parent_id == "reviews" and visible_rows(section.items) or section.items
            local last = rows[#rows]
            view:select_id(last and last.id or node.parent_id)
          end
        end
      end, node.parent_id, section.next_cursor)
    end
    local view = ui.tree{
      empty = "", search_branches = true,
      search_text = function(node)
        if node.kind == "group" then return node.label end
        if node.kind == "notice" or node.more then return "" end
        return search(node)
      end,
      render_branch = function(node)
        return { { node.icon .. " ", node.color }, { node.label, "title" },
          { "  " .. (node.error and (node.known and node.count + G.sep + "Not up to date" or "Unavailable") or node.count),
            node.error and "warning" or "muted" } }
      end,
      render = function(node)
        if node.more then return ui.load_more_row(nil, node.error) end
        if node.kind == "notice" then return { { { node.title, node.style } } } end
        return { summary(node) }
      end,
      on_open = function(tree, node)
        if node.more then load_more(tree, node)
        elseif node.kind ~= "notice" then open(node) end
      end,
    }
    function view.source_search()
      return source_search("activity", open, function(rows, query, first)
        if not first then return rows and visible_rows(rows) end
        local items, seen = {}, {}
        local function add(matches, cached)
          for _, row in ipairs(visible_rows(matches)) do
            if not seen[row.id] then
              local match = row
              if cached then
                match = { cached = true }
                for k, v in pairs(row) do match[k] = v end
              end
              items[#items + 1], seen[row.id] = match, true
            end
          end
        end
        add(rows or {})
        for _, spec in ipairs(specs) do
          local group = host.data and host.data[spec[1]]
          if group then add(ui.match_items(group.items, query, search), true) end
        end
        if rows or #items > 0 then return items end
      end)
    end
    function view:show_review_state(state, enabled)
      local selected = self:current()
      show[state] = enabled
      self:update()
      if selected and selected.kind == "review" and show[selected.state] == false then
        self:select_id("reviews")
      end
    end
    function view:update()
      local data, roots = host.data, {}
      self.empty = not data and host.failed or ""
      if data then
        for _, spec in ipairs(specs) do
          local section = data[spec[1]]
          local rows = spec[1] == "reviews" and visible_rows(section.items) or section.items
          local known = #section.items > 0
          local group = { id = spec[1], kind = "group", known = known, label = spec[2], icon = spec[3], color = spec[4],
            collapsed = spec[1] ~= "reviews" or #rows > 5, children = {}, count = #rows, error = section.error,
            url = "https://" .. host.project.host .. "/" .. host.project.path .. spec[5] }
          if #rows < #section.items then group.count = #rows .. " of " .. #section.items end
          if known and group.error then group.children[1] = notice_node(group.id, G.alert + group.error, group.error) end
          for _, row in ipairs(rows) do
            group.children[#group.children + 1] = row
          end
          if #rows == 0 and not (known and group.error) then
            local empty = #section.items > 0 and "No loaded reviews match these states" or "No " .. group.label:lower()
            group.children[1] = notice_node(group.id, group.error or empty, group.error)
          end
          if section.next_cursor then
            group.count = group.count .. "+"
            group.children[#group.children + 1] = { id = group.id .. ":more", more = true, error = section.page_error }
          end
          roots[#roots + 1] = group
        end
      end
      self:set_roots(roots)
    end
    function view:refresh(force)
      if force then host:retry() end
      host:activity(self)
      self:update()
    end
    view:update()
    return view
  end

  -- The log belongs to the pushed page. Back cancels an unfinished read.
  local function show_log(app, node)
    local job, step = node.job or node, node.step
    local reader = ui.rich_text{ word_wrap = true, paragraphs = { "Loading…" } }
    local notice = ui.status{ hidden = true }
    local function show(data, result)
      if result.error then
        local text = data and G.alert + "Not up to date" + G.sep + result.error or ""
        notice.hidden, notice.left = not data, { { text, "warning" } }
        if not data then reader:set_content(ui.lines(result.error, "\n", true)) end
        return
      end
      local notes = {}
      if data.approximate then notes[#notes + 1] = "Approximate step times" end
      if data.truncated then notes[#notes + 1] = "Earlier output omitted" end
      notice.hidden, notice.left = #notes == 0, { { table.concat(notes, " " .. G.sep:pad()), "warning" } }
      reader:set_content(ui.lines(data.text or "No output", "\n", true))
    end
    local page = app:push(ui.app{
      host = rex, focus = reader, on_refresh = function() host:retry() end,
      body = ui.column{ ui.status{ segments = {
        { text = node.job and node.title or "Log" }, { text = job.title } } }, notice, reader },
      counter = function(owner) return reader:counter(owner.width) end,
      shortcuts = ui.reader_shortcuts{ title = "Log" },
      hints = { { "Esc", "Back", action = "quit" }, ui.refresh_hint },
    })
    -- No text stays after its page, so each opening asks. Meanwhile only Ctrl+R
    -- reads again: a dialog that closes over the log keeps text and selection.
    local def = provider_query("log", job.number, step and assert(rex.json.encode(step)))
    def.key[#def.key + 1] = step and tostring(step.number) or false
    def.asked, def.stale, def.keep = true, math.huge, 0
    page:observe("files.log", def, show)
  end

  local function check_rows(jobs)
    for _, job in ipairs(jobs) do
      if job.steps and #job.steps > 0 then
        local names = {}
        job.children = {}
        for _, step in ipairs(job.steps) do
          if names[step.title] then names[step.title].duplicate, step.duplicate = true, true end
          names[step.title] = step
          table.insert(job.children, { id = job.id .. "/" .. step.number, job = job, step = step,
            title = step.title, state = step.state })
        end
        table.insert(job.children, { id = job.id .. "/log", job = job, log = true, title = "All output" })
      end
    end
    return jobs
  end

  local function check_line(row)
    if row.log then
      local icon = ui.icon("log", rex.args and rex.args.icons == false and "unicode" or nil)
      return { { icon, "muted" }, { row.title, "accent" } }
    end
    if not row.state then return { { row.title, "accent" } } end
    local spans = { host:status(row.state), "  ", { row.title, row.job and "text" or "title" } }
    for _, field in ipairs({ "stage", "duration", "reason" }) do
      if row[field] and row[field] ~= "" then spans[#spans + 1] = { "  " .. row[field], "muted" } end
    end
    if row.allowed then spans[#spans + 1] = { "  Allowed failure", "warning" } end
    return spans
  end

  local function github_run(current, view)
    local icons = rex.args and rex.args.icons
    local brand = icons == false and "GitHub" or ui.glyph("github")
    local header, continuation = ui.status{ icons = icons }, ui.status{}
    local title, subject, context = ui.status{}, ui.status{}, ui.status{}
    local checks = ui.section{ title = "Checks" }
    local body = ui.column{ header, continuation, title, subject, context, checks, view }
    function body:arrange(w, h)
      local run = current()
      -- The API run ID is for fetching the checks. The human run number
      -- belongs to this workflow and can be quite different.
      local id = tostring(run.workflow or ""):match("^%d+$")
      local workflow = id and "Workflow #" .. id or "Workflow"
      local number = run.sequence and "Run #" .. run.sequence or "Run"
      local wrap = ui.width(brand .. workflow .. number) + 2 > w and h >= 5
      header.segments = { { text = brand }, { text = workflow }, not wrap and { text = number } or nil }
      continuation.hidden = not wrap
      continuation.left = { { G.prompt + "", "muted" }, { number, "title" } }

      local name = workflow_title(run.title, id, G.sep:text("unicode"))
      local detail = workflow_title(run.display_title or "", id, G.sep:text("unicode"))
      if name == "" then name, detail = detail, "" end
      title.left = ui.path_spans(name, "title")
      table.insert(title.left, 1, "  ")
      table.insert(title.left, 1, host:status(run.state))
      subject.left = ui.path_spans(detail, "text")
      context.left = { { ui.fit_tail(host.project.path, w), "title" },
        { "  " .. branch_glyph .. " " .. ref_name(run.branch), "accent" }, { "  " .. run.sha:sub(1, 8), "muted" } }

      -- Keep a check selectable even in a very short pane.
      local room = h - (wrap and 2 or 1)
      header.hidden, context.hidden, title.hidden = h < 2, room < 2, room < 3
      checks.hidden = room < 4
      subject.hidden = room < 5 or detail == "" or name == detail
    end
    return body
  end

  -- The patch of one file in a review: { text, truncated }.
  function host.patch_query(_, target)
    return provider_query("file_patch", target.number, target.index, target.blob, target.path)
  end

  -- One selectable document keeps the PR description, CI, commits and paths
  -- together. Only the selected row is sent to a child viewer.
  local function review_sections(sections, data, item, owner, open, git, update)
    local function section(key, title, empty, entry)
      local group = data[key]
      if not group then return end
      local total = data[key .. "_total"]
      if total then title = title + G.sep + tostring(total) end
      local rows, notes = {}, {}
      for _, row in ipairs(group.items) do rows[#rows + 1] = entry(row) end
      if group.next_cursor then
        local sha = data[key .. "_sha"]
        rows[#rows + 1] = { id = "more:" .. key .. ":" .. group.next_cursor, label = "Load more", label_style = "accent",
          value = "", action = "Load more", on_open = function()
            read_page(owner, "pull_page", function(more)
              -- A refresh meanwhile starts again from the first page.
              if data[key] ~= group or update() ~= data then return end
              group.error = more.error
              if not more.error then
                for _, row in ipairs(more.items) do group.items[#group.items + 1] = row end
                group.next_cursor = more.next_cursor
              end
              update(data)
            end, sha or item.number, sha and "runs" or key, group.next_cursor)
          end }
      elseif total and #rows < total and not group.error then
        notes[1] = { { "GitHub returned " .. #rows .. " of " .. total, "warning" } }
      elseif #rows == 0 then
        notes[1] = { { empty, "muted" } }
      end
      if group.error then notes[1] = { { group.error, "warning" } } end
      sections[#sections + 1] = { title = title, items = rows, paragraphs = notes }
    end
    local function run(row)
      local meta = activity_meta(row)
      table.insert(meta, 1, { row.title .. "  ", "title" })
      return { id = row.id, label = host:tag(row), label_style = "accent", icon = tostring(G.play),
        value = meta,
        action = "Open run", copy = row.url, on_open = function() open(row) end }
    end
    section("runs", "Workflow runs", "No workflow runs for this head commit", run)
    if data.merged_runs and (data.merged_runs.error or #data.merged_runs.items > 0) then
      section("merged_runs", "Merge commit runs", "No runs for the merge commit", run)
    end
    section("commits", "Commits", "No commits", function(row)
      return { id = row.id, label = row.id:sub(1, 8), label_style = "warning", icon = tostring(G.dot),
        value = { { row.subject, "title" }, { "  " .. row.author, "accent" }, { "  " .. ui.timestamp(row.date), "muted" } },
        action = "Open commit", copy = row.id, on_open = function() git.commit(row, owner) end }
    end)
    section("files", "Changed files", "No files changed", function(row)
      local file = git.file(item.number, row.path, row.previous ~= "" and row.previous, row.added, row.removed, function()
        local _, err = git.diff{ path = row.path, label = host:tag(item),
          number = item.number, index = row.index, blob = row.blob }
        if err then owner:notify(err, "error") end
      end)
      file.action, file.copy = "Diff", row.path
      if row.status ~= "modified" then file.cells[#file.cells + 1] = { row.status, "muted" } end
      return file
    end)
  end

  function host:detail(item, open, web, git)
    local app
    local is_run, group = item.kind == "run", item.kind == "group"
    local list = group or is_run
    local label = group and item.title or self:tag(item)
    local view = is_run and ui.tree{
      empty = "Loading checks…", search_branches = true,
      search_text = function(row) return row.title .. " " .. state_name(row.state or "") end,
      render_branch = check_line, render = function(row) return { check_line(row) } end,
      on_open = function(_, node) show_log(app, node) end,
    } or group and ui.records{ items = {}, render = render, search_text = search, center_empty = true,
      empty = "", on_open = function(_, row) open(row) end } or ui.rich_text{ word_wrap = true }
    if group and item.section ~= "related" then view.source_search = source_search(item.section, open)
    end
    local message, snapshot, next_date, display
    local function document(data, now)
      next_date = nil
      local fields = {}
      if data.state or item.state then
        fields[1] = { icon = tostring(G.doing), label = "Status", value = { self:status(data.state or item.state) } }
      end
      if data.additions and data.deletions then
        fields[#fields + 1] = { icon = tostring(G.plusminus), label = "Changes", value = {
          { "+" .. data.additions, "success" }, { "  " .. G.minus .. data.deletions, "danger" } } }
      end
      if data.author and data.author ~= "" then
        fields[#fields + 1] = { icon = "@", label = "Author", value = data.author }
      end
      local branch, target = data.branch or item.branch, data.target or item.target
      if branch and target then
        fields[#fields + 1] = { icon = branch_glyph, label = "Branches",
          value = { branch, { " " .. G.arrow_right:pad(), "muted" }, target } }
      end
      if item.stage and item.stage ~= "" then
        fields[#fields + 1] = { icon = tostring(G.stack), label = "Stage", value = item.stage }
      end
      local dates = { Started = true, Finished = true, Created = true, Updated = true }
      for _, field in ipairs(data.fields or {}) do
        local name, value = field[1], field[2]
        if dates[name] then
          local due
          value, due = ui.timestamp(value, { now = now })
          if due and (not next_date or due < next_date) then next_date = due end
        end
        fields[#fields + 1] = { icon = dates[name] and tostring(G.clock) or name == "Reason" and "!" or tostring(G.dot),
          label = name, value = value }
      end
      local checks, steps, paragraphs = {}, {}, {}
      for _, run in ipairs(data.checks or (not data.runs and item.checks) or {}) do
        checks[#checks + 1] = { label = run.title, value = { self:status(run.state) } }
      end
      if data.check_error then
        checks[#checks + 1] = { icon = "!", label = "Checks", value = data.check_error, style = "warning" }
      end
      for _, step in ipairs(data.steps or {}) do
        steps[#steps + 1] = { label = step.title, label_style = "text", value = { self:status(step.state) } }
      end
      if data.body and data.body ~= "" then
        for line in (data.body:gsub("\r\n", "\n") .. "\n"):gmatch("(.-)\n") do paragraphs[#paragraphs + 1] = line end
      end
      local ref = item.kind == "job" and "Job #" .. item.number or label
      local sections = { { title = "Description", paragraphs = paragraphs },
        { title = "Checks", fields = checks }, { title = "Steps", fields = steps } }
      if data.files then review_sections(sections, data, item, app, open, git, display) end
      view:set_content(ui.detail_document{
        title = data.title or item.title, byline = ref .. "  " .. G.sep .. "  " .. self.project.provider .. "  " .. G.sep .. "  " .. self.project.path,
        fields = fields, sections = sections,
      }, true)
    end
    -- err: why the last read failed. data is then what was known before.
    display = function(data, err)
      if not data and not err then return snapshot end
      if not data and (snapshot or view.items and #view.items > 0) then
        message = err
        return
      end
      local stale = data and err
      data = data or { error = err }
      if is_run then
        if data.run and not data.run.error then item = data.run end
        message = data.run and data.run.error
        local checks = data.checks or data
        view.empty = checks.error or "No checks in this run"
        view:set_roots(check_rows(checks.items or {}))
      elseif group then
        view.empty = data.error or (item.section == "related" and "No loaded matches"
          or "No " .. item.title:lower())
        view:set_items(data.items or {})
      else
        message = stale or data.error
        if data.error then return end
        snapshot = data
        -- Finish a copy against the visible document before applying new bytes.
        if view:selection() or app.grab then next_date = 0 else document(data) end
      end
      if stale then message = stale end
    end
    local function read()
      if item.section == "related" then
        if item.commit_refs then
          return self:commit(item.sha, item.items, display, item.commit_refs, app)
        end
        return observe(app, "files.detail", "activity", function(data, err)
          if not data then return display(nil, err) end
          self:set_activity(data)
          display({ items = self:related(item.sha, item.branch, item.subject) }, err)
        end)
      end
      if group and item.section == "reviews" then
        return observe(app, "files.detail", "activity", function(data, err)
          if not data then return display(nil, err) end
          self:set_activity(data)
          display(data.reviews, err or data.reviews.error)
        end)
      end
      observe(app, "files.detail", group and item.section or item.kind, display, item.number)
    end
    local function refresh(_, reason)
      if reason ~= "manual" then return read() end
      self:retry()
      -- Rows that came with the pane were not observed yet. Ask for them even
      -- when another view has a fresh answer.
      local name = item.commit_refs and item.section == "related" and "files.related" or "files.detail"
      local first = not ui.observed(app, name)
      read()
      if first then ui.refetch(app, name) end
    end
    if item.section == "related" then
      view.source_search = {
        title = "Related activity" + G.sep + (item.branch or item.sha:sub(1, 8)), placeholder = "Search", open = open,
        open_label = function(row) return row.kind == "run" and "Open run" or "Details " .. G.arrow_down end, copy = function(row) return row.url end,
        scope = project_scope,
        fetch = function(exec, query)
          local project = assert(rex.json.encode(host.project))
          local refs = item.commit_refs or table.concat(host:issue_refs(item.subject), ",")
          local data = decode(request(24, "commit", project, item.sha, refs)(exec))
          if data.error then return nil, data.error end
          local rows, errors = {}, {}
          for _, section in ipairs({ "reviews", "issues", "runs" }) do
            local part = data[section]
            if not part or part.error then errors[#errors + 1] = part and part.error or "Unavailable" end
            for _, row in ipairs(part and part.items or {}) do rows[#rows + 1] = row end
          end
          return { items = ui.match_items(rows, query, search),
            problem = #errors > 0 and table.concat(errors, " " .. G.sep:pad()) or nil }
        end,
      }
    end
    local function current()
      if group then return view:current() end
      return item
    end
    local header = ui.status{ icons = rex.args and rex.args.icons, segments = {
      { text = label }, { text = self.project.provider }, { text = self.project.path, tail = true } } }
    local body = list and ui.column{ header, view } or view
    if is_run and self.project.provider == "GitHub" then
      body = github_run(current, view)
    elseif is_run then
      body = ui.column{ header,
        ui.status{ left = function() return { self:status(item.state), "  ", { item.title, "title" } } end },
        ui.status{ left = function()
          local ref = ref_name(item.branch)
          return { { branch_glyph .. " " .. ref, "accent" }, { "  " .. item.sha:sub(1, 8), "muted" },
            item.display_title ~= item.title and item.display_title and "  " .. item.display_title or "" }
        end },
        ui.section{ title = "Checks" }, view }
    end
    if item.section == "related" then
      body = ui.column{ header, ui.label{ text = "Loaded matches" + G.sep + "/ Search provider" + G.sep + (G.key_ctrl + "R Refresh"), style = "muted" }, view }
    end
    local function selected()
      local active = not list and view:current_item()
      return active and active.entry
    end
    local shortcuts = { title = label, { "Ctrl+R", "Refresh details" } }
    if self.project.provider == "GitHub" and (item.kind == "review" or item.kind == "revision") then
      shortcuts[#shortcuts + 1] = { G.arrow_up .. " " .. G.arrow_down, "Select an item" }
      shortcuts[#shortcuts + 1] = { "Double-click / Enter", "Open the selected item", short = "Open" }
    end
    if list then shortcuts[#shortcuts + 1] = { "Esc", "Close this pane" } else ui.reader_shortcuts(shortcuts) end
    app = ui.app{
      host = rex, compact_max = 50, navigation_hints = false,
      body = body,
      focus = view, search = list and view or nil, counter = function(app) return view:counter(app.width) end,
      on_details = group and function(_, row) open(row) end or nil,
      on_tick = function(_, now)
        if next_date and now >= next_date and not view:selection() and not app.grab then document(snapshot, now) return true end
      end, on_refresh = refresh,
      actions = function()
        local row = current()
        if not row or not row.url or row.url == "" then return {} end
        return { { label = ("Web " .. G.arrow_ne) + G.sep + self:tag(row), key = "Ctrl+O", action = "web", section = "Link" },
          { label = "Copy URL", section = "Link", run = function(owner)
            owner:copy_value(row.url, { label = "URL" })
          end } }
      end,
      keys = { ["\15"] = "web", ["[111;5u"] = "web" },
      hints = function()
        local row = current()
        local hints = {}
        local entry = selected()
        if entry then hints[#hints + 1] = { tostring(G.key_enter), entry.action, "success", action = "open" } end
        if list and view:current() then
          local node = view:current()
          local action = node.kind == "run" and "Open run" or "Details " .. G.arrow_down
          if is_run then action = node.children and (view:is_expanded(node) and "Collapse" or "Expand") or "Log" end
          hints[#hints + 1] = { tostring(G.key_enter), action, "success", action = "open" }
        end
        if row and row.url and row.url ~= "" then hints[#hints + 1] = { G.key_ctrl + "O", "Web " .. G.arrow_ne, "accent", action = "web" } end
        return hints
      end,
      message = function() return message end,
      shortcuts = shortcuts,
      selection_value = function()
        local entry, row = selected(), current()
        return entry and entry.copy or row and row.url
      end,
      on_key = function(_, key)
        if key == "web" then
          local row = current()
          if row and row.url and row.url ~= "" then web(row.url, app) end
          return true
        end
      end,
    }
    -- Related activity comes with the rows that are known already.
    if group and item.items then display(item)
    else
      if not list then display({}) end
      refresh()
    end
    return app:run{ id = "hosted-details", app = "rex-files" }
  end

  return host
end
return M
