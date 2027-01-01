-- One task, one versioned save. Each question keeps its own draft, selection
-- and cursor while the user moves through the form.
--
-- options: id, key (of the shared query), read(exec, form) and save(exec, request),
-- which answer with the task or nil and a problem, and summary (the two status rows).
-- save adds true when the board may have taken it all the same.
-- The last good question, recipient and drafts stay readable whatever a later
-- read says. Saving needs a last read that succeeded.
return function(ui, options)
  -- Tasks draws its own geometric vocabulary, so it always takes the unicode icon set.
  local function glyph(kind) return ui.glyphs[kind]:text("unicode") end
  local G = ui.glyphs
  local id, task, save = options.id
  -- Why the shown task can't be saved, a changed task that waits for the draft,
  -- and the recipient that the person has seen or confirmed for this draft.
  local problem, changed, seen
  -- A save that got no answer: the version it was for, until a read tells more.
  local unconfirmed
  local header, destination, trouble = ui.status{}, ui.status{}, ui.status{}
  local question = ui.text_view{ scrollbar = true, word_wrap = true }
  local tabs = ui.tabs{ items = {}, height = 1 }
  local rule, write_in = ui.rule{}, ui.rule{ left = { { glyph("pencil") .. " Other", "accent" } } }
  local pages, current, typed = {}
  local form = ui.app{
    body = ui.column{ header, question, destination }, focus = question,
    keys = { F2 = "save", ["\19"] = "save", ["[115;5u"] = "save" },
    shortcuts = ui.edit_shortcuts{ title = "Decision",
      { "Ctrl+S", "Save decision", alias = "F2", short = "Save" },
      { "1, 2, 3…", "Choose an answer by its number" }, { "PgUp / PgDn", "Scroll question" },
      { "Ctrl+R", "Reload questions and keep draft" },
      { "Esc", "Cancel" } },
  }

  local function answer(page)
    if not page.choices then
      if not page.editor.value:find("%S") then return nil, "Write a decision first", "Write an answer" end
      return { text = page.editor.value }
    end
    local selected, value = {}, {}
    for i, option in ipairs(page.spec.options) do
      if page.selected[i] then selected[#selected + 1] = option end
    end
    if #selected > 0 then value.choices = selected end
    if page.selected.other then
      if not page.editor.value:find("%S") then return nil, "Write an answer for Other", "Fill in Other" end
      value.other = page.editor.value
    end
    if not next(value) then return nil, "Choose an option first", "Pick an option" end
    return value
  end

  local function dirty()
    for _, page in ipairs(pages) do
      if next(page.selected) or page.editor.value ~= "" then return true end
    end
  end

  function form:can_reload()
    return not save.pending and not dirty()
  end

  local function make_page(spec)
    local page = { spec = spec, selected = {}, editor = ui.editor{ word_wrap = true } }
    if spec.type == "text" then return page end
    local multiple, items = spec.type == "multiple", {}
    for i, label in ipairs(spec.options) do items[i] = { id = i, label = label } end
    if spec.allow_other then items[#items + 1] = { id = "other", label = "Other (write in)" } end
    -- Numbers align on their dots, so ten or more answers share one column.
    local number = "%" .. #tostring(#items) .. "d. "
    local longest = 0
    for i, option in ipairs(items) do
      option.number = number:format(i)
      longest = math.max(longest, ui.width((option.label:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))))
    end
    -- Selection gutter, number, mark, the longest label and a cell of padding.
    page.fit = 2 + ui.width(items[1].number) + (multiple and 4 or 2) + longest + 1
    page.choices = ui.records{
      items = items, open_on_click = true, wheel_select = true,
      render = function(option, width)
        local checked = page.selected[option.id]
        local mark = multiple and (checked and "[" .. glyph("success") .. "] " or "[ ] ") or (checked and glyph("running") .. " " or glyph("ready") .. " ")
        local indent, rows = ui.width(option.number .. mark), {}
        for i, line in ipairs(ui.wrap_words(option.label, math.max(1, width - indent))) do
          local text = { line, checked and "title" or "text" }
          rows[i] = i == 1 and { { option.number, "muted" }, { mark, checked and "success" or "muted" }, text }
            or { { "", width = indent }, text }
        end
        return rows
      end,
      on_row_click = function(list, option)
        -- A click can uncheck Other. Enter on that row resumes the draft.
        if multiple and option.id == "other" and page.selected.other then
          list:on_open(option)
          return true
        end
      end,
      on_open = function(_, option)
        local key = option.id
        if multiple then page.selected[key] = not page.selected[key] or nil
        else page.selected = { [key] = true } end
        page.writing = key == "other" and page.selected.other
        form.focus = page.writing and page.editor or page.choices
      end,
    }
    -- The list and its rule end near the longest answer. The space beside them
    -- picks nothing, but the wheel still scrolls the list from there.
    local beside = ui.spacer{ focusable = true, handle = function(_, key)
      form.focus = page.writing and page.editor or page.choices
      return (key == "wheel_up" or key == "wheel_down") and page.choices:handle(key) or false
    end }
    page.list = ui.row{ page.choices, beside, hidden = function() return page.choices.hidden end }
    page.heading = ui.row{ rule, ui.spacer{}, height = 1, hidden = function() return rule.hidden end }
    return page
  end

  local function show(index)
    tabs.index, current, typed = index, pages[index], nil
    local spec = current.spec
    local body = ui.column{ header }
    if #pages > 1 then body[#body + 1] = tabs end
    body[#body + 1] = question
    body[#body + 1] = trouble
    body[#body + 1] = destination
    body[#body + 1] = current.heading or rule
    if current.choices then
      body[#body + 1] = current.list
      body[#body + 1] = write_in
    end
    body[#body + 1] = current.editor
    form.body, form.focus = body, current.writing and current.editor or current.choices or current.editor
    current.prompt = { spec.prompt }
    current.compact = { spec.prompt, "", { "#" .. id .. "  " .. (task.title or ""), "title" } }
    if task.description and task.description:find("%S") and task.description ~= spec.prompt then
      local context = { "Task" + G.sep + task.description, "muted" }
      current.prompt[2], current.prompt[3], current.compact[4] = "", context, context
    end
    question.top, question.text = 1, current.prompt
    rule.left = function(width)
      local title = spec.type == "single" and glyph("running") .. " Choose one"
        or spec.type == "multiple" and (width >= 20 and glyph("checked") .. " Choose one or more" or glyph("checked") .. " Pick 1+")
        or glyph("pencil") .. " Your decision"
      return { { title, "accent" } }
    end
    rule.badge = current.choices and function()
      return { { current.choices.index .. "/" .. #current.choices.items, "info" } }
    end or nil
  end
  function tabs:on_change(_, index) show(index) end

  local function at_write_in(self)
    return current and self.focus == current.choices and current.selected.other
      and current.choices:current().id == "other"
  end

  -- A digit picks its answer at once, as Space does. With ten or more answers,
  -- another digit within a second turns 1 into 12 and takes back the first pick.
  local function pick(digit, prior)
    local page, now = current, os.clock()
    local count = #page.choices.items
    local index, before = nil, {}
    if prior and now - prior.at <= 1 then index = prior.index * 10 + tonumber(digit) end
    if index and index <= count then
      page.selected = prior.before
    else
      index = tonumber(digit)
    end
    if index < 1 or index > count then return end
    for key, value in pairs(page.selected) do before[key] = value end
    page.choices:select(index)
    page.choices:handle("open")
    if index * 10 <= count then typed = { index = index, before = before, at = now } end
  end

  function form:selection_value()
    if not current then return end
    if self.focus == current.choices then return current.choices:current().label end
    return current.editor.value
  end

  local waiting = { "Loading question…", "Checking for changes…" }
  -- A narrow pane gets the short words whole rather than half of the long ones.
  local function hint(text, short)
    form.edit_notice = ui.width(text) + 6 <= (form.width or 80) and text or short
    return true
  end

  -- The task tells what became of a save that got no answer.
  local function settle_save(read)
    if not unconfirmed or save.pending or read.fetching or read.stale or read.error then return end
    local version = unconfirmed
    unconfirmed = nil
    if not read.data.destination then
      problem = "Your save may have arrived. This task no longer needs a decision."
    elseif read.data.version == version then hint("Not saved yet" + G.sep + G.key_ctrl + "S Save again", "Not saved yet")
    else hint("The task changed. Check it before you save again", "The task changed") end
  end

  function form:before_frame(width, height)
    -- The question, the answer and the recipient come before a taller key bar.
    self.footer_lines = height < 6 and 1 or height < 8 and 2 or nil
    local read = self:observed("task")
    local reading = read.fetching
    settle_save(read)
    local notice = self.edit_notice
    if not reading and (notice == waiting[1] or notice == waiting[2]) then self.edit_notice = nil end
    local writing = false
    if current then
      if self.focus == current.editor then current.writing = true
      elseif self.focus == current.choices then current.writing = false end
      writing = current.choices and current.writing and current.selected.other
      -- Scrolling a long question or clicking a tab never steals typing focus.
      self.focus = writing and current.editor or current.choices or current.editor
    end
    local hints = {}
    if task and #pages > 1 then
      hints[#hints + 1] = { "Tab", "Next question", short = "Next", action = "tab", priority = 1 }
      for i, page in ipairs(pages) do
        local mark = answer(page) and glyph("success") .. " " or "  "
        local label = width < 16 * #pages and "Q" or "Question "
        tabs.items[i] = { label = mark .. label .. i }
      end
    end
    if current and self.focus == current.choices then
      if at_write_in(self) then hints[#hints + 1] = { "Enter", "Edit Other", short = "Edit", action = "open", priority = 1 } end
      hints[#hints + 1] = { "Space", "Select", "accent", action = "select_option", priority = 1 }
    end
    hints[#hints + 1] = { "Esc", writing and "Back" or "Cancel", "muted", action = "quit" }
    if task then hints[#hints + 1] = { "Ctrl+S", "Save", "success", priority = 0 } end
    hints[#hints + 1] = current and self.focus == current.choices and task
      and { "Ctrl+R", "Refresh", "key", action = "refresh", priority = 2 } or ui.refresh_hint
    self.hints = hints
  end

  function form:on_layout(width, height)
    local multi = #pages > 1
    local choices = current and current.choices
    local other = choices and current.selected.other
    -- Reserve the prompt and answer before spending rows on labels and gaps.
    -- An active write-in must always have a visible cursor, even on a phone.
    tabs.height, tabs.hidden, tabs.disabled = 1, height < 5, not task
    local fixed = multi and not tabs.hidden and 1 or 0
    local reason = unconfirmed and not save.pending and "Save not confirmed" or task and problem
    trouble.hidden = not reason
    if reason then
      local retry = { { unconfirmed and G.key_ctrl + "R Check" or G.key_ctrl + "R Retry", "info" } }
      trouble.left = { { glyph("alert") .. " " .. reason, "warning" } }
      trouble.right = width >= ui.measure(trouble.left) + ui.measure(retry) + 3 and retry or nil
      fixed = fixed + 1
    end
    write_in.hidden = not other or height < 7
    local minimum = other and (write_in.hidden and 2 or 3) or choices and height > 3 and 2 or 1
    -- Who gets the decision matters more than the labels around it.
    destination.hidden = height < fixed + minimum + 2
    fixed = fixed + (destination.hidden and 0 or 1)
    rule.hidden = height < fixed + minimum + 2
    if current and not rule.hidden then fixed = fixed + 1 end
    header.hidden = height < fixed + minimum + 2
    fixed = fixed + (header.hidden and 0 or 1)
    local gaps = fixed + (other and 3 or 1)
    self.body.gap = height >= fixed + gaps + minimum + 2 and 1 or 0
    local available = height - fixed - self.body.gap * gaps
    local limit = math.max(1, math.min(available - minimum, math.floor(available / 2)))
    if task then question.text = header.hidden and current.compact or current.prompt end
    question:prepare(width, limit)
    question.height = math.min(limit, #question.lines)
    if choices then
      current.editor.hidden = not other
      choices.hidden = other and height < 3 and current.writing
      choices.width = math.min(width, current.fit)
      rule.width = math.min(width, math.max(choices.width,
        ui.measure(rule.left(width)) + ui.measure(rule.badge()) + 6))
      current.list.height = other and math.max(1, math.min(#choices.items, available - question.height - minimum + 1)) or nil
    end
    if not task then return end
    -- The question stays, but the status is that of the last good read.
    local latest = self:observed("task").data
    local item = latest and not latest.destination and latest.effective_status and setmetatable(
      { status = latest.status, effective_status = latest.effective_status }, { __index = task }) or task
    options.summary(item, header, destination, width)
  end

  local function same_form(specs)
    if #pages ~= #specs then return false end
    for i, page in ipairs(pages) do
      local a, b = page.spec, specs[i]
      if a.prompt ~= b.prompt or a.type ~= b.type or a.allow_other ~= b.allow_other
        or #(a.options or {}) ~= #(b.options or {}) then return false end
      for j, label in ipairs(a.options or {}) do if label ~= b.options[j] then return false end end
    end
    return true
  end

  local function unavailable(reason)
    header.left = { { glyph("alert") .. " Task #" .. id .. " unavailable", "warning" } }
    question.text = { reason and reason:find("%S") and reason or "Task board unavailable" }
    destination.left = { { glyph("refresh") .. " " .. (G.key_ctrl + "R Retry"), "info" } }
  end

  local function questions(item)
    local specs = item.decision_questions
    if specs == nil then
      local prompt = item.decision_request or (item.user_hold and "You blocked this task. How should it resume?"
        or item.status == "blocked" and "This task is blocked. How should it resume?" or item.description)
      specs = { { type = "text", prompt = prompt } }
    end
    -- A partial or incompatible reply must never be interpreted as a new
    -- free-text question. Leave the draft available for a retry.
    if type(specs) ~= "table" or #specs == 0 then return end
    for _, spec in ipairs(specs) do
      if type(spec) ~= "table" or type(spec.prompt) ~= "string" or not spec.prompt:find("%S") then return end
      if spec.type ~= "text" then
        if spec.type ~= "single" and spec.type ~= "multiple" then return end
        if type(spec.options) ~= "table" or #spec.options == 0 then return end
        for _, label in ipairs(spec.options) do if type(label) ~= "string" or not label:find("%S") then return end end
      end
    end
    return specs
  end

  -- Why a reply can't be decided on, or nil and its questions.
  local function refused(item)
    if item.read_only then return "This board is read-only" end
    if not item.destination then return "This task no longer needs a decision" end
    local specs = questions(item)
    if not specs or not item.version or not item.recipient_version then
      return "Incomplete decision details. Press " .. (G.key_ctrl + "R to retry.")
    end
    return nil, specs
  end

  -- Who gets the decision. A new version or a harness icon is no new recipient.
  local function recipient(item)
    local lead = item.coordinator or {}
    return table.concat({ item.destination, lead.block_id or "", lead.agent or "" }, "\n")
  end

  local function load(item, specs)
    local unchanged = task and same_form(specs)
    task, changed, problem = item, nil, form:observed("task").error
    if not unchanged then
      pages, tabs.items = {}, {}
      for i, spec in ipairs(specs) do pages[i] = make_page(spec) end
    end
    if not dirty() then seen = recipient(item) end
    show(unchanged and tabs.index or 1)
  end

  -- A second question must not cover the first. ⌃R asks again.
  local function ask_to_replace()
    if #form.pages > 0 then return end
    form:confirm("Discard the old answers and load the new questions?", function()
      if changed then load(changed.item, changed.specs)
      else form.edit_notice = "The task changed again. Check it first" end
    end, { danger = true, verb = "Discard" })
  end

  -- Runs when the task or the error of the last read changed.
  local function receive(item, result)
    local specs
    problem, changed = result.error, nil
    if not problem then problem, specs = refused(item) end
    if problem then
      if not task then unavailable(problem) end
    elseif task and not same_form(specs) and dirty() then
      changed, problem = { item = item, specs = specs }, "The questions changed. Your old draft is still here."
      ask_to_replace()
    else load(item, specs) end
  end

  save = form:mutation{
    scope = "tasks",
    run = function(exec, request)
      local saved, reason, lost = options.save(exec, request)
      unconfirmed = not saved and lost and request.version or nil
      return saved, reason
    end,
    -- A failed save may still have reached the board. Reading the task again tells.
    invalidates = function(saved) return saved == nil and { { "tasks" } } or {} end,
    on_success = function() form.closed = true end,
    on_error = function(reason)
      form:notify(nil)
      if not unconfirmed then form.edit_notice = "Not saved" + G.sep + reason end
    end,
  }
  local function too_small() return hint("Enlarge the pane to save", "Too small") end
  local function submit(request)
    form:notify("Saving…", "progress")
    return save:run(request)
  end

  -- The form itself is read again by the shared query.
  function form.on_refresh()
    if changed then ask_to_replace() end
    return changed ~= nil
  end

  function form:on_key(key, data)
    if save.pending then return key ~= "idle" end
    local prior = typed
    if key and key ~= "idle" then typed = nil end
    if key == "quit" and current and current.choices and self.focus == current.editor then
      current.writing, self.focus = false, current.choices
      return true
    end
    if (key == "quit" or key == "close") and dirty() then
      self:confirm("Discard the decision on task #" .. id .. "?", function() self.closed = true end,
        { danger = true, verb = "Discard" })
      return true
    end
    if key == "page_up" or key == "page_down" then return question:handle(key) end
    if key == "tab" or key == "backtab" then
      if task and #pages > 1 then return tabs:handle(key) end
      if current and current.selected.other then
        current.writing = not current.writing
        self.focus = current.writing and current.editor or current.choices
      end
      return true
    end
    if (key == "select_option" or key == "text" and data == " ") and current and self.focus == current.choices then
      return current.choices:handle("open")
    end
    if at_write_in(self) and (key == "open" or key == "text" or key == "insert") then
      current.writing, self.focus = true, current.editor
      return key == "open" or current.editor:handle(key, data)
    end
    if key == "text" and type(data) == "string" and data:find("^%d$") and current and self.focus == current.choices then
      pick(data, prior)
      return true
    end
    if key ~= "save" then return false end
    if self:observed("task").fetching then
      self.edit_notice = waiting[task and 2 or 1]
      return true
    end
    if unconfirmed then self.edit_notice = G.key_ctrl + "R Check the last save first" return true end
    if not task or problem then self.edit_notice = G.key_ctrl + "R Reload the question first" return true end
    local answers = {}
    for i, page in ipairs(pages) do
      local value, missing, short = answer(page)
      if not value then
        if page.selected.other then page.writing = true end
        show(i)
        local message = #pages > 1 and ("Question " .. i) + G.sep + missing or missing
        self.edit_notice = ui.width(message) + 5 <= (self.width or 80) and message or short
        return true
      end
      answers[i] = value
    end
    local request = { op = "decide", id = id, version = task.version, recipient_version = task.recipient_version }
    if task.decision_questions then request.answers = answers else request.description = answers[1].text end
    -- Never send to somebody whom this pane has no room to name.
    if destination.hidden or (self.width or 80) < 14 then return too_small() end
    if recipient(task) == seen then return submit(request) end
    -- The draft was written for someone else. Name the new recipient and ask.
    local asked, row = task, {}
    if (self.height or 24) < 8 then return too_small() end
    options.summary(task, {}, row, math.max(8, math.min(52, (self.width or 80) - 8)))
    self:confirm({ "The recipient changed. Save this decision?", row.left }, function()
      if task ~= asked or problem or self:observed("task").fetching then
        self.edit_notice = "The task changed again. Check it first"
        return
      end
      seen = recipient(task)
      submit(request)
    end, { verb = "Save" })
    return true
  end

  header.left, question.text = { { glyph("time") .. " Loading task #" .. id .. "…", "muted" } }, "Loading question…"
  form:observe("task", { key = options.key, stale = 60,
    fetch = function(exec) return options.read(exec, form) end }, receive)
  return form
end
