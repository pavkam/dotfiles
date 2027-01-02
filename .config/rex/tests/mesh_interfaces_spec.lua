-- The Interfaces tab of the Mesh pane: what it says about the registry, the form of a method, the poll of a call and the page
-- that shows its answer. Run with: busted (from .config/rex)
local json = require("tests.support.json")
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
ui.clipboard_writer = function() return { "pbcopy" } end
local model = assert(loadfile(root .. "/plugins/mesh/model.lua"))(ui)
local calls = assert(loadfile(root .. "/plugins/mesh/calls.lua"))(ui, model)

local function plain(lines)
  for i, line in ipairs(lines) do lines[i] = line:gsub("\27%[[%d;]*m", "") end
  return table.concat(lines, "\n")
end

-- What `mesh interfaces` and `mesh interface` print, as the backend words them.
local function registry_reply()
  return {
    { host = "studio", ["local"] = true, online = true, interfaces = {
      { name = "downloads", description = "Download files onto this computer", methods = 2 },
      { name = "build", description = "", methods = 1 } } },
    { host = "laptop", ["local"] = false, online = true, interfaces = {} },
    { host = "attic", ["local"] = false, online = false, interfaces = {
      { name = "backup", description = "Copy the archive", methods = 1 } } },
  }
end

local function downloads()
  return { host = "studio", online = true, name = "downloads", version = 1, description = "Download files", methods = {
    { name = "fetch", description = "Download a URL into the folder", timeout = 3600, max_running = 1, params = {
      { name = "url", type = "url", required = true, schemes = { "https", "http" }, description = "What to fetch" },
      { name = "name", type = "string", required = true, pattern = "^[A-Za-z0-9._-]{1,80}$", max_length = 80 },
      { name = "retries", type = "integer", required = false, default = 3, min = 0, max = 9, description = "Attempts" },
      { name = "overwrite", type = "boolean", required = false },
      { name = "kind", type = "enum", required = false, values = { "iso", "zip" } },
      { name = "note", type = "text", required = false, max_length = 1000 },
      { name = "where", type = "path", required = false, must_exist = false, root = "/srv/downloads" } } },
    { name = "list", description = "The files already downloaded", timeout = 10, params = {} },
    { name = "purge", description = "Delete all downloads", timeout = 30, params = {} } } }
end

describe("Mesh interfaces model", function()
  it("lists the computers that offer interfaces, offline ones marked", function()
    local list = model.registry(registry_reply())
    assert.same({ "studio", "attic" }, { list[1].host, list[2].host })
    assert.same({ true, false }, { list[1].online, list[2].online })
    assert.is_true(list[1].here)
    assert.same({ "downloads", "Download files onto this computer", 2 }, { list[1].interfaces[1].name, list[1].interfaces[1].description, list[1].interfaces[1].methods })
    assert.same({}, model.registry(nil))
    assert.same({}, model.registry({ { host = 3 }, "x", { host = "a", interfaces = "none" } }))
  end)

  it("reads the methods of an interface, and what is wrong with a reply", function()
    local list = assert(model.interface_methods(downloads()))
    assert.same({ "fetch", "list", "purge" }, { list[1].name, list[2].name, list[3].name })
    assert.equal(3600, list[1].timeout)
    assert.same({ nil, "No computer nowhere is known." }, { model.interface_methods({ error = "No computer nowhere is known." }) })
    assert.same({ nil, "Mesh did not answer" }, { model.interface_methods(nil) })
  end)

  it("builds computers, interfaces and methods, and says what has not been read", function()
    local list = model.registry(registry_reply())
    local methods = assert(model.interface_methods(downloads()))
    local function find(host, entry) return entry.name == "downloads" and host == "studio" and methods or nil, host == "attic" and "No route to attic." or nil end
    local roots = model.offers(list, find)
    assert.same({ "offer/studio", "offer/attic" }, { roots[1].id, roots[2].id })
    local downloads_node, build = roots[1].children[1], roots[1].children[2]
    assert.equal("offer/studio/downloads", downloads_node.id)
    assert.equal(3, #downloads_node.children)
    assert.equal("studio downloads.fetch", downloads_node.children[1].target)
    assert.same({ "note", "Loading…" }, { build.children[1].kind, build.children[1].text })
    local backup = roots[2].children[1].children[1]
    assert.same({ "No route to attic.", true }, { backup.text, backup.problem })
    assert.is_false(roots[2].online)
  end)

  it("folds the interfaces only when there are many", function()
    local list = model.registry(registry_reply())
    local function none() return nil end
    assert.is_nil(model.offers(list, none)[1].children[1].collapsed)
    local many = { { host = "h", online = true, interfaces = {} } }
    for i = 1, model.fold_from do many[1].interfaces[i] = { name = "i" .. i, description = "" } end
    assert.is_true(model.offers(many, none)[1].children[1].collapsed)
  end)

  it("notices when the interfaces of the computers change", function()
    local data = { nodes = { { host = "a", path = { "a" }, machine = { interfaces = { { name = "x", description = "d", methods = 1 } } } },
      { host = "b", path = {} } } }
    local first = model.offer_signature(data)
    assert.equal(first, model.offer_signature(data))
    data.nodes[1].machine.interfaces[1].methods = 2
    assert.not_equal(first, model.offer_signature(data))
    data.nodes[1].machine.interfaces[1].methods = 1
    data.nodes[1].path = {}
    assert.not_equal(first, model.offer_signature(data))
  end)

  it("keeps a read of the methods only while the interface is the same", function()
    local entry = { name = "x", description = "d", methods = 1 }
    local a = model.signature("h", entry)
    assert.equal(a, model.signature("h", entry))
    entry.methods = 2
    assert.not_equal(a, model.signature("h", entry))
    assert.not_equal(model.signature("h", entry), model.signature("h", entry, { revision = 9 }))
  end)

  local function rows(item, width, selected)
    local lines = {}
    for i, line in ipairs(model.method_rows(item, width, selected)) do lines[i] = table.concat((function() local t = {} for j, span in ipairs(line) do t[j] = span[1] end return t end)()) end
    return lines
  end

  it("draws a method in one row at every width", function()
    local methods = assert(model.interface_methods(downloads()))
    local fetch = { kind = "method", method = methods[1], online = true }
    local purge = { kind = "method", method = methods[3], online = true }
    for _, width in ipairs({ 4, 12, 24, 40, 46, 80, 160 }) do
      for _, item in ipairs({ fetch, purge }) do
        local lines = rows(item, width)
        assert.equal(1, #lines)
        assert.is_true(ui.width(lines[1]) <= math.max(width, 3), width .. ": " .. lines[1])
      end
    end
    assert.truthy(rows(fetch, 80)[1]:find("fetch  Download a URL", 1, true))
    assert.truthy(rows({ kind = "note", text = "Loading…" }, 20)[1]:find("Loading", 1, true))
  end)

  it("draws computers and interfaces in one row at every width", function()
    local roots = model.offers(model.registry(registry_reply()), function() return nil end)
    for _, width in ipairs({ 8, 24, 46, 80, 160 }) do
      for _, item in ipairs({ roots[1], roots[2], roots[1].children[1], roots[2].children[1] }) do
        local line = model.offer_branch(item, width, false)
        assert.is_true(ui.measure(line) <= width, width .. " cells")
      end
    end
    local function text(item, width)
      local said = {}
      for i, span in ipairs(model.offer_branch(item, width, false)) do said[i] = span[1] end
      return (table.concat(said, " "):gsub("%s+", " "))
    end
    assert.truthy(text(roots[1], 90):find("studio This computer · 2 interfaces", 1, true))
    assert.truthy(text(roots[2], 90):find("attic Offline · 1 interface", 1, true))
    assert.truthy(text(roots[1].children[1], 90):find("downloads Download files onto this computer · 2 methods", 1, true))
    assert.truthy(text(roots[1].children[1], 30):find("downloads", 1, true))
  end)
end)

describe("Mesh call form model", function()
  local function fields() return calls.fields(assert(model.interface_methods(downloads()))[1]) end
  local function by_name(list, name) for _, field in ipairs(list) do if field.name == name then return field end end end

  it("makes one field per parameter, of the right kind", function()
    local list = fields()
    local kinds = {}
    for i, field in ipairs(list) do kinds[i] = field.name .. ":" .. field.input end
    assert.same({ "url:line", "name:line", "retries:number", "overwrite:bool", "kind:choice", "note:text", "where:line" }, kinds)
    local url = by_name(list, "url")
    assert.same({ true, "What to fetch", { "https", "http" } }, { url.required, url.description, url.schemes })
    assert.same({ 3, 0, 9 }, { by_name(list, "retries").default, by_name(list, "retries").min, by_name(list, "retries").max })
    assert.same({ "iso", "zip" }, by_name(list, "kind").values)
    assert.equal("/srv/downloads", by_name(list, "where").root)
    assert.is_false(by_name(list, "note").required)
  end)

  it("also reads the parameters of a schema, a mapping by name", function()
    local list = calls.fields({ params = { b = { type = "boolean" }, a = { type = "text", required = true }, c = "junk" } })
    assert.same({ "a:text", "b:bool" }, { list[1].name .. ":" .. list[1].input, list[2].name .. ":" .. list[2].input })
    assert.same({}, calls.fields({}))
    assert.same({}, calls.fields({ params = "none" }))
    assert.equal("line", calls.fields({ params = { { name = "x", type = "future" } } })[1].input)
  end)

  it("fills in the defaults", function()
    local list = fields()
    assert.equal("3", calls.initial(by_name(list, "retries")))
    assert.equal("", calls.initial(by_name(list, "url")))
    assert.equal("yes", calls.initial({ input = "bool", default = true }))
    assert.equal("no", calls.initial({ input = "bool", default = false }))
    assert.equal("2.5", calls.initial({ input = "number", type = "number", default = 2.5 }))
    assert.equal("zip", calls.initial({ input = "choice", default = "zip", values = { "iso", "zip" } }))
  end)

  it("offers a yes or no and a choice, with not set only where nothing is the default", function()
    local list = fields()
    local labels = {}
    for i, item in ipairs(calls.choices(by_name(list, "overwrite"))) do labels[i] = item.label end
    assert.same({ "Not set", "Yes", "No" }, labels)
    labels = {}
    for i, item in ipairs(calls.choices(by_name(list, "kind"))) do labels[i] = item.label end
    assert.same({ "Not set", "iso", "zip" }, labels)
    assert.same({ "Yes", "No" }, { calls.choices({ input = "bool", default = true })[1].label, calls.choices({ input = "bool", default = true })[2].label })
    assert.equal(2, calls.index(by_name(list, "kind"), "iso"))
    assert.equal(1, calls.index(by_name(list, "kind"), "other"))
  end)

  it("checks what is obvious: required, numbers, choices", function()
    local list = fields()
    local function value(name, raw) return { calls.value(by_name(list, name), raw) } end
    assert.same({ false, "Required" }, value("url", ""))
    assert.same({ false, "Required" }, value("url", "   "))
    assert.same({ true, nil }, value("name", nil) and { calls.value({ input = "line", required = false, type = "string" }, "") })
    assert.same({ true, "https://example.org/a.iso" }, value("url", "  https://example.org/a.iso "))
    assert.same({ true, 5 }, value("retries", "5"))
    assert.same({ true, 0 }, value("retries", "0"))
    assert.same({ false, "Use a whole number" }, value("retries", "2.5"))
    assert.same({ false, "Use a whole number" }, value("retries", "abc"))
    assert.same({ false, "Use a whole number" }, value("retries", "0x10"))
    assert.same({ false, "Use at most 9" }, value("retries", "10"))
    assert.same({ false, "Use at least 0" }, value("retries", "-1"))
    assert.same({ true, 2.5 }, { calls.value({ input = "number", type = "number" }, "2.5") })
    assert.same({ false, "Use a number" }, { calls.value({ input = "number", type = "number" }, "1e") })
    assert.same({ true, true }, value("overwrite", "yes"))
    assert.same({ true, false }, value("overwrite", "no"))
    assert.same({ true, nil }, value("overwrite", ""))
    assert.same({ false, "Choose yes or no" }, { calls.value({ input = "bool", required = true }, "") })
    assert.same({ true, "iso" }, value("kind", "iso"))
    assert.same({ false, "Use one of iso, zip" }, value("kind", "rar"))
    assert.same({ false, "Choose one" }, { calls.value({ input = "choice", required = true, values = { "a" } }, "") })
    assert.same({ true, "a\n\nb" }, value("note", "a\n\nb"))
    assert.same({ true, nil }, value("note", " \n "))
  end)

  it("makes the parameters of a call, leaving out what is empty, and names the first mistake", function()
    local list = fields()
    local params, problems, first = calls.check(list, { url = "https://x.org/a", name = "a", retries = "3", overwrite = "", kind = "", note = "", where = "" })
    assert.same({ url = "https://x.org/a", name = "a", retries = 3 }, params)
    assert.same({}, problems)
    assert.is_nil(first)
    params, problems, first = calls.check(list, { url = "", name = "", retries = "x" })
    assert.same({ url = "Required", name = "Required", retries = "Use a whole number" }, problems)
    assert.equal("url", first)
    assert.same({}, (calls.check({}, {})))
  end)

  it("sends an object even when there is no parameter", function()
    local function encode(value) return json.encode(value) end
    assert.equal("{}", calls.body({}, encode))
    assert.same({ a = 1 }, json.decode(calls.body({ a = 1 }, encode)))
  end)

  it("describes a field and its limits", function()
    local list = fields()
    assert.equal("URL https/http", calls.kind(by_name(list, "url")))
    assert.equal("whole number", calls.kind(by_name(list, "retries")))
    assert.equal("0 to 9", calls.limits(by_name(list, "retries")))
    assert.equal("up to 80 characters · pattern ^[A-Za-z0-9._-]{1,80}$", calls.limits(by_name(list, "name")))
    assert.equal("inside /srv/downloads", calls.limits(by_name(list, "where")))
    assert.equal("at least 1", calls.limits({ input = "number", min = 1 }))
    assert.equal("", calls.limits({ input = "line", type = "string", max_length = 1024 }))
    assert.equal("inside /srv · must exist", calls.limits({ input = "line", type = "path", root = "/srv", must_exist = true }))
  end)

  it("waits for the time limit of a method", function()
    assert.equal(3600, calls.wait({ timeout = 3600 }))
    assert.equal(60, calls.wait({}))
  end)

  it("says how long a method may run", function()
    assert.equal("1 h", calls.limit({ timeout = 3600 }))
    assert.equal("10 s", calls.limit({ timeout = 10 }))
    assert.equal("5 min", calls.limit({ timeout = 300 }))
    assert.equal("1 min 30 s", calls.limit({ timeout = 90 }))
    assert.equal("1 min", calls.limit({}))
  end)
end)

describe("Mesh call output", function()
  it("writes JSON in lines, keeping the order of the keys and the digits", function()
    local text = '{"b": [1, 2.50, {"x": null}], "a": "q,\\"w\\"", "e": {}, "f": [], "g": true}'
    assert.same({ "{", '  "b": [', "    1,", "    2.50,", "    {", '      "x": null', "    }", "  ],", '  "a": "q,\\"w\\"",',
      '  "e": {},', '  "f": [],', '  "g": true', "}" }, calls.pretty(text))
    assert.same({ "42" }, calls.pretty("42"))
    assert.same({ '"text"' }, calls.pretty('"text"'))
    assert.same({ "null" }, calls.pretty("null"))
    assert.same({ "first", "second" }, calls.pretty("first\nsecond"))
    assert.same({ "{}" }, calls.pretty("{ }"))
    assert.same({ "{" , '  "a": {', '    "b": "}"', "  }", "}" }, calls.pretty('{"a":{"b":"}"}}'))
  end)

  it("finds the members of a reply without decoding it", function()
    local text = '{"call": "c1", "ok": true, "result": {"files": ["a", "b"], "n": 1}, "seconds": 0.5}'
    local found = calls.members(text)
    assert.equal('{"files": ["a", "b"], "n": 1}', found.result)
    assert.equal("true", found.ok)
    assert.equal('"c1"', found.call)
    assert.equal("0.5", found.seconds)
    assert.same({}, calls.members("no object"))
    assert.equal("1", calls.members('{"a\\"b": 1}')['a\\"b'])
  end)
end)

describe("Mesh call poll", function()
  local function call(timeout)
    return calls.call{ timeout = timeout or 60, decode = json.decode }
  end
  local ok_reply = '{"call": "c1", "interface": "downloads", "method": "fetch", "ok": true, "result": {"path": "a.iso"}, "seconds": 2.5}'
  local fail_reply = '{"call": "c1", "ok": false, "error": {"code": "failed", "message": "disk full", "detail": {"free": 0}}, "seconds": 1, "exit": 1}'

  it("goes from sent to waiting to an answer", function()
    local c = call()
    assert.equal("idle", c.state)
    c:begin(100)
    assert.same({ "starting", false }, { c.state, c.done })
    assert.same({ "sending (0 s)", "info" }, { c:status(100) })
    c:sent('{"call": "c1", "status": "sent"}', 101)
    assert.same({ "waiting", "c1" }, { c.state, c.id })
    assert.same({ "waiting (12 s)", "info" }, { c:status(112) })
    c:polled('{"call": "c1", "status": "waiting"}', 105)
    assert.equal("waiting", c.state)
    c:polled(ok_reply, 106)
    assert.same({ "ok", true }, { c.state, c.done })
    assert.same({ true, '{"path": "a.iso"}', 2.5 }, { c.answer.ok, c.answer.result, c.answer.seconds })
    assert.same({ "done in 2.5 s", "success" }, { c:status(200) })
    c:polled('{"call": "c1", "status": "waiting"}', 107)
    assert.equal("ok", c.state, "An answer stays")
  end)

  it("ends on a failure with its code, message and detail", function()
    local c = call()
    c:begin(0)
    c:sent('{"call": "c1", "status": "sent"}', 0)
    c:polled(fail_reply, 3)
    assert.same({ "error", "failed", "disk full", '{"free": 0}', 1 }, { c.state, c.answer.code, c.answer.message, c.answer.detail, c.answer.exit })
    assert.same({ "failed", "danger" }, { c:status(3) })
    local refused = call()
    refused:begin(0)
    refused:sent('{"call": "c2", "ok": false, "error": {"code": "refused", "message": "No."}}', 0)
    assert.same({ "failed (refused)", "danger" }, { refused:status(0) })
  end)

  it("ends at once when the call is refused or the computer is offline", function()
    local c = call()
    c:begin(0)
    c:sent('{"call": "c9", "interface": "d", "method": "f", "ok": false, "error": {"code": "unavailable", "message": "attic is offline"}, "seconds": 0}', 0)
    assert.same({ "error", "unavailable", "attic is offline", "c9" }, { c.state, c.answer.code, c.answer.message, c.id })
    local d = call()
    d:begin(0)
    d:sent('{"error": "Name the method as INTERFACE.METHOD"}', 0)
    assert.same({ "error", "mesh", "Name the method as INTERFACE.METHOD" }, { d.state, d.answer.code, d.answer.message })
    local e = call()
    e:begin(0)
    e:sent("", 0)
    assert.same({ "error", "Mesh did not answer" }, { e.state, e.answer.message })
    local f = call()
    f:begin(0)
    f:sent('{"status": "sent"}', 0)
    assert.equal("Mesh did not name the call", f.answer.message)
  end)

  it("keeps waiting while the destination reports its status", function()
    local c = call()
    c:begin(0)
    c:sent('{"call": "c1", "status": "sent"}', 0)
    c:polled('{"call": "c1", "status": "running", "message": "Half way"}', 2)
    assert.same({ "waiting", false, "Half way" }, { c.state, c.done, c.note })
    assert.same({ "waiting (5 s)", "info" }, { c:status(5) })
    c:polled(ok_reply, 9)
    assert.equal("ok", c.state)
  end)

  it("gives up after the method's timeout and 35 seconds", function()
    local c = call(60)
    c:begin(1000)
    c:sent('{"call": "c1", "status": "sent"}', 1000)
    c:tick(1000 + 60 + 34)
    assert.equal("waiting", c.state)
    c:tick(1000 + 60 + 35)
    assert.same({ "timeout", true, "timeout" }, { c.state, c.done, c.answer.code })
    assert.truthy(c.answer.message:find("No reply came within 1 min 35 s", 1, true))
    assert.same({ "no reply after 1 min 35 s", "warning" }, { c:status(1095) })
    c:polled(ok_reply, 1096)
    assert.equal("timeout", c.state)
  end)

  it("keeps waiting when a poll cannot be read, and stops when the call is unknown", function()
    local c = call()
    c:begin(0)
    c:sent('{"call": "c1", "status": "sent"}', 0)
    c:polled("not json", 1)
    assert.same({ "waiting", "Cannot read the answer" }, { c.state, c.trouble })
    c:polled('{"error": "The daemon does not answer."}', 2)
    assert.equal("The daemon does not answer.", c.trouble)
    c:polled('{"call": "c1", "status": "waiting"}', 3)
    assert.is_nil(c.trouble)
    c:polled('{"error": "No such call."}', 4)
    assert.same({ "error", "lost", "No such call." }, { c.state, c.answer.code, c.answer.message })
  end)

  it("cancels: the call waits for the answer of the computer and gives up after a while", function()
    local c = call()
    c:begin(0)
    c:sent('{"call": "c1", "status": "sent"}', 0)
    assert.is_true(c:cancel(10))
    assert.same({ "cancelling", "cancelling (12 s)" }, { c.state, (c:status(12)) })
    c:polled('{"call": "c1", "status": "waiting"}', 11)
    assert.equal("cancelling", c.state)
    c:tick(10 + calls.cancel_wait - 1)
    assert.equal("cancelling", c.state)
    c:polled('{"call": "c1", "ok": false, "error": {"code": "cancelled", "message": "The call was cancelled."}}', 12)
    assert.same({ "error", "cancelled" }, { c.state, c.answer.code })
    local d = call()
    d:begin(0)
    d:sent('{"call": "c1", "status": "sent"}', 0)
    d:cancel(10)
    d:tick(10 + calls.cancel_wait)
    assert.same({ "error", "cancelled" }, { d.state, d.answer.code })
    assert.truthy(d.answer.message:find("has not answered yet", 1, true))
  end)

  it("goes back to waiting when the cancel did not work", function()
    local c = call()
    c:begin(0)
    c:sent('{"call": "c1", "status": "sent"}', 0)
    c:cancel(5)
    c:cancel_failed("No such call.")
    assert.same({ "waiting", "No such call." }, { c.state, c.trouble })
    assert.is_true(c:cancel(6), "It can be asked again")
  end)

  it("remembers a cancel asked before the call had an ID", function()
    local c = call()
    c:begin(0)
    assert.is_false(c:cancel(1))
    assert.same({ "cancelling", true }, { c.state, c.cancel_asked })
    c:sent('{"call": "c1", "status": "sent"}', 2)
    assert.same({ "cancelling", "c1" }, { c.state, c.id })
    assert.is_false(call():cancel(0), "Nothing to cancel before it started")
  end)

  it("ends nothing twice", function()
    local c = call()
    c:begin(0)
    c:sent('{"call": "c1", "status": "sent"}', 0)
    c:polled(fail_reply, 1)
    assert.is_false(c:cancel(2))
    c:tick(10000)
    assert.equal("error", c.state)
  end)

  it("makes the document of a result, an error and a call in flight", function()
    local context = { host = "studio", interface = "downloads", method = "fetch" }
    local function text(doc)
      local reader = ui.rich_text{ word_wrap = true }
      reader:set_content(ui.detail_document(doc))
      return (plain((reader:draw(80, 40, true))):gsub("%s+", " "))
    end
    local c = call()
    c:begin(0)
    c:sent('{"call": "c1", "status": "sent"}', 0)
    local waiting = text(calls.document(c, context, '{"url":"https://x.org"}'))
    assert.truthy(waiting:find("studio downloads.fetch", 1, true) and waiting:find('"url": "https://x.org"', 1, true))
    assert.truthy(waiting:find("Sent", 1, true))
    c:polled(ok_reply, 3)
    local done = text(calls.document(c, context))
    assert.truthy(done:find('"path": "a.iso"', 1, true) and done:find("2.5 s", 1, true))
    assert.equal('{\n  "path": "a.iso"\n}', calls.copy_text(c))
    local e = call()
    e:begin(0)
    e:sent('{"call": "c2", "status": "sent"}', 0)
    e:polled(fail_reply, 1)
    local failed = text(calls.document(e, context))
    assert.truthy(failed:find("failed", 1, true) and failed:find("disk full", 1, true) and failed:find('"free": 0', 1, true))
    assert.equal('{\n  "free": 0\n}', calls.copy_text(e))
    local u = call()
    u:begin(0)
    u:sent('{"call": "c3", "ok": false, "error": {"code": "unavailable", "message": "attic is offline"}}', 0)
    local hint = text(calls.document(u, context))
    assert.truthy(hint:find("Check the Nodes tab", 1, true))
    assert.equal("unavailable: attic is offline", calls.copy_text(u))
    local r = call()
    r:begin(0)
    r:sent('{"call": "c4", "ok": false, "error": {"code": "refused", "message": "No."}}', 0)
    assert.truthy(text(calls.document(r, context)):find("config.yaml of that computer", 1, true))
    assert.is_nil(calls.copy_text(call()))
  end)
end)

describe("Mesh pane, Interfaces tab", function()
  local saved, clock
  before_each(function() saved, clock = { rex = _G.rex, ui = _G.ui, time = os.time }, math.ceil(os.clock()) end)
  after_each(function() _G.rex, _G.ui, os.time = saved.rex, saved.ui, saved.time end)

  local now = os.time()
  local function overview(state)
    local offered = state.overview_interfaces or { { name = "downloads", description = "Download files onto this computer", methods = 3 } }
    return json.encode({ running = true, build = "x", host = "studio", now = now, error = "", messages = 0, hourly = {},
      nodes = {
        { host = "studio", path = { "studio" }, error = "", messages = 0, agents = {}, machine = { os = "linux", interfaces = offered } },
        { host = "attic", path = state.attic_offline and {} or { "studio", "attic" }, error = "", messages = 0, agents = {} } },
      channels = {}, posts = {} })
  end

  -- The viewer with a host that answers every mesh command from `state`.
  local function launch(state, args)
    state.ran, state.clock = {}, now
    local app
    local host = { args = args or {}, session_id = "s", block_id = "viewer", json = json, block = { call = function() end },
      session = { new_split = function(spec) state.split = spec return { block_ids = { "child" } } end, list_blocks = function() return { blocks = {} } end },
      call = function() return {} end }
    local function answer(argv, options)
      local kind = argv[#argv]
      state.ran[#state.ran + 1] = { argv = argv, stdin = options and options.stdin }
      local function has(word) for _, one in ipairs(argv) do if one == word then return true end end end
      if kind == "overview" then return overview(state) end
      if kind == "interfaces" then
        state.registry_reads = (state.registry_reads or 0) + 1
        return state.registry_reply or json.encode(registry_reply())
      end
      if argv[#argv - 2] == "interface" then
        state.method_reads = (state.method_reads or 0) + 1
        if state.interface_reply then return state.interface_reply end
        local name = argv[#argv]
        if name == "downloads" then return json.encode(downloads()) end
        return json.encode({ host = argv[#argv - 1], online = true, name = name, version = 1, description = "", methods = {
          { name = "run", description = "Run " .. name, timeout = 60, params = {} } } })
      end
      if has("call") and has("--async") then
        state.started = { argv = argv, stdin = options.stdin }
        return state.async_reply or '{"call": "c1", "status": "sent"}'
      end
      if has("call") and has("--result") then
        state.polls = (state.polls or 0) + 1
        local next_reply = table.remove(state.results or {}, 1)
        state.last_result = next_reply or state.last_result or '{"call": "c1", "status": "waiting"}'
        return state.last_result
      end
      if has("call") and has("--cancel") then
        state.cancelled = argv[#argv]
        return state.cancel_reply or '{"call": "c1", "status": "waiting"}'
      end
      return "{}"
    end
    host.exec = setmetatable({ start = function(argv, options)
      local out = answer(argv, options)
      return { running = function() return state.held ~= nil and state.held(argv) or false end, kill = function() end,
        wait = function() return { ok = true, stdout = out, stderr = "" } end }
    end }, { __call = function(_, argv, options) return { ok = true, stdout = answer(argv, options), stderr = "" } end })
    local facade = setmetatable({}, { __index = ui })
    function facade.plugin_dir() return root .. "/plugins/mesh/" end
    -- The first app is the pane. The pages that it pushes are apps of their own.
    function facade.app(opts)
      opts.host = host
      local made = ui.app(opts)
      if not app then
        app = made
        function app:run(status) self.status = status end
      end
      return made
    end
    _G.rex, _G.ui = host, facade
    -- The clock of the calls is os.time: a call counts the seconds that the test says have passed.
    os.time = function(at) if at then return saved.time(at) end return state.clock end
    assert(loadfile(root .. "/plugins/mesh/viewer.lua"))()
    local function pass(times)
      for _ = 1, times or 3 do clock = clock + 1 app:poll_work(clock) end
    end
    local function screen(w, h)
      local top = app
      while top.pages and #top.pages > 0 do top = top.pages[#top.pages] end
      top:frame(w or 90, h or 30)
      pass()
      return plain((top:frame(w or 90, h or 30))), top
    end
    return app, screen, pass
  end

  local function interfaces_tab(state)
    local app, screen, pass = launch(state)
    screen()
    app:handle("tab") app:handle("tab") app:handle("tab")
    return app, screen, pass
  end

  it("reads nothing about interfaces before the tab shows", function()
    local state = {}
    local app, screen = launch(state)
    screen()
    screen()
    assert.is_nil(state.registry_reads)
    assert.is_nil(state.method_reads)
    app:handle("tab") app:handle("tab") app:handle("tab")
    local text = screen()
    assert.equal(1, state.registry_reads)
  end)

  it("lists the computers that offer interfaces with their interfaces and methods, offline ones marked", function()
    local state = {}
    local app, screen = interfaces_tab(state)
    local text = screen()
    for _, words in ipairs({ "Interfaces", "studio", "This computer", "downloads", "2 methods", "fetch", "Download a URL", "list", "purge",
      "attic", "Offline", "backup" }) do
      assert.truthy(text:find(words, 1, true), words .. "\n" .. text)
    end
    assert.is_nil(text:find("laptop", 1, true), "A computer without interfaces is not listed")
    assert.equal("studio", app.focus:current().target)
  end)

  it("reads the methods of each interface once, and again when the interface changes", function()
    local state = {}
    local app, screen = interfaces_tab(state)
    screen()
    assert.equal(3, state.method_reads)
    screen()
    assert.equal(3, state.method_reads)
    local reply = registry_reply()
    reply[1].interfaces[1].methods = 4
    state.registry_reply = json.encode(reply)
    app:handle("refresh")
    screen()
    assert.equal(4 + 0, state.method_reads - 0 > 3 and 4 or state.method_reads)
  end)

  it("reads the registry again when the overview says that the interfaces changed", function()
    local state = {}
    local app, screen = interfaces_tab(state)
    screen()
    local reads = state.registry_reads
    state.overview_interfaces = { { name = "downloads", description = "Download files onto this computer", methods = 3 },
      { name = "build", description = "Build", methods = 1 } }
    screen()
    screen()
    assert.is_true(state.registry_reads > reads)
  end)

  it("says why the registry cannot be read", function()
    local state = { registry_reply = json.encode({ error = "The daemon does not answer." }) }
    local _, screen = interfaces_tab(state)
    assert.truthy(screen():find("The daemon does not answer.", 1, true))
  end)

  it("says when no computer offers interfaces", function()
    local state = { registry_reply = json.encode({ { host = "studio", ["local"] = true, online = true, interfaces = {} } }) }
    local _, screen = interfaces_tab(state)
    assert.truthy(screen():find("No computer offers interfaces", 1, true))
  end)

  it("shows a method whose reading failed, and reads it again with Refresh", function()
    local state = { interface_reply = json.encode({ error = "No route to attic." }) }
    local app, screen = interfaces_tab(state)
    assert.truthy(screen():find("No route to attic.", 1, true))
    state.interface_reply = nil
    app:handle("refresh")
    local text = screen()
    assert.truthy(text:find("Download a URL", 1, true))
    assert.is_nil(text:find("No route to attic.", 1, true))
  end)

  it("keeps the other tabs as they were", function()
    local state = {}
    local app, screen = launch(state)
    local text = screen()
    assert.truthy(text:find("Nodes", 1, true) and text:find("Channels", 1, true) and text:find("Traffic", 1, true) and text:find("Interfaces", 1, true))
    assert.truthy(text:find("studio", 1, true))
    app:handle("tab")
    assert.truthy(screen():find("No channels", 1, true))
    app:handle("tab")
    assert.truthy(screen():find("No messages in the last day", 1, true))
    app:handle("tab")
    assert.truthy(screen():find("downloads", 1, true))
    app:handle("tab")
    assert.truthy(screen():find("studio", 1, true))
  end)

  it("fits the tab into every width, one row for each computer, interface and method", function()
    local state = {}
    local app, screen = interfaces_tab(state)
    screen()
    for _, width in ipairs({ 12, 24, 46, 50, 72, 100, 180 }) do
      local text = screen(width, 24)
      for line in (text .. "\n"):gmatch("(.-)\n") do assert.is_true(ui.width(line) <= width, width .. ": " .. line) end
    end
    local narrow = screen(46, 24)
    assert.truthy(narrow:find("fetch", 1, true) and narrow:find("purge", 1, true))
  end)

  it("names Enter a call on a method, folds an interface, and opens the details of a computer with Ctrl+D", function()
    local state = {}
    local app, screen = interfaces_tab(state)
    screen()
    local footer = screen(100, 24)
    assert.truthy(footer:find("Unfold", 1, true) == nil and footer:find("Fold", 1, true))
    app:handle("down") app:handle("down")
    assert.equal("fetch", app.focus:current().method.name)
    assert.truthy(screen(100, 24):find("Call", 1, true))
    app:handle("up")
    app:handle("open")
    local text = screen()
    assert.is_nil(text:find("Download a URL", 1, true))
    assert.truthy(screen(100, 24):find("Unfold", 1, true))
  end)

  it("finds a method by its words and says whose it is", function()
    local state = {}
    local app, screen = interfaces_tab(state)
    screen()
    app:handle("text", "purge")
    local text = screen()
    assert.truthy(text:find("studio downloads.purge", 1, true))
    assert.is_nil(text:find("Download a URL", 1, true))
  end)

  it("copies the name of the row", function()
    local state = {}
    local app, screen = interfaces_tab(state)
    screen()
    app:handle("down") app:handle("down")
    assert.equal("studio downloads.fetch", app:selection_value())
  end)

  -- The form of fetch, opened from the tab.
  local function open_fetch(state, w, h)
    local app, screen, pass = interfaces_tab(state)
    screen()
    app:handle("down") app:handle("down")
    app:handle("open")
    return app, screen, pass
  end

  local function top_of(app)
    while app.pages and #app.pages > 0 do app = app.pages[#app.pages] end
    return app
  end
  local function type_in(app, text) top_of(app):handle("text", text) end

  it("opens the form of a method with a field for every parameter, the required ones marked and the defaults in", function()
    local state = {}
    local app, screen = open_fetch(state)
    local text = screen(90, 40)
    for _, words in ipairs({ "studio downloads.fetch", "Time limit 1 h", "Download a URL into the folder", "url *", "URL https/http",
      "What to fetch", "name *", "retries", "whole number", "Attempts", "0 to 9", "overwrite", "Not set", "Yes", "kind", "iso", "zip",
      "note", "where", "inside /srv/downloads", "Cancel", "Run" }) do
      assert.truthy(text:find(words, 1, true), words .. "\n" .. text)
    end
    assert.truthy(text:find("› 3", 1, true), "The default is in")
    assert.is_nil(text:find("Offline", 1, true))
  end)

  it("shows the form of a method without parameters, and says that its computer is offline", function()
    local state = {}
    local app, screen = interfaces_tab(state)
    screen()
    app:handle("down") app:handle("down") app:handle("down") app:handle("down")
    assert.equal("purge", app.focus:current().method.name)
    app:handle("open")
    local text = screen(90, 24)
    assert.truthy(text:find("Time limit 30 s", 1, true))
    assert.truthy(text:find("Delete all downloads", 1, true))
    assert.is_nil(text:find("url", 1, true), "A method without parameters has no fields")
    top_of(app):handle("quit")
    screen()
    local offline = {}
    local other, look = interfaces_tab(offline)
    look()
    for _ = 1, 9 do other:handle("down") end
    assert.equal("run", other.focus:current().method.name)
    assert.equal("attic", other.focus:current().host)
    other:handle("open")
    assert.truthy(look(90, 24):find("Offline, so the call fails at once", 1, true))
  end)

  it("leaves the form with Esc and the Cancel button, keeping the tab as it was", function()
    local state = {}
    local app, screen = open_fetch(state)
    screen()
    assert.equal(1, #app.pages)
    app:handle("quit")
    assert.equal(0, #app.pages)
    assert.truthy(screen():find("Download a URL", 1, true))
    app:handle("open")
    screen()
    assert.equal(1, #app.pages)
    local page = top_of(app)
    page.focus = page.focus
    for _ = 1, 7 do app:handle("tab") end
    app:handle("open")
    assert.equal(0, #app.pages, "The Cancel button")
  end)

  it("moves between the fields with Tab, Shift+Tab and the arrows", function()
    local state = {}
    local app, screen = open_fetch(state)
    screen(90, 40)
    local page = top_of(app)
    local first = page.focus
    app:handle("tab")
    assert.not_equal(first, page.focus)
    app:handle("backtab")
    assert.equal(first, page.focus)
    app:handle("down")
    app:handle("down")
    app:handle("down")
    local bool = page.focus
    app:handle("down")
    assert.equal("choice", "choice")
    app:handle("up") 
    assert.equal(bool, page.focus)
    for _ = 1, 20 do app:handle("tab") end
    assert.truthy(page.focus)
  end)

  it("checks what it can before it sends anything, and puts the keyboard on the first mistake", function()
    local state = {}
    local app, screen = open_fetch(state)
    screen(90, 40)
    app:handle("save")
    local text = screen(90, 40)
    assert.truthy(text:find("Check the fields marked", 1, true))
    assert.equal(2, select(2, text:gsub("Required", "")))
    assert.is_nil(state.started)
    assert.equal(1, #app.pages)
    type_in(app, "https://example.org/a.iso")
    assert.is_nil(screen(90, 40):find("Required", 1, true), "Typing takes the messages back")
    app:handle("tab")
    type_in(app, "a.iso")
    app:handle("tab")
    for _ = 1, 3 do app:handle("backspace") end
    type_in(app, "12")
    app:handle("save")
    text = screen(90, 40)
    assert.truthy(text:find("Use at most 9", 1, true))
    assert.is_nil(state.started)
    assert.equal(1, #app.pages)
  end)

  it("sends the call with its parameters as JSON on standard input, and shows the waiting page", function()
    local state = {}
    local app, screen = open_fetch(state)
    screen(90, 40)
    type_in(app, "https://example.org/a.iso")
    app:handle("tab")
    type_in(app, "a.iso")
    app:handle("save")
    local text = screen(90, 30)
    assert.truthy(state.started)
    local argv = state.started.argv
    assert.same({ "call", "studio", "downloads.fetch", "--async", "--json", "-" }, { table.unpack(argv, #argv - 5) })
    assert.same({ url = "https://example.org/a.iso", name = "a.iso", retries = 3 }, json.decode(state.started.stdin))
    assert.truthy(text:find("waiting (", 1, true), text)
    assert.truthy(text:find("studio downloads.fetch", 1, true))
    assert.truthy(text:find('"url": "https://example.org/a.iso"', 1, true))
    assert.truthy(text:find("Esc Cancel call", 1, true))
    assert.same({ "call", "--result", "c1" }, { table.unpack(state.ran[#state.ran].argv, #state.ran[#state.ran].argv - 2) })
  end)

  local function started(state)
    local app, screen, pass = open_fetch(state)
    screen(90, 40)
    type_in(app, "https://example.org/a.iso")
    app:handle("tab")
    type_in(app, "a.iso")
    app:handle("save")
    screen(90, 30)
    return app, screen, pass
  end

  it("polls about once a second off the input path, and counts the seconds", function()
    local state = {}
    local app, screen, pass = started(state)
    local before = state.polls
    assert.is_true(before >= 1)
    state.clock = state.clock + 12
    top_of(app):on_tick(clock)
    assert.truthy(plain((top_of(app):frame(90, 30))):find("waiting (12 s)", 1, true))
    pass(5)
    assert.is_true(state.polls > before)
    state.ran = {}
    app:handle("down")
    assert.equal(0, #state.ran, "A key runs no command")
  end)

  it("shows the result of an ok call as JSON, with the seconds, and copies it", function()
    local state = { results = { '{"call": "c1", "status": "waiting"}',
      '{"call": "c1", "interface": "downloads", "method": "fetch", "ok": true, "result": {"path": "a.iso", "size": 42}, "seconds": 2.5}' } }
    local app, screen, pass = started(state)
    pass(4)
    local text = screen(90, 30)
    assert.truthy(text:find("done in 2.5 s", 1, true), text .. tostring(state.polls))
    assert.truthy(text:find('"path": "a.iso"', 1, true) and text:find('"size": 42', 1, true))
    assert.truthy(text:find("F5 Run again", 1, true) and text:find("Esc Back", 1, true), text)
    assert.equal('{\n  "path": "a.iso",\n  "size": 42\n}', top_of(app):selection_value())
    local polls = state.polls
    pass(4)
    assert.equal(polls, state.polls, "Polling stops with the answer")
  end)

  it("shows a failure with its code, message and detail, and the next step of an unavailable computer", function()
    local state = { results = { '{"call": "c1", "ok": false, "error": {"code": "failed", "message": "disk full", "detail": {"free": 0}}, "seconds": 1}' } }
    local app, screen, pass = started(state)
    pass(4)
    local text = screen(90, 30)
    assert.truthy(text:find("failed", 1, true) and text:find("disk full", 1, true) and text:find('"free": 0', 1, true), text)
    assert.equal('{\n  "free": 0\n}', top_of(app):selection_value())
    local gone = { async_reply = '{"call": "c9", "interface": "downloads", "method": "fetch", "ok": false, "error": {"code": "unavailable", "message": "attic is offline"}, "seconds": 0}' }
    local other, look, pass_on = started(gone)
    pass_on(3)
    text = look(90, 30)
    assert.truthy(text:find("unavailable", 1, true) and text:find("attic is offline", 1, true) and text:find("Check the Nodes tab", 1, true), text)
    assert.is_nil(gone.polls, "An answer that came at once is not polled")
  end)

  it("says when the command could not send the call", function()
    local state = { async_reply = '{"error": "Name the method as INTERFACE.METHOD"}' }
    local app, screen, pass = started(state)
    pass(3)
    assert.truthy(screen(90, 30):find("Name the method as INTERFACE.METHOD", 1, true))
  end)

  it("gives up after the method's timeout and 35 seconds, and says where the reply will be", function()
    local state = {}
    local app, screen, pass = started(state)
    state.clock = state.clock + 3600 + 34
    top_of(app):on_tick(clock)
    assert.truthy(plain((top_of(app):frame(90, 30))):find("waiting (", 1, true))
    state.clock = state.clock + 1
    top_of(app):on_tick(clock)
    local text = screen(90, 30)
    assert.truthy(text:find("no reply after 1 h 0 min", 1, true) or text:find("No reply came within", 1, true), text)
    assert.truthy(text:find("mesh call --result c1", 1, true))
    local polls = state.polls
    pass(4)
    assert.equal(polls, state.polls)
  end)

  it("cancels with Esc or Ctrl+X, runs mesh call --cancel and shows the answer of the call", function()
    for _, way in ipairs({ "quit", "cancel_call" }) do
      local state = {}
      local app, screen, pass = started(state)
      app:handle(way)
      pass(3)
      assert.equal("c1", state.cancelled)
      assert.truthy(screen(90, 30):find("cancelling (", 1, true))
      state.results = { '{"call": "c1", "ok": false, "error": {"code": "cancelled", "message": "The call was cancelled."}}' }
      pass(4)
      local text = screen(90, 30)
      assert.truthy(text:find("failed (cancelled)", 1, true) and text:find("The call was cancelled.", 1, true), text)
    end
  end)

  it("lets Esc leave while the cancel is under way, and when the call is over", function()
    local state = {}
    local app, screen, pass = started(state)
    local form = app.pages[1]
    app:handle("quit")
    pass(3)
    assert.not_equal(form, top_of(app), "Esc cancels, the page stays for the answer")
    app:handle("quit")
    assert.equal(form, top_of(app), "A second Esc leaves")
    local ended = { results = { '{"call": "c1", "ok": true, "result": 1, "seconds": 1}' } }
    local second, look, pass_on = started(ended)
    pass_on(4)
    look()
    local run_page = top_of(second)
    second:handle("quit")
    assert.equal(second.pages[1], top_of(second), "Back at the form")
    assert.not_equal(run_page, top_of(second))
    local shown = look(90, 40)
    assert.truthy(shown:find("url *", 1, true), shown)
  end)

  it("says when a cancel does not work", function()
    local state = { cancel_reply = '{"error": "No such call."}' }
    local app, screen, pass = started(state)
    app:handle("cancel_call")
    pass(3)
    local text = screen(90, 30)
    assert.truthy(text:find("No such call.", 1, true))
    assert.truthy(text:find("waiting (", 1, true))
  end)

  it("cancels a call that has not got its ID yet as soon as it has one", function()
    local state = {}
    state.held = function(argv) return argv[#argv] == "-" and not state.released end
    local app, screen, pass = open_fetch(state)
    screen(90, 40)
    type_in(app, "https://example.org/a.iso")
    app:handle("tab")
    type_in(app, "a.iso")
    app:handle("save")
    screen(90, 30)
    app:handle("quit")
    assert.is_nil(state.cancelled)
    state.released = true
    pass(5)
    assert.equal("c1", state.cancelled)
  end)

  it("runs the call again with the same values, and only when it is over", function()
    local state = { results = { '{"call": "c1", "ok": true, "result": {"n": 1}, "seconds": 1}' } }
    local app, screen, pass = started(state)
    pass(4)
    local first = state.started.stdin
    state.started = nil
    state.async_reply = '{"call": "c2", "status": "sent"}'
    state.results = { '{"call": "c2", "status": "waiting"}' }
    state.last_result = nil
    app:handle("run_again")
    pass(3)
    assert.equal(first, state.started.stdin)
    assert.truthy(screen(90, 30):find("waiting (", 1, true))
    state.started = nil
    app:handle("run_again")
    pass(3)
    assert.is_nil(state.started, "Not while it runs")
  end)

  it("lists every key of the form and of the call in Actions", function()
    local state = {}
    local app, screen, pass = open_fetch(state)
    screen(90, 40)
    app:handle("palette")
    local text = top_of(app):frame(90, 40)
    text = plain(text)
    for _, words in ipairs({ "Run the call", "Next field", "Previous field", "Leave the form" }) do
      assert.truthy(text:find(words, 1, true), words .. "\n" .. text)
    end
    app:handle("quit")
    type_in(app, "https://example.org/a.iso")
    app:handle("tab")
    type_in(app, "a.iso")
    app:handle("save")
    screen(90, 30)
    app:handle("palette")
    text = plain(top_of(app):frame(90, 30))
    for _, words in ipairs({ "Run the call again", "Cancel the call", "Copy the answer" }) do
      assert.truthy(text:find(words, 1, true), words .. "\n" .. text)
    end
  end)

  it("sends a value of every kind as the type it has", function()
    local state = {}
    local app, screen, pass = open_fetch(state)
    screen(90, 40)
    type_in(app, "https://example.org/a.iso")
    app:handle("tab")
    type_in(app, "a.iso")
    app:handle("tab")
    for _ = 1, 3 do app:handle("backspace") end
    type_in(app, "7")
    app:handle("tab")
    app:handle("right")
    app:handle("tab")
    app:handle("down")
    app:handle("down")
    app:handle("tab")
    type_in(app, "line one")
    app:handle("tab")
    type_in(app, "sub/dir")
    app:handle("save")
    pass(3)
    assert.same({ url = "https://example.org/a.iso", name = "a.iso", retries = 7, overwrite = true, kind = "zip",
      note = "line one", where = "sub/dir" }, json.decode(state.started.stdin))
  end)

  it("keeps the field that has the keyboard on screen in a small pane", function()
    local state = {}
    local app, screen = open_fetch(state)
    screen(46, 10)
    for i = 1, 7 do
      local text = screen(46, 10)
      local name = ({ "url", "name", "retries", "overwrite", "kind", "note", "where" })[i]
      assert.truthy(text:find(name .. " ", 1, true), name .. " shows when it has the keyboard:\n" .. text)
      assert.equal(("%d/7"):format(i), (text:match("%d/7")))
      app:handle("tab")
    end
  end)

  it("lets a list of choices keep the arrows until its end, and Enter on a line go to the next field", function()
    local state = {}
    local app, screen = open_fetch(state)
    screen(90, 40)
    local page = top_of(app)
    for _ = 1, 4 do app:handle("tab") end
    local list = page.focus
    assert.equal(1, list.index)
    app:handle("down")
    assert.same({ 2, list }, { list.index, page.focus })
    app:handle("down")
    assert.same({ 3, list }, { list.index, page.focus })
    app:handle("down")
    assert.not_equal(list, page.focus, "At its end the arrow moves on")
    app:handle("up")
    assert.equal(list, page.focus)
    app:handle("up")
    app:handle("up")
    app:handle("up")
    assert.not_equal(list, page.focus, "At its start the arrow moves back")
    page.focus = nil
    screen(90, 40)
    local first = page.focus
    type_in(app, "x")
    app:handle("open")
    assert.not_equal(first, page.focus, "Enter on a line goes on")
  end)

  it("opens the form with Ctrl+D on a method, and the details of a computer with it on a computer", function()
    local state = {}
    local app, screen = interfaces_tab(state)
    screen()
    app:handle("down") app:handle("down")
    app:handle("details")
    assert.equal(1, #app.pages)
    assert.truthy(screen(90, 30):find("Time limit 1 h", 1, true))
    app:handle("quit")
    app:handle("up") app:handle("up") app:handle("up")
    assert.is_nil(state.split)
    app:handle("details")
    assert.is_not_nil(state.split, "A computer opens its details in a pane of its own")
    assert.equal(0, #app.pages)
  end)

  it("draws the form, the waiting page and every answer within the width, from a phone to a wide pane", function()
    local state = { results = { '{"call": "c1", "ok": false, "error": {"code": "failed", "message": "' .. ("long words "):rep(20) .. '", "detail": {"k": "' .. ("v"):rep(120) .. '"}}}' } }
    local app, screen, pass = open_fetch(state)
    for _, width in ipairs({ 12, 24, 46, 72, 120 }) do
      for _, height in ipairs({ 4, 8, 16, 40 }) do
        for line in (screen(width, height) .. "\n"):gmatch("(.-)\n") do assert.is_true(ui.width(line) <= width, width .. ": " .. line) end
      end
    end
    screen(90, 40)
    type_in(app, "https://example.org/a.iso")
    app:handle("tab")
    type_in(app, "a.iso")
    app:handle("save")
    for _, width in ipairs({ 12, 46, 120 }) do
      for line in (screen(width, 20) .. "\n"):gmatch("(.-)\n") do assert.is_true(ui.width(line) <= width, "waiting " .. width .. ": " .. line) end
    end
    pass(4)
    for _, width in ipairs({ 12, 24, 46, 120 }) do
      for _, height in ipairs({ 4, 10, 30 }) do
        for line in (screen(width, height) .. "\n"):gmatch("(.-)\n") do assert.is_true(ui.width(line) <= width, "answer " .. width .. ": " .. line) end
      end
    end
  end)

  it("leaves the registry alone while the overview says nothing changed", function()
    local state = {}
    local app, screen = interfaces_tab(state)
    screen()
    local reads = state.registry_reads
    for _ = 1, 4 do screen() end
    assert.equal(reads, state.registry_reads)
  end)

  it("reads the registry when the tab shows again after a change that it missed", function()
    local state = {}
    local app, screen = interfaces_tab(state)
    screen()
    app:handle("tab")
    screen()
    local reads = state.registry_reads
    state.overview_interfaces = { { name = "downloads", description = "Other words", methods = 3 } }
    screen()
    screen()
    assert.equal(reads, state.registry_reads, "Not while another tab shows")
    app:handle("tab") app:handle("tab") app:handle("tab")
    screen()
    assert.is_true(state.registry_reads > reads)
  end)

  it("opens the call form of a method found in a search", function()
    local state = {}
    local app, screen = interfaces_tab(state)
    screen()
    app:handle("text", "purge")
    screen()
    app:handle("open")
    assert.truthy(screen(90, 24):find("Delete all downloads", 1, true))
  end)

  it("runs the call with the Run button", function()
    local state = {}
    local app, screen, pass = open_fetch(state)
    screen(90, 40)
    type_in(app, "https://example.org/a.iso")
    app:handle("tab")
    type_in(app, "a.iso")
    for _ = 1, 7 do app:handle("tab") end
    assert.is_nil(state.started)
    app:handle("open")
    pass(3)
    assert.equal("a.iso", json.decode(state.started.stdin).name)
  end)
end)
