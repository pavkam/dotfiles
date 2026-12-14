-- Host-side CLI data and read-only views for Files.
local M = {}
local styles = {
  success = "success", passed = "success", open = "success", opened = "success", merged = "special",
  failed = "danger", failure = "danger", ["timed out"] = "danger", ["action required"] = "danger",
  running = "accent", ["in progress"] = "accent", pending = "warning", queued = "warning", manual = "warning",
}
local function style(state) return styles[state] or "muted" end
local status_names = { success = "✓ Passed", passed = "✓ Passed", failed = "× Failed", failure = "× Failed", opened = "Open",
  merged = "Merged", running = "▶ Running", ["in progress"] = "▶ Running", draft = "◇ Draft" }
local function state_name(state) return status_names[state] or state:gsub("^%l", string.upper) end

-- target: where the Files backend runs (dot.backend), this machine by default.
function M.new(ui, rex, target)
  target = type(target) == "table" and target or { exec = rex.exec }
  local backend = require("dot.backend")
  local host = {}
  local branch_glyph = ui.glyph("branch", "unicode")
  status_names.merged = branch_glyph .. " Merged" -- registry glyph; ⑂ lacks font coverage

  local function command(mode, ...)
    local args = { "hosted", mode }
    for _, value in ipairs({...}) do args[#args + 1] = tostring(value) end
    return backend.command(target, "files", args)
  end

  local function decode(result)
    if result and result.ok then
      local ok, data = pcall(rex.json.decode, result.stdout)
      if ok and type(data) == "table" then return data end
    end
    return { error = "Provider request failed. Press F3 to retry." }
  end

  function host:detect(root, branch)
    local argv = command("detect", root, branch)
    local project = decode(argv and rex.exec(argv, { timeout = 5 }))
    if project.provider then self.project, self.head = project, branch end
  end

  function host:fetch(mode, apply, ...)
    -- Different expanded runs can load concurrently. Repeated reads of the same item coalesce.
    local key = mode .. "/" .. tostring((...) or "")
    if not self.project or (self.pending and self.pending[key]) then return end
    local argv = command(mode, assert(rex.json.encode(self.project)), ...)
    if not argv then
      apply(decode(nil))
    elseif type(rex.exec) == "table" and rex.exec.start then
      local job = rex.exec.start(argv, { timeout = 24 })
      if job then
        self.pending = self.pending or {}
        self.pending[key] = { job = job, apply = apply }
        return
      end
      apply(decode(nil))
    else
      apply(decode(rex.exec(argv, { timeout = 24 })))
    end
  end

  function host:poll()
    local ready = {}
    for key, request in pairs(self.pending or {}) do
      if not request.job:running() then
        ready[#ready + 1] = request
        self.pending[key] = nil
      end
    end
    if self.pending and not next(self.pending) then self.pending = nil end
    for _, request in ipairs(ready) do request.apply(decode(request.job:wait())) end
    return #ready > 0
  end

  function host:cancel()
    for _, request in pairs(self.pending or {}) do
      if request.job:running() then request.job:kill() end
    end
    self.pending = nil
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

  function host:activity(force, view)
    if self.data and not force then return end
    self:fetch("activity", function(data)
      self:set_activity(data)
      if view then view:update(true) end
    end)
  end

  function host:tag(item)
    if item.kind == "review" then
      return (self.project.provider == "GitHub" and "PR #" or "MR !") .. item.number
    elseif item.kind == "issue" then return "#" .. item.number
    elseif item.kind == "run" then return "CI"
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

  function host:commit(sha, seed, apply, refs)
    self:fetch("commit", function(data)
      local result, errors = {}, {}
      local kinds = { reviews = "review", issues = "issue", runs = "run" }
      for _, part in ipairs({ "reviews", "issues", "runs" }) do
        local group = data[part]
        if not group or group.error then
          errors[#errors + 1] = part .. ": " .. ((group and group.error) or data.error or "Unavailable")
          for _, row in ipairs(seed) do
            if row.kind == kinds[part] then result[#result + 1] = row end
          end
        else
          for _, row in ipairs(group.items) do result[#result + 1] = row end
        end
      end
      apply({ items = result, error = #errors > 0 and table.concat(errors, " · ") or nil })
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
      badge[1] = "CI " .. state_name(state) .. (badge.count > 1 and " ×" .. badge.count or "") .. "  "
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
  local function render(item)
    local tag = item.kind == "run" and "#" .. item.sequence or host:tag(item)
    local info = item.stage or ref_name(item.branch)
    if item.kind == "run" and info == item.title then info = "" end
    if item.target then info = info .. " → " .. item.target end
    if item.kind == "run" then info = (info ~= "" and info .. "  " or "") .. item.sha:sub(1, 8) end
    local meta = { host:status(item.state) }
    if info ~= "" then meta[#meta + 1] = { "  " .. info, "muted" } end
    if item.kind == "review" then
      for _, run in ipairs(item.checks or host:runs_at(item.sha)) do
        meta[#meta + 1] = { "  CI " .. state_name(run.state), style(run.state) }
      end
    end
    if item.allowed then meta[#meta + 1] = { "  ·  allowed to fail", "muted" } end
    if item.duration then meta[#meta + 1] = { "  ·  " .. item.duration, "muted" } end
    if item.updated and item.updated ~= "" then meta[#meta + 1] = { "  ·  " .. ui.timestamp(item.updated), "muted" } end
    local title = { { item.title, "title" } }
    if item.kind ~= "job" then table.insert(title, 1, { tag .. "  ", "accent" }) end
    return { title, meta }
  end

  local function source_search(section, open, run_number, prepare_rows)
    local gh = host.project.provider == "GitHub"
    local names = { reviews = gh and "Pull requests" or "Merge requests", issues = "Issues",
      runs = gh and "Workflow runs" or "Pipelines", jobs = "Jobs", activity = "All activity" }
    return {
      title = host.project.provider .. " · " .. names[section],
      placeholder = section == "activity" and "Search all activity…" or nil,
      open = open, copy = function(row) return row.url end,
      run = function(page, query, cursor, done)
        local project = assert(rex.json.encode(host.project))
        if section == "jobs" then
          return ui.read_search_json(page, command("jobs", project, run_number), { timeout = 24 },
            function(rows, err) return done(rows and ui.match_items(rows, query, search), err) end)
        end
        local visited = {}
        local function read(after)
          if after then visited[after] = true end
          return ui.read_search_json(page, command("search", project, section, query, after), { timeout = 24 },
            function(rows, err, more)
              if not rows and err and after ~= cursor then return done({}, err, after) end
              if visited[more] and not err then more = nil end
              if prepare_rows then
                local nonempty = rows and #rows > 0
                rows = prepare_rows(rows, query, after == nil)
                -- Skip pages hidden by the review controls. An empty run
                -- search page keeps its continuation for an explicit Load more.
                if nonempty and #rows == 0 and more and not err then return read(more) end
              end
              return done(rows, err, more)
            end)
        end
        return read(cursor)
      end,
    }
  end

  function host:overview(open)
    local gh = self.project.provider == "GitHub"
    local specs = {
      { "reviews", gh and "Pull requests" or "Merge requests", branch_glyph, "special", gh and "/pulls" or "/-/merge_requests" },
      { "issues", "Open issues", "◉", "success", gh and "/issues" or "/-/issues" },
      { "runs", gh and "Workflow runs" or "Pipelines", "▶", "accent", gh and "/actions" or "/-/pipelines" },
    }
    local job_lists = {}
    local show = { merged = true, closed = true }
    local function visible_rows(rows)
      if show.merged and show.closed then return rows end
      local visible = {}
      for _, row in ipairs(rows) do
        if row.kind ~= "review" or show[row.state] ~= false then visible[#visible + 1] = row end
      end
      return visible
    end
    local function load_jobs(view, run)
      host:fetch("jobs", function(data)
        job_lists[run.id] = data
        view:update()
      end, run.number)
    end
    local function summary(row)
      local spans = {}
      if row.kind ~= "job" then
        local tag = row.kind == "run" and "#" .. row.sequence or host:tag(row)
        spans[#spans + 1] = { tag .. "  ", "accent" }
      end
      if row.kind ~= "issue" then
        spans[#spans + 1] = host:status(row.state)
        spans[#spans + 1] = "  "
      end
      for _, run in ipairs(row.checks or {}) do
        spans[#spans + 1] = { "CI " .. state_name(run.state) .. "  ", style(run.state) }
      end
      spans[#spans + 1] = { row.title, "title" }
      if row.allowed then spans[#spans + 1] = { "  ·  allowed to fail", "warning" } end
      local ref = row.stage or ref_name(row.branch)
      if row.target then ref = ref .. " → " .. row.target end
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
      if not section or not section.next_cursor or (host.pending and host.pending["activity/"]) then return end
      visited = visited or {}
      visited[section.next_cursor] = true
      host:fetch("page", function(page)
        if host.data[node.parent_id] ~= section then return end
        section.page_error = page.error
        local first
        if not page.error then
          local seen = {}
          for _, row in ipairs(section.items) do seen[row.id] = true end
          for _, row in ipairs(page.items) do
            if not seen[row.id] then
              section.items[#section.items + 1] = row
              seen[row.id] = true
              if node.parent_id ~= "reviews" or show[row.state] ~= false then first = first or row.id end
            end
          end
          section.next_cursor = page.next_cursor
          if visited[section.next_cursor] then section.next_cursor = nil end
          if node.parent_id ~= "issues" then host:set_activity(host.data) end
        end
        local selected = view:current()
        view:update()
        if selected and selected.id == node.id then
          if first then view:select_id(first)
          elseif node.parent_id == "reviews" and section.next_cursor and not page.error then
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
        return search(node.record or node)
      end,
      render_branch = function(node)
        if node.record then return summary(node.record) end
        return { { node.icon .. " ", node.color }, { node.label, "title" },
          { "  " .. (node.error and "Unavailable" or node.count), node.error and "warning" or "muted" } }
      end,
      render = function(node)
        if node.more then return ui.load_more_row(nil, node.error) end
        if node.kind == "notice" then return { { { node.title, node.style } } } end
        return { summary(node) }
      end,
      on_expand = function(tree, node)
        local function ensure_jobs(run)
          local cached = job_lists[run.id]
          if run.record and (not cached or cached.error) then load_jobs(tree, run.record) end
        end
        if node.record then ensure_jobs(node)
        else
          for _, child in ipairs(node.children) do
            if child.record and tree:is_expanded(child) then ensure_jobs(child) end
          end
        end
      end,
      on_open = function(tree, node)
        if node.more then load_more(tree, node)
        elseif node.kind ~= "notice" then open(node) end
      end,
    }
    function view.source_search()
      return source_search("activity", open, nil, function(rows, query, first)
        if not first then return rows and visible_rows(rows) end
        local items, seen = {}, {}
        local function add(matches)
          for _, row in ipairs(visible_rows(matches)) do
            if not seen[row.id] then items[#items + 1], seen[row.id] = row, true end
          end
        end
        add(rows or {})
        for _, spec in ipairs(specs) do
          local group = host.data and host.data[spec[1]]
          if group then add(ui.match_items(group.items, query, search)) end
        end
        for _, run in ipairs(host.data and host.data.runs and host.data.runs.items or {}) do
          local jobs = job_lists[run.id]
          if jobs and jobs.items then add(ui.match_items(jobs.items, query, search)) end
        end
        if rows or #items > 0 then return items end
      end)
    end
    function view:show_review_state(state, enabled)
      local selected = self:current()
      show[state] = enabled
      self:update()
      if selected and selected.kind == "review" and show[selected.state] == false then
        local current = self:current()
        if not current or current.parent_id ~= "reviews" then self:select_id("reviews") end
      end
    end
    function view:update(refresh, resume)
      local data, roots, reload = host.data, {}, {}
      local previous_jobs = job_lists
      if refresh then job_lists = {} end
      self.empty = data and data.error or ""
      if data and not data.error then
        for _, spec in ipairs(specs) do
          local section = data[spec[1]]
          local rows = spec[1] == "reviews" and visible_rows(section.items) or section.items
          local group = { id = spec[1], kind = "group", label = spec[2], icon = spec[3], color = spec[4],
            collapsed = spec[1] ~= "reviews" or #rows > 5, children = {}, count = #rows, error = section.error,
            url = "https://" .. host.project.host .. "/" .. host.project.path .. spec[5] }
          if #rows < #section.items then group.count = #rows .. " of " .. #section.items end
          for _, row in ipairs(rows) do
            local node = row
            if row.kind == "run" then
              node = { id = row.id, kind = "run", record = row, url = row.url, collapsed = true }
              if (refresh or resume and not job_lists[row.id]) and self:is_expanded(node) and self:is_expanded(group) then
                job_lists[row.id] = previous_jobs[row.id]
                reload[#reload + 1] = row
              end
              local jobs = job_lists[row.id]
              node.children = jobs and jobs.items or {}
              if jobs and #node.children == 0 then
                local message = jobs.error or "No jobs in this run"
                node.children = { notice_node(row.id, message, jobs and jobs.error) }
              end
            end
            group.children[#group.children + 1] = node
          end
          if #rows == 0 then
            local empty = #section.items > 0 and "No loaded reviews match these states" or "No " .. group.label:lower()
            group.children[1] = notice_node(group.id, group.error or empty, group.error)
          end
          if section.next_cursor then
            group.children[#group.children + 1] = { id = group.id .. ":more", more = true, error = section.page_error }
          end
          roots[#roots + 1] = group
        end
      end
      self:set_roots(roots)
      for _, run in ipairs(reload) do load_jobs(self, run) end
    end
    function view:refresh(force)
      if force or not host.data then host:activity(force, self) else self:update(false, true) end
    end
    view:update()
    return view
  end

  function host:detail(item, open, web)
    local group, jobs = item.kind == "group", item.kind == "run"
    local list = group or jobs
    local label = group and item.title or jobs and "Jobs · #" .. item.sequence or self:tag(item)
    local view = list and ui.records{ items = {}, render = render, search_text = search, center_empty = true,
      empty = "", on_open = function(_, row) open(row) end } or ui.rich_text{ word_wrap = true }
    if jobs then view.source_search = source_search("jobs", open, item.number)
    elseif group and item.section ~= "related" then view.source_search = source_search(item.section, open)
    end
    local message, snapshot, next_date
    local function document(data, now)
      next_date = nil
      local fields = { { icon = "◐", label = "Status", value = { self:status(data.state or item.state) } } }
      if data.author and data.author ~= "" then
        fields[#fields + 1] = { icon = "@", label = "Author", value = data.author }
      end
      local branch, target = data.branch or item.branch, data.target or item.target
      if branch and target then
        fields[#fields + 1] = { icon = branch_glyph, label = "Branches",
          value = { branch, { " → ", "muted" }, target } }
      end
      if item.stage and item.stage ~= "" then
        fields[#fields + 1] = { icon = "▤", label = "Stage", value = item.stage }
      end
      local dates = { Started = true, Finished = true, Created = true, Updated = true }
      for _, field in ipairs(data.fields or {}) do
        local name, value = field[1], field[2]
        if dates[name] then
          local due
          value, due = ui.timestamp(value, { now = now })
          if due and (not next_date or due < next_date) then next_date = due end
        end
        fields[#fields + 1] = { icon = dates[name] and "◷" or name == "Reason" and "!" or "●",
          label = name, value = value }
      end
      local checks, steps, paragraphs = {}, {}, {}
      for _, run in ipairs(data.checks or item.checks or {}) do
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
      view:set_content(ui.detail_document{
        title = data.title or item.title, byline = ref .. "  ·  " .. self.project.provider .. "  ·  " .. self.project.path,
        fields = fields, sections = { { title = "Description", paragraphs = paragraphs },
          { title = "Checks", fields = checks }, { title = "Steps", fields = steps } },
      }, true)
    end
    local function display(data)
      if list then
        view.empty = data.error or (jobs and "No jobs in this run" or "No " .. item.title:lower())
        view:set_items(data.items or {})
      else
        message = data.error
        if data.error then return end
        snapshot = data
        -- Finish a copy against the visible document before applying new bytes.
        if view:selection() then next_date = 0 else document(data) end
      end
    end
    local function refresh()
      if item.section == "related" then
        if item.commit_refs then return self:commit(item.sha, item.items, display, item.commit_refs) end
        return self:fetch("activity", function(data)
          self:set_activity(data)
          display({ items = self:related(item.sha, item.branch, item.subject), error = data.error })
        end)
      end
      if group and item.section == "reviews" then
        return self:fetch("activity", function(data)
          self:set_activity(data)
          display(data.reviews or data)
        end)
      end
      self:fetch(group and item.section or jobs and "jobs" or item.kind, display, item.number)
    end
    if item.section == "related" then
      view.source_search = {
        title = "Related activity", open = open, copy = function(row) return row.url end,
        run = function(page, query, _, done)
          local project = assert(rex.json.encode(host.project))
          local refs = item.commit_refs or table.concat(host:issue_refs(item.subject), ",")
          page:read_async(command("commit", project, item.sha, refs), { timeout = 24 }, function(result)
            local data = decode(result)
            if data.error then return done(nil, data.error) end
            local rows, errors = {}, {}
            for _, section in ipairs({ "reviews", "issues", "runs" }) do
              local group = data[section]
              if group.error then errors[#errors + 1] = group.error end
              for _, row in ipairs(group.items) do rows[#rows + 1] = row end
            end
            return done(ui.match_items(rows, query, search), #errors > 0 and table.concat(errors, " · ") or nil)
          end, true)
        end,
      }
    end
    local function current()
      if list then return view:current() end
      return item
    end
    local header = ui.status{ icons = rex.args and rex.args.icons, segments = {
      { text = label }, { text = self.project.provider }, { text = self.project.path, tail = true } } }
    local body = list and ui.column{ header, view } or view
    if jobs then
      local context = { self:status(item.state), "  ", { item.title, "title" } }
      local ref = ref_name(item.branch)
      if ref ~= "" and ref ~= item.title then context[#context + 1] = { "  " .. ref, "accent" } end
      context[#context + 1] = { "  " .. item.sha:sub(1, 8), "muted" }
      body = ui.column{ header, ui.status{ left = context }, view }
    end
    local shortcuts = { title = label, { "Ctrl+O", "Open the selected page in the browser" },
      { "F3", "Refresh details" } }
    if list then shortcuts[#shortcuts + 1] = { "Esc", "Close this pane" } else ui.reader_shortcuts(shortcuts) end
    local app = ui.app{
      body = body,
      focus = view, search = list and view or nil, counter = function(app) return view:counter(app.width) end,
      busy = function() return self.pending end,
      on_tick = function(_, now)
        if self:poll() then return true end
        if next_date and now >= next_date and not view:selection() then document(snapshot, now) return true end
      end, on_refresh = refresh,
      keys = { ["\15"] = "web", ["[111;5u"] = "web" },
      hints = function()
        local row = current()
        local hints = {}
        if list and row then hints[#hints + 1] = { "↵", row.kind == "run" and "Jobs ↓" or "Details ↓", "success" }
        elseif not list then hints[#hints + 1] = ui.select_hint end
        if row and row.url and row.url ~= "" then hints[#hints + 1] = { "⌃O", "Web", "accent" } end
        hints[#hints + 1] = ui.close_hint
        return hints
      end,
      message = function() return message end,
      shortcuts = shortcuts,
      selection_value = function() local row = current() return row and row.url end,
      on_key = function(_, key)
        if key == "web" then
          local row = current()
          if row then message = web(row.url) end
          return true
        end
      end,
    }
    if group then display(item)
    else
      if not jobs then display({}) end
      refresh()
    end
    return app:run{ id = "hosted-details", app = "rex-files" }
  end

  return host
end
return M
