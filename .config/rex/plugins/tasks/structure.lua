-- What the viewer does to the shape of the board: merge a project or a lane into
-- another, compact a project, and name a lane's lead. Each starts from a card that
-- picks or confirms and ends in one write through the viewer's board_write.
-- The viewer fills structure.env once it has what these need: app() the page, board() the
-- open board, command, write_command, decode, icon(item), backend, closed (the statuses of
-- finished work) and title_case.
return function(ui, rex)
  local G = ui.glyphs
  local env = {}
  local structure = { env = env }

  -- Keep the host, omit a Rex registration's pane UUID.
  function structure.short(address)
    return ((address or ""):gsub("%-%x%x%x%x%x%x%x%x%-%x+%-%x+%-%x+%-%x+@", "@"))
  end
  local short = structure.short

  -- The agent that the project lead delegated a lane to, as a readable name.
  function structure.lead_name(item)
    if item.kind == "lane" and type(item.lead) == "string" and item.lead ~= "" then return short(item.lead) end
  end
  local lead_name = structure.lead_name

  -- A lane lead with the agent glyph, in the room it may take.
  function structure.lead_span(name, style, width)
    if width then name = ui.fit_head(name, math.max(1, width - 3)) end
    return ui.identity_span(ui.identity(name, nil, rex.args.icons), style or "info")
  end

  local function plural(n, word) return n .. " " .. word .. (n == 1 and "" or "s") end
  local function place() return "Board" + G.sep + (env.board() or "local") end
  local function write(request) env.app().board_write:run(request) end
  local function busy()
    if env.app().board_write.pending then
      env.app().edit_notice = "Wait for the last change to be saved"
      return true
    end
  end

  -- The rows of a card's list: the items that keep(row) accepts, or nil and the reason.
  local function read_rows(request, keep)
    return function(exec)
      local data, problem = env.decode(exec(env.command(request, true)))
      if type(data) ~= "table" then return nil, problem end
      if type(data.items) ~= "table" then return nil, data.error or "Invalid task response" end
      local items = {}
      for _, row in ipairs(data.items) do
        local item = keep(row)
        if item then items[#items + 1] = item end
      end
      return { items = items }
    end
  end
  local function choose_from(options)
    return dofile(ui.plugin_dir() .. "picker.lua")(ui, env.app(), options)
  end
  local function counted(row)
    return row.total and "#" .. row.id + G.sep + plural(row.total, "task") or "#" .. row.id
  end
  local function candidate(row)
    return { label = row.title, detail = counted(row), icon = env.icon(row), id = row.id, title = row.title,
      version = row.version }
  end

  -- The Mesh roster that an assignee is chosen from.
  local function roster(exec)
    local argv = env.backend.command({ exec = rex.exec }, "mesh", { "list" })
    local result, err = exec(argv, { stdin = "", timeout = 15 })
    local ok, data = pcall(rex.json.decode, result and result.ok and result.stdout or "")
    if not ok or type(data) ~= "table" then return nil, err or result and result.stderr or "Cannot read the Mesh roster" end
    return data
  end

  -- Pick the target, ask about lanes of the same title, confirm.
  local function merge_project(source)
    local function confirm(target, join)
      local tasks = source.total and (" (" .. plural(source.total, "task") .. ")") or ""
      env.app():confirm({
        "Merge project #" .. source.id .. " “" .. source.title .. "” into #" .. target.id .. " “" .. target.title .. "”?",
        place(),
        "Every lane" .. tasks .. " moves under #" .. target.id .. " with its comments and artifacts. IDs stay the same.",
        join and "Lanes with the same title are joined into one lane." or "Every lane keeps its own place. Nothing is joined.",
        "Project #" .. source.id .. " disappears. Its description stays as a comment on #" .. target.id .. "." },
        function()
          write{ op = "merge_projects", id = target.id, from = source.id, version = target.version, join_lanes = join or nil }
        end, { danger = true, verb = "Merge" })
    end
    local function join_lanes(target)
      choose_from{ title = "Lanes with the same title", verb = "Next",
        fetch = function()
          return { items = {
            { label = "Keep every lane", detail = "Nothing is joined", join = false },
            { label = "Join lanes with the same title", detail = "Their tasks share one lane", join = true },
          } }
        end,
        choose = function(answer) confirm(target, answer.join) end }
    end
    choose_from{ title = "Merge #" .. source.id .. " into…", verb = "Next", empty = "No other open project",
      fetch = read_rows({ op = "list", kind = "project", limit = 100 }, function(row)
        if row.id ~= source.id and not env.closed[row.effective_status or row.status] then return candidate(row) end
      end),
      choose = join_lanes }
  end

  -- Pick another lane of the same project, then confirm.
  local function merge_lane(source)
    choose_from{ title = "Merge #" .. source.id .. " into…", verb = "Merge", empty = "No other lane in this project",
      fetch = read_rows({ op = "list", kind = "lane", parent = source.project or source.parent, limit = 100 }, function(row)
        if row.id ~= source.id then return candidate(row) end
      end),
      choose = function(target)
        env.app():confirm({
          "Merge lane #" .. source.id .. " “" .. source.title .. "” into #" .. target.id .. " “" .. target.title .. "”?",
          place(),
          "Its tasks keep their claims, status and dependencies and move to #" .. target.id
            .. ", with the lane's comments and artifacts.",
          "Lane #" .. source.id .. " disappears. Team members limited to it follow the new lane." },
          function() write{ op = "merge_lanes", id = target.id, from = source.id, version = target.version } end,
          { danger = true, verb = "Merge" })
      end }
  end

  -- The board counts what goes first and the card says so. The default answer is Cancel.
  local function compact_project(project)
    local function dry_run(exec)
      local data, problem = env.decode(exec(env.write_command{ op = "compact", id = project.id, version = project.version,
        dry_run = true }))
      local made = type(data) == "table" and data.compacted
      if type(made) ~= "table" then
        return nil, type(data) == "table" and data.error or problem or "Invalid task response"
      end
      local gone = made.removed or {}
      local other = (gone.links or 0) + (gone.other or 0)
      return { place(),
        ("Keeps %s in %s and their results. Removes %s, %s, %s and %s (dependencies, watches, team state)."):format(
          plural(made.tasks or 0, "task"), plural(made.lanes or 0, "lane"), plural(gone.comments or 0, "comment"),
          plural(gone.events or 0, "history event"), plural(gone.artifacts or 0, "artifact"),
          plural(other, "other record")),
        "Unfinished tasks stay with their description. This cannot be undone." }
    end
    env.app():confirm({ "Compact project #" .. project.id .. " “" .. project.title .. "”?" },
      function() write{ op = "compact", id = project.id, version = project.version } end,
      { danger = true, verb = "Compact", check = dry_run })
  end

  local function set_lane_lead(lane)
    local current = lead_name(lane)
    choose_from{ title = "Lead of #" .. lane.id .. " " .. lane.title, verb = "Set lead", empty = "Nobody on the mesh",
      fetch = function(exec)
        local agents, problem = roster(exec)
        if not agents then return nil, problem end
        local items = {}
        if current then
          items[1] = { label = "No lead", detail = "Now " .. current, address = "", icon = ui.glyphs.error:text("unicode") }
        end
        for _, agent in ipairs(agents) do
          if type(agent.address) == "string" and agent.address ~= "" then
            local name = short(agent.address)
            items[#items + 1] = { label = name, address = agent.address,
              detail = agent.role ~= "" and agent.role or agent.description or "",
              search = name .. " " .. (agent.description or ""),
              icon = ui.identity_glyph(agent.agent or name, rex.args.icons) }
          end
        end
        return { items = items }
      end,
      choose = function(pick) write{ op = "give", id = lane.id, version = lane.version, assignee = pick.address } end }
  end

  -- The project or lane that these actions work on: the selected row of the outline, or the
  -- record open in a Details pane. Nil when the board cannot be written to.
  function structure.actions(target)
    if not target then return {} end
    if target.kind == "project" then
      return {
        { label = "Merge project into…", short = "Merge", section = "Project",
          description = "Move its lanes and tasks into another project",
          run = function() if not busy() then merge_project(target) end end },
        { label = "Compact project…", short = "Compact", section = "Project",
          description = "Keep the tasks and their results, drop the discussion and history",
          run = function() if not busy() then compact_project(target) end end },
      }
    end
    return {
      { label = "Merge lane into…", short = "Merge", section = "Lane",
        description = "Move its tasks into another lane of this project",
        run = function() if not busy() then merge_lane(target) end end },
      { label = "Set lane lead…", short = "Lead", section = "Lane",
        description = "Delegate the lane to a Mesh agent, or clear its lead",
        run = function() if not busy() then set_lane_lead(target) end end },
    }
  end

  local names = { merge_projects = "Merge project", merge_lanes = "Merge lane", compact = "Compact project",
    give = "Lane lead" }
  structure.ops = { merge_projects = true, merge_lanes = true, compact = true }
  -- How a failure names the item. For a merge it is the source, which is what the user picked.
  function structure.name(request) return names[request.op] or env.title_case(request.op), request.from or request.id end

  -- What a write says once it is done, from the counts the board returned.
  function structure.notice(data, request)
    local made = type(data) == "table" and (data.merged or data.compacted)
    if request.op == "merge_projects" and made then
      return ("Merged project #%s into #%s"):format(request.from, request.id)
        + G.sep + plural(made.lanes or 0, "lane") .. ", " .. plural(made.tasks or 0, "task")
    elseif request.op == "merge_lanes" and made then
      return ("Merged lane #%s into #%s"):format(request.from, request.id) + G.sep + plural(made.tasks or 0, "task")
    elseif request.op == "compact" and made then
      local gone = made.removed or {}
      return ("Compacted project #%s"):format(request.id) + G.sep .. "kept " .. plural(made.tasks or 0, "task")
        .. ", removed " .. plural(gone.comments or 0, "comment") .. " and " .. plural(gone.events or 0, "event")
    elseif request.op == "give" and request.assignee ~= nil then
      return request.assignee == "" and "Lane lead cleared" or "Lane lead" + G.sep + short(request.assignee)
    end
  end

  return structure
end
