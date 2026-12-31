local ui = ...

-- Shared reads and ordered writes. A query is a keyed value with one fetch,
-- one cached answer and any number of observers. Components ask for it while
-- drawing (ui.query), page models by name (page:observe). A mutation is a
-- write that is never cancelled or repeated. See "Data" in README.md.
ui.query_defaults = {
  stale = 0, keep = 300, retry = 0, slots = 6,
  rest = 5,        -- leave a fresh failure or a briefly covered page alone
  grace = 0.15,    -- a scheduled poll shows as work only when it takes longer
  backoff = 300,   -- the longest interval after repeated failures
  timeout = 60,    -- for a command without a limit of its own, so nothing hangs
  limit = 500,     -- answers kept without an observer
}
local defaults = ui.query_defaults

-- Keys ------------------------------------------------------------------------

-- Tag and measure every part, so { "a", 1 } never meets { "a", "1" } or { "a1" }.
local encode_list
local function encode(value, depth)
  local kind = type(value)
  if kind == "string" then return "s" .. #value .. ":" .. value end
  if kind == "number" then
    -- Where Lua has integers, a large one has more digits than a float.
    local to_integer = rawget(math, "tointeger")
    local whole = to_integer and to_integer(value)
    return whole and ("n%d;"):format(whole) or ("n%.17g;"):format(value)
  end
  if kind == "boolean" then return value and "t" or "f" end
  assert(kind == "table" and depth < 8, "A query key holds strings, numbers, booleans and lists")
  return "{" .. table.concat(encode_list(value, depth + 1)) .. "}"
end

-- With as many keys as there are, 1 to count leaves no room for a gap or a name.
-- The length operator may count across a gap.
function encode_list(list, depth)
  local parts, count = {}, 0
  for _ in pairs(list) do count = count + 1 end
  for i = 1, count do
    assert(list[i] ~= nil, "A query key list has no gaps or names")
    parts[i] = encode(list[i], depth)
  end
  return parts
end

local function key_parts(key)
  assert(key ~= nil, "A query needs a key")
  if type(key) ~= "table" then key = { key } end
  assert(next(key) ~= nil, "A query needs a key")
  return encode_list(key, 1)
end

-- The key as one text, to compare two of them.
function ui.key_id(key) return table.concat(key_parts(key)) end

local function matches(entry, prefix)
  for i, part in ipairs(prefix) do
    if entry.parts[i] ~= part then return false end
  end
  return true
end

local function same(a, b, depth)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" or depth > 30 then return false end
  for k, v in pairs(a) do
    if not same(v, b[k], depth + 1) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

-- Sets ------------------------------------------------------------------------

-- Rex holds on to every key that a table has ever had, with all it refers to, and
-- walks past the deleted ones. So a page, an observer or an answer is never a key
-- here. A set is a list, and each member knows its place in it.
local function put(set, item, place)
  if item[place] then return end
  set[#set + 1] = item
  item[place] = #set
end

local function drop(set, item, place)
  local at, count = item[place], #set
  if not at then return end
  set[at], set[count][place] = set[count], at
  -- Rex also keeps what the last slot had when it shrinks a list.
  set[count], item[place] = false, nil
  table.remove(set)
end

-- Cache -----------------------------------------------------------------------

local client = {}
local clients = {}

-- One cache for each Rex host table. Tests get their own with a fake host.
function ui.queries(host)
  host = host or rex or ui
  if not clients[host] then
    clients[host] = ui.widget({
      host = host, entries = {}, due = {}, fetching = {}, finished = {}, failures = {},
      scopes = {}, saves = 0, sequence = 0, swept = 0, forgotten = 0, room = 0,
      jobs = ui.effects(host), writer = ui.effects(host),
    }, client)
  end
  return clients[host]
end

local function client_of(page) return clients[page.host or rex or ui] end

-- The time of the last pass, so a drawing and the loop share one clock.
function client:now() return self.time or os.clock() end

-- The keys of forgotten entries are only text, but a walk passes them all. Start a
-- new table once they outnumber what was left at the last one.
function client:forget(hash)
  self.entries[hash], self.forgotten = nil, self.forgotten + 1
  if self.forgotten <= math.max(self.room, 64) then return end
  local kept, count = {}, 0
  for name, entry in pairs(self.entries) do kept[name], count = entry, count + 1 end
  self.entries, self.room, self.forgotten = kept, count, 0
end

-- An answer nobody observes expires after the longest keep asked for it.
function client:live(hash)
  local entry = self.entries[hash]
  if entry and #entry.observers == 0 and self:now() - entry.idle >= (entry.keep or defaults.keep) then
    self:forget(hash)
    return
  end
  return entry
end

function client:entry(key)
  local parts = key_parts(key)
  local hash = table.concat(parts)
  local entry = self:live(hash)
  if not entry then
    entry = { key = key, parts = parts, hash = hash, observers = {}, failures = 0, idle = self:now() }
    self.entries[hash] = entry
  end
  return entry
end

local function age(entry, now) return entry.at and now - entry.at or math.huge end
local function is_stale(entry, seconds, now)
  return not entry.has or entry.invalid or entry.error ~= nil or age(entry, now) >= seconds
end

-- The observer that lends its fetch, or nil when nobody wants one.
local function reader_of(entry)
  local found
  for _, observer in ipairs(entry.observers) do
    if observer.enabled and (not found or observer.order < found.order) then found = observer end
  end
  return found
end

-- fetching and stale change without new data. Reading one of them asks for a
-- redraw when a fetch starts or ends. Reading a fresh answer's stale also asks
-- for one when the shortest age read has passed. Other pages stay still.
local function snapshot(entry, def, now, observer)
  local limit = def.stale or defaults.stale
  local fetching = entry.due ~= nil or entry.fetch ~= nil and not entry.fetch.waiting
  local flags = { fetching = fetching, stale = is_stale(entry, limit, now) or false }
  local result = setmetatable({
    status = entry.error and "failed" or entry.has and "ready" or "loading",
    error = entry.error, updated = entry.updated,
  }, { __index = function(_, name)
    if flags[name] ~= nil and observer then
      observer.tracks = true
      if name == "stale" and not flags.stale then
        observer.fresh_for = math.min(observer.fresh_for or math.huge, limit)
      end
    end
    return flags[name]
  end })
  local previous = observer and observer.previous
  if entry.has then
    result.data = entry.data
    if def.select then result.data = def.select(entry.data) end
  elseif previous and not entry.error then
    result.data, result.previous = previous.data, true
  elseif def.placeholder ~= nil then
    result.data, result.placeholder = def.placeholder, true
  end
  return result
end

function client:cancel_fetch(entry)
  entry.due = nil
  drop(self.due, entry, "due_at")
  if not entry.fetch then return end
  entry.fetch = nil
  drop(self.fetching, entry, "fetch_at")
  self.jobs:cancel_named(entry.hash)
end

-- Ask for a fetch. A request while one runs joins it. One that only waits for
-- news has no answer to share, so a request that is not a poll replaces it.
function client:request(entry, at, quiet)
  if entry.fetch and entry.fetch.waiting and not quiet then self:cancel_fetch(entry) end
  if entry.fetch then
    if not quiet then entry.fetch.quiet = false end
    return
  end
  if not entry.due then
    self.sequence = self.sequence + 1
    entry.order, entry.quiet, entry.attempt = self.sequence, quiet, 0
  else
    entry.quiet = entry.quiet and quiet
  end
  entry.due = math.min(entry.due or math.huge, at or -math.huge)
  put(self.due, entry, "due_at")
end

local function redraw_flags(entry)
  for _, observer in ipairs(entry.observers) do
    if observer.tracks then observer.page.needs_frame = true end
  end
end

-- Tell every page that shows the entry. Callbacks may add or drop observers. A
-- page that is not open, such as another tab, hears of it when it is shown.
function client:publish(entry, changed, pulse)
  local observers = {}
  for i, observer in ipairs(entry.observers) do observers[i] = observer end
  table.sort(observers, function(a, b) return a.order < b.order end)
  for _, observer in ipairs(observers) do
    if observer.place then
      local page = observer.page
      page.needs_frame = true
      if self.pages and not self.pages[page] then
        observer.held = true
      else
        if changed and pulse and observer.def.pulse ~= false and page.pulse then page:pulse() end
        self:deliver(observer)
      end
    end
  end
end

-- on_change runs when what this observer sees changed, not on every fetch.
function client:deliver(observer)
  local entry = observer.entry
  if not entry.has and not entry.error then return end
  observer.previous, observer.held = nil, nil
  if not observer.on_change then return end
  local result = snapshot(entry, observer.def, self:now(), observer)
  if observer.delivered and observer.error == result.error
    and same(observer.data, result.data, 0) then return end
  observer.delivered, observer.data, observer.error = true, result.data, result.error
  observer.on_change(result.data, result)
end

function client:get(key)
  local entry = self:live(table.concat(key_parts(key)))
  if entry and entry.has then return entry.data end
end

-- Write a value that is known to be right, such as the reply to a save. An
-- older read that is still running must not replace it, so it starts again.
function client:set(key, value)
  local entry = self:entry(key)
  if type(value) == "function" then value = value(entry.data) end
  if value == nil then return end
  local reading = entry.fetch ~= nil or entry.due ~= nil
  self:cancel_fetch(entry)
  local changed = not entry.has or not same(entry.data, value, 0)
  if changed then entry.data = value end
  local failed = entry.error ~= nil
  entry.has, entry.at, entry.updated = true, self:now(), os.time()
  entry.error, entry.failed_at, entry.failures, entry.invalid = nil, nil, 0, reading or nil
  if reading and reader_of(entry) then self:request(entry) end
  if changed or failed then self:publish(entry, changed) else redraw_flags(entry) end
  return value
end

local function watched(self, entry)
  if not reader_of(entry) then return false end
  if not self.pages then return true end
  for _, observer in ipairs(entry.observers) do
    if observer.enabled and self.pages[observer.page] then return true end
  end
  return false
end

-- Mark answers as outdated. What an open page observes is read again now, and
-- a read that started before the change starts again.
function client:invalidate(prefix)
  local parts, count = key_parts(prefix), 0
  for _, entry in pairs(self.entries) do
    if matches(entry, parts) then
      count = count + 1
      entry.invalid = true
      self:cancel_fetch(entry)
      if watched(self, entry) then self:request(entry) end
    end
  end
  return count
end

-- Observers -------------------------------------------------------------------

function client:attach(observer, entry)
  local def, now = observer.def, self:now()
  self.sequence = self.sequence + 1
  observer.order, observer.entry, observer.client = self.sequence, entry, self
  observer.enabled = def.enabled ~= false
  put(entry.observers, observer, "place")
  entry.keep = math.max(entry.keep or 0, def.keep or defaults.keep)
  self:want(observer, 0, now)
end

-- Read what this observer finds outdated, except right after a failure.
function client:want(observer, rest, now)
  local entry = observer.entry
  if not observer.enabled or entry.fetch or entry.due then return end
  if entry.failed_at and now - entry.failed_at < defaults.rest then return end
  if not entry.has or entry.invalid or entry.error
    or age(entry, now) >= math.max(rest, observer.def.stale or defaults.stale) then self:request(entry) end
end

function client:detach(observer)
  local entry = observer.entry
  drop(entry.observers, observer, "place")
  if not reader_of(entry) then self:cancel_fetch(entry) end
  if #entry.observers > 0 then return end
  entry.idle = self:now()
  if entry.keep == 0 and self.entries[entry.hash] == entry then self:forget(entry.hash) end
end

local function check(def)
  assert(type(def) == "table" and def.key ~= nil, "A query needs a key")
  assert(type(def.fetch) == "function" or def.enabled == false, "A query needs a fetch function")
end

-- Read a query while drawing. Never runs a command. The page being drawn
-- observes it for as long as each of its frames asks again.
function ui.query(def)
  check(def)
  local page = ui.drawing
  local cache = ui.queries(page and page.host)
  if not page then
    local entry = cache:live(table.concat(key_parts(def.key)))
    return snapshot(entry or {}, def, cache:now())
  end
  local entry = cache:entry(def.key)
  page.drawn_queries = page.drawn_queries or {}
  local observer = page.drawn_queries[entry.hash]
  if observer and observer.entry ~= entry then observer = nil end
  if not observer then
    observer = { page = page, def = def, every = def.every, pass = page.query_pass }
    page.drawn_queries[entry.hash] = observer
    cache:attach(observer, entry)
  elseif observer.pass ~= page.query_pass then
    -- The first caller of each frame sets the terms. Later ones can only ask for more.
    local enabled = def.enabled ~= false
    observer.def, observer.every, observer.pass, observer.fresh_for = def, def.every, page.query_pass, nil
    if enabled ~= observer.enabled then
      observer.enabled = enabled
      if enabled then cache:want(observer, 0, cache:now()) end
    end
  else
    if def.every and (not observer.every or def.every < observer.every) then observer.every = def.every end
    if def.enabled ~= false and not observer.enabled then
      observer.def, observer.enabled = def, true
      cache:want(observer, 0, cache:now())
    end
  end
  return snapshot(entry, def, cache:now(), observer)
end

function ui.begin_queries(page)
  local previous = ui.drawing
  page.query_pass = (page.query_pass or 0) + 1
  ui.drawing = page
  for _, observer in pairs(page.observers or {}) do observer.fresh_for = nil end
  return previous ~= page and previous or nil
end

-- A failed frame did not hear every reader, so it drops none.
function ui.end_queries(page, previous, failed)
  ui.drawing = previous
  if failed then return end
  local kept, dropped = {}, false
  for hash, observer in pairs(page.drawn_queries or {}) do
    if observer.pass == page.query_pass then kept[hash] = observer end
    if not kept[hash] then
      dropped = true
      observer.client:detach(observer)
    elseif not observer.enabled and not reader_of(observer.entry) then
      -- Decided once every caller of this frame has been heard.
      observer.client:cancel_fetch(observer.entry)
    end
  end
  if dropped then page.drawn_queries = kept end
end

function ui.observed(page, name)
  local observer = page.observers and page.observers[name]
  if observer then return snapshot(observer.entry, observer.def, observer.client:now(), observer) end
end

function ui.unobserve(page, name)
  local observer = page.observers and page.observers[name]
  if not observer then return end
  page.observers = ui.without(page.observers, name)
  observer.client:detach(observer)
end

-- A page model's own query. The name owns one key at a time.
function ui.observe(page, name, def, on_change)
  check(def)
  local cache = ui.queries(page.host)
  local entry = cache:entry(def.key)
  local old = page.observers and page.observers[name]
  if old and old.entry == entry then
    old.def, old.every, old.on_change = def, def.every, on_change or old.on_change
    local enabled = def.enabled ~= false
    if enabled ~= old.enabled then
      old.enabled = enabled
      if enabled then cache:want(old, 0, cache:now())
      elseif not reader_of(entry) then cache:cancel_fetch(entry) end
    end
    return ui.observed(page, name)
  end
  local observer = { page = page, def = def, every = def.every, on_change = on_change }
  if old and def.previous then
    local seen = ui.observed(page, name)
    if seen.data ~= nil then observer.previous = { data = seen.data } end
  end
  -- Join before leaving, so a shared fetch is not stopped in between.
  cache:attach(observer, entry)
  if old then old.client:detach(old) end
  page.observers = page.observers or {}
  page.observers[name] = observer
  cache:deliver(observer)
  return ui.observed(page, name)
end

local function each_observer(page, visit)
  local all = {}
  for _, observer in pairs(page.observers or {}) do all[#all + 1] = observer end
  for _, observer in pairs(page.drawn_queries or {}) do all[#all + 1] = observer end
  for _, observer in ipairs(all) do visit(observer) end
  return #all > 0
end

function ui.release_queries(page)
  each_observer(page, function(observer) observer.client:detach(observer) end)
  page.observers, page.drawn_queries = nil, nil
end

-- Ctrl+R reads everything the page observes, fresh or not. With a name only
-- what the page observes under it. With quiet it is a poll, as for a watcher: no
-- work until it takes long, and a read that is on its way is enough.
function ui.refetch(page, name, opts)
  local quiet = opts and opts.quiet or nil
  local function ask(observer)
    if not observer.enabled then return end
    if not quiet then observer.entry.failed_at = nil end
    observer.client:request(observer.entry, nil, quiet)
  end
  if name == nil then return each_observer(page, ask) end
  local observer = page.observers and page.observers[name]
  if observer then ask(observer) end
  return observer ~= nil
end

-- For code that paces its own requests: whether a read of the query under this
-- name is asked for or on its way, and when the last one ended, well or not, by
-- the clock of the passes. nil when the page observes nothing under it. Unlike
-- page:observed it asks for no redraw.
function ui.read_state(page, name)
  local observer = page.observers and page.observers[name]
  if not observer then return end
  local entry = observer.entry
  local ended = math.max(entry.at or -math.huge, entry.failed_at or -math.huge)
  return { reading = entry.due ~= nil or entry.fetch ~= nil and not entry.fetch.waiting,
    ended = ended > -math.huge and ended or nil }
end

-- Whether a page has something that Ctrl+R reads again. A drawn query with
-- refresh = false, such as the icon of an agent, is no reason to offer it.
function ui.refreshable(page)
  if page.on_refresh or page.observers then return true end
  for _, observer in pairs(page.drawn_queries or {}) do
    if observer.enabled and observer.def.refresh ~= false then return true end
  end
  return false
end

-- True while a page model waits for its first answer.
function ui.first_load(page)
  for _, observer in pairs(page.observers or {}) do
    local entry = observer.entry
    if not entry.has and not entry.error and not observer.previous and (entry.fetch or entry.due) then return true end
  end
  return false
end

-- Fetching --------------------------------------------------------------------

-- A hung command would hold its slot, its scope and a closing viewer for ever.
local function limited(exec)
  return function(argv, options)
    if options and options.timeout then return exec(argv, options) end
    local copy = { timeout = defaults.timeout }
    for name, value in pairs(options or {}) do copy[name] = value end
    return exec(argv, copy)
  end
end

function client:start(entry, now)
  local observer = reader_of(entry)
  entry.due = nil
  drop(self.due, entry, "due_at")
  if not observer then return end
  local fetch = { quiet = entry.quiet, started = now, def = observer.def, entry = entry }
  entry.fetch = fetch
  put(self.fetching, entry, "fetch_at")
  local context = { key = entry.key, data = entry.data, host = self.host }
  -- The next request is held open until there is news: no work and no slot.
  function context.wait()
    if entry.fetch ~= fetch then return end
    fetch.waiting, fetch.quiet = true, true
    redraw_flags(entry)
  end
  local function finish(data, err)
    if entry.fetch ~= fetch then return end
    fetch.data, fetch.error = data, err
    self.finished[#self.finished + 1] = fetch
  end
  redraw_flags(entry)
  self.jobs:effect(entry.hash, function(exec)
    finish(fetch.def.fetch(limited(exec), context))
    return false
  end, { quiet = true, on_error = function(err) finish(nil, err or "Read failed") end })
end

-- Settle outside the fetch's coroutine, so a callback may start its own jobs.
function client:settle(now)
  local finished = self.finished
  if #finished == 0 then return false end
  self.finished = {}
  for _, fetch in ipairs(finished) do
    local entry, def = fetch.entry, fetch.def
    if entry.fetch == fetch then
      entry.fetch = nil
      drop(self.fetching, entry, "fetch_at")
      redraw_flags(entry)
      if fetch.data ~= nil then
        local changed = not entry.has or not same(entry.data, fetch.data, 0)
        local visible = changed or entry.error ~= nil
        if changed then entry.data = fetch.data end
        entry.has, entry.at, entry.updated = true, now, os.time()
        entry.error, entry.failed_at, entry.failures, entry.invalid = nil, nil, 0, nil
        if visible then self:publish(entry, changed, fetch.quiet) end
      elseif entry.attempt < (def.retry or defaults.retry) then
        entry.attempt = entry.attempt + 1
        entry.due = now + 2 ^ (entry.attempt - 1)
        put(self.due, entry, "due_at")
      else
        local message = tostring(fetch.error or "No data")
        local visible = entry.error ~= message
        entry.error, entry.failed_at, entry.failures = message, now, entry.failures + 1
        if visible then self:publish(entry, false) end
      end
    end
  end
  return true
end

local function by_urgency(a, b)
  local first, second = a.quiet or false, b.quiet or false
  if first ~= second then return second end
  return a.order < b.order
end

function client:start_due(now)
  local free, ready = defaults.slots, {}
  for _, entry in ipairs(self.fetching) do
    if not entry.fetch.waiting then free = free - 1 end
  end
  if free <= 0 then return end
  for _, entry in ipairs(self.due) do
    if now >= entry.due then ready[#ready + 1] = entry end
  end
  table.sort(ready, by_urgency)
  for i = 1, math.min(free, #ready) do self:start(ready[i], now) end
end

-- The interval of an observer. One without its own may still ask for more
-- attempts after a failure, unless that one is not worth repeating.
local function interval_of(observer)
  local failed, recover = observer.entry.error, observer.def.recover
  if observer.every or not failed then return observer.every end
  if type(recover) == "function" then return recover(failed) end
  return recover
end

-- Only the visible page keeps its queries fresh. It catches up when it returns.
function client:schedule(now, page)
  local returned = self.visible ~= page
  self.visible = page
  each_observer(page, function(observer)
    if observer.client ~= self then return end
    local entry = observer.entry
    if observer.held and observer.place then self:deliver(observer) end
    if observer.fresh_for and is_stale(entry, observer.fresh_for, now) then
      observer.fresh_for, page.needs_frame = nil, true
    end
    if not observer.enabled then return end
    local every = interval_of(observer)
    -- Coming back is no reason to repeat what recover gave up.
    local given_up = entry.error and observer.def.recover and not every
    if returned and not given_up then self:want(observer, defaults.rest, now) end
    if entry.fetch or entry.due then return end
    if not every then return end
    local state = ui.refresh_presence(page, now)
    if now - state.input < ui.refresh_defaults.defer then return end
    local def = observer.def
    local interval = ui.refresh_interval(page, now, { every = every, idle_every = def.idle_every,
      hidden_every = def.hidden_every, idle_after = def.idle_after })
    if entry.failures > 0 then
      -- Without an interval, as for a request that waits for news, start at 1 s.
      local pause = math.max(interval, 1) * 2 ^ math.min(entry.failures, 20)
      interval = math.max(interval, math.min(defaults.backoff, pause))
    end
    if now - math.max(entry.at or -math.huge, entry.failed_at or -math.huge) >= interval then
      self:request(entry, nil, true)
    end
  end)
end

function client:sweep(now)
  if now - self.swept < 30 then return end
  self.swept = now
  local idle = {}
  for hash, entry in pairs(self.entries) do
    if #entry.observers == 0 and self:live(hash) then idle[#idle + 1] = entry end
  end
  table.sort(idle, function(a, b) return a.idle < b.idle end)
  for i = 1, #idle - defaults.limit do self:forget(idle[i].hash) end
end

-- One pass: collect answers, then start what is due. page is the visible page
-- and pages the set of all open ones. Returns whether the page has to redraw.
function client:poll(now, page, pages)
  now = now or os.clock()
  self.time, self.pages = now, pages
  self.writer:poll_named(now)
  self:settle_writes()
  self.jobs:poll_named(now)
  self:settle(now)
  if page then self:schedule(now, page) end
  self:start_writes()
  self:start_due(now)
  -- A host without background commands has answered already.
  if self:settle_writes() then self:start_due(now) end
  self:settle(now)
  self:sweep(now)
  return page ~= nil and page.needs_frame == true
end

function client:work(now, items)
  for _, entry in ipairs(self.fetching) do
    local fetch = entry.fetch
    if not fetch.waiting and (not fetch.quiet or now - fetch.started >= defaults.grace) then
      items[#items + 1] = { kind = "query", key = entry.key }
    end
  end
  for _, entry in ipairs(self.due) do
    if not entry.quiet then items[#items + 1] = { kind = "query", key = entry.key } end
  end
  for _, queue in ipairs(self.scopes) do
    for _, save in ipairs(queue) do items[#items + 1] = { kind = "mutation", key = save.mutation.scope } end
  end
end

function ui.query_work(page, now, items)
  local cache = client_of(page)
  if cache then cache:work(now, items) end
end

-- Mutations -------------------------------------------------------------------

local mutation = {}

-- run(exec, input) returns an answer, or nil and an error. Writes of one scope
-- run in the order they were asked for.
function ui.mutation(page, def)
  assert(type(def.run) == "function", "A mutation needs a run function")
  local save = ui.widget({ page = page, def = def, pending = false, waiting = 0 }, mutation)
  save.scope = def.scope or save
  return save
end

function mutation:run(input)
  local cache = ui.queries(self.page.host)
  local save = { mutation = self, input = input }
  self.waiting, self.pending, self.error = self.waiting + 1, true, nil
  -- The scope may be the mutation itself, which knows its page.
  local queue
  for _, open in ipairs(cache.scopes) do if open.scope == self.scope then queue = open end end
  if not queue then
    queue = { scope = self.scope }
    cache.scopes[#cache.scopes + 1] = queue
  end
  queue[#queue + 1] = save
  cache.saves = cache.saves + 1
  self.page.needs_frame = true
  return true
end

function client:start_writes()
  -- Collect first: a run may ask for another write, which adds a scope.
  local due = {}
  for _, queue in ipairs(self.scopes) do
    if not queue[1].started then due[#due + 1] = { scope = queue.scope, save = queue[1] } end
  end
  for _, item in ipairs(due) do
    local save = item.save
    save.started = true
    local function finish(data, err) save.finished, save.data, save.error = true, data, err end
    self.writer:effect(item.scope, function(exec)
      finish(save.mutation.def.run(limited(exec), save.input))
      return false
    end, { quiet = true, on_error = function(err) finish(nil, err or "Save failed") end })
  end
end

function client:settle_writes()
  local finished, open = {}, {}
  for _, queue in ipairs(self.scopes) do
    if queue[1].finished then finished[#finished + 1] = table.remove(queue, 1) end
    if #queue > 0 then open[#open + 1] = queue end
  end
  if #finished > 0 then self.scopes = open end
  for _, save in ipairs(finished) do
    -- As for a fetch, nil without an error is a failure. false is an answer.
    if save.data == nil and save.error == nil then save.error = "No answer" end
    local owner, def, failed = save.mutation, save.mutation.def, save.error ~= nil
    self.saves = self.saves - 1
    owner.waiting = owner.waiting - 1
    owner.pending = owner.waiting > 0
    owner.data, owner.error = save.data, failed and tostring(save.error) or nil
    -- After a failure too: the write may have been applied in part.
    for _, prefix in ipairs(ui.resolve_invalidates(def.invalidates, save.data, save.input)) do
      self:invalidate(prefix)
    end
    owner.page.needs_frame = true
    if failed then
      self.failures[#self.failures + 1] = { text = owner.error, handled = def.on_error ~= nil }
      if def.on_error then def.on_error(owner.error, save.input) end
    elseif def.on_success then def.on_success(save.data, save.input) end
  end
  return #finished > 0
end

function ui.resolve_invalidates(invalidates, ...)
  if type(invalidates) == "function" then invalidates = invalidates(...) end
  return invalidates or {}
end

-- Writes that were asked for and have not ended. The run loop stays open for
-- them. The second result says what they do, for a viewer that is closing: the
-- closing text of a mutation, unless a real save is among them.
function ui.saving(page)
  local cache = client_of(page)
  if not cache or cache.saves == 0 then return false end
  local text
  for _, queue in ipairs(cache.scopes) do
    for _, save in ipairs(queue) do
      local closing = save.mutation.def.closing
      if not closing then return true, "Saving…" end
      text = closing
    end
  end
  return true, text or "Saving…"
end

function ui.poll_queries(page, now, visible, pages)
  local cache = client_of(page)
  if not cache then return false end
  local dirty = cache:poll(now, visible, pages)
  local failures = cache.failures
  if #failures > 0 then cache.failures = {} end
  return dirty, failures
end

-- Stop reading and finish every write. It blocks only when the terminal is
-- already gone, since the run loop waits for writes before it ends.
function ui.close_queries(page)
  local cache = client_of(page)
  if not cache then return end
  while cache.saves > 0 do
    cache:settle_writes()
    cache:start_writes()
    for _, queue in ipairs(cache.scopes) do cache.writer:finish_named(queue.scope) end
  end
  for _, set in ipairs({ cache.fetching, cache.due }) do
    while set[1] do cache:cancel_fetch(set[1]) end
  end
  cache.visible, cache.pages = nil, nil
end
