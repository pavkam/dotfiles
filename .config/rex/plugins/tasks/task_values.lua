-- Values shared by the file-backed tracker and its projections.
local json = require("json")
local M = {}

function M.fail(message)
  error(message, 0)
end

function M.number(value, name)
  if math.type(value) ~= "integer" or value <= 0 then
    M.fail(name .. " must be a positive integer")
  end
  return value
end

function M.page_size(args)
  local limit = args.limit
  if limit == nil then return 30 end
  M.number(limit, "limit")
  if limit > 100 then M.fail("limit must be between 1 and 100") end
  return limit
end

function M.version(item, args)
  if args.version ~= nil and M.number(args.version, "version") ~= item.version then
    M.fail("Version changed. Read the item and retry")
  end
end

function M.next_id(last)
  if last == math.maxinteger then M.fail("No more IDs available") end
  return last + 1
end

function M.copy(row)
  local out = {}
  for k, v in pairs(row) do out[k] = v end
  return out
end

function M.nullable(value)
  if value == nil then return json.null end
  return value
end

function M.scalar(value)
  if value ~= json.null then return value end
  return nil
end

function M.pair(before, after)
  return json.array({ M.nullable(before), M.nullable(after) })
end

M.defaults = {
  title = "", description = "", icon = "", color = "", status = "",
  owner_block = "", owner_agent = "", owner_pane_name = "", effective_status = "",
  satisfied = 0, completed = 0, total = 0, deleted = 0, version = 0,
  block_id = "", agent = "", pane_name = "", priority = 0,
}

function M.item_record(row)
  local item = M.copy(row)
  for _, key in ipairs({ "project", "lane", "parent", "superseded_by" }) do
    item[key] = M.nullable(item[key])
  end
  return item
end

function M.event_row(row)
  local event = M.copy(row)
  for _, key in ipairs({ "project", "lane", "parent" }) do event[key] = M.nullable(row[key]) end
  event.pane_name = event.pane_name or ""
  return event
end

function M.event_record(row)
  local event = M.event_row(row)
  event.changes = {}
  for key, pair in pairs(row.changes or {}) do
    event.changes[key] = { before = M.nullable(pair[1]), after = M.nullable(pair[2]) }
  end
  return event
end

-- A sparse ID map has no iteration order. Historical titles, ownership and file
-- edits all need the same immutable sequence, including after a board reload.
local indexes = setmetatable({}, { __mode = "k" })

function M.events(db, item)
  local index = indexes[db]
  if not index or index.source ~= db.events or index.revision ~= db.revision then
    index = { source = db.events, revision = db.revision, all = {}, by_item = {} }
    for _, event in pairs(db.events) do index.all[#index.all + 1] = event end
    table.sort(index.all, function(a, b) return a.id < b.id end)
    for _, event in ipairs(index.all) do
      local list = index.by_item[event.item] or {}
      list[#list + 1] = event
      index.by_item[event.item] = list
    end
    indexes[db] = index
  end
  if item ~= nil then return index.by_item[item] or {} end
  return index.all
end

function M.add_event(db, event)
  local index = indexes[db]
  if index and index.source == db.events and index.revision == db.revision then
    index.all[#index.all + 1] = event
    local list = index.by_item[event.item] or {}
    list[#list + 1] = event
    index.by_item[event.item] = list
    index.revision = event.id
  end
  db.events[event.id], db.revision = event, event.id
end

local function whitespace(c)
  return c == 32 or c >= 9 and c <= 13 or c >= 28 and c <= 31
    or c == 0x85 or c == 0xA0 or c == 0x1680 or c >= 0x2000 and c <= 0x200A
    or c == 0x2028 or c == 0x2029 or c == 0x202F or c == 0x205F or c == 0x3000
end

function M.trim(text)
  local first, last
  for pos, c in utf8.codes(text) do
    if not whitespace(c) then first, last = first or pos, pos end
  end
  if not first then return "" end
  return text:sub(first, (utf8.offset(text, 2, last) or #text + 1) - 1)
end

function M.collapse(text)
  local out, space = {}, false
  for _, c in utf8.codes(text) do
    if whitespace(c) then
      space = #out > 0
    else
      if space then out[#out + 1] = " " end
      out[#out + 1] = utf8.char(c)
      space = false
    end
  end
  return table.concat(out)
end

function M.prefix(text, length)
  local pos = utf8.offset(text, length + 1)
  if pos and pos <= #text then return text:sub(1, pos - 1), true end
  return text, false
end

function M.has_control(text)
  return text:find("[%z\1-\31\127]") ~= nil or text:find("\194[\128-\159]") ~= nil
end

function M.clean(value, key)
  if type(value) ~= "string" then M.fail(key .. " must be text") end
  if key == "pane_name" then
    local out, in_control = {}, false
    for _, c in utf8.codes(value) do
      local control = c < 32 or c >= 127 and c <= 159
      if not control then out[#out + 1] = utf8.char(c)
      elseif not in_control then out[#out + 1] = " " end
      in_control = control
    end
    value = M.trim(table.concat(out))
    if value ~= "" then
      local first, second = utf8.codepoint(value), utf8.offset(value, 2)
      if first >= 0x2800 and first <= 0x28ff and second <= #value
        and whitespace(utf8.codepoint(value, second)) then return M.trim(value:sub(second)) end
    end
  elseif key == "title" or key == "agent" or key == "icon" then
    value = M.trim(value)
    if M.has_control(value) then M.fail(key .. " must be a single line") end
    if key ~= "icon" and value == "" then M.fail(key .. " cannot be empty") end
  elseif key == "color" and value ~= "" and not value:match("^#%x%x%x%x%x%x$") then
    M.fail("color must be #RRGGBB or empty")
  end
  return value
end

-- Full default case folding from Unicode 17.0.0, for case-insensitive source search.
-- Equal-delta runs list the first and last code points, stride and delta.
local fold_ranges = {
  { 0x41, 0x5A, 1, 32 }, { 0xC0, 0xD6, 1, 32 }, { 0xD8, 0xDE, 1, 32 },
  { 0x100, 0x12E, 2, 1 }, { 0x132, 0x136, 2, 1 }, { 0x139, 0x147, 2, 1 },
  { 0x14A, 0x176, 2, 1 }, { 0x179, 0x17D, 2, 1 }, { 0x1A0, 0x1A4, 2, 1 },
  { 0x1CB, 0x1DB, 2, 1 }, { 0x1DE, 0x1EE, 2, 1 }, { 0x1F8, 0x21E, 2, 1 },
  { 0x222, 0x232, 2, 1 }, { 0x246, 0x24E, 2, 1 }, { 0x388, 0x38A, 1, 37 },
  { 0x391, 0x3A1, 1, 32 }, { 0x3A3, 0x3AB, 1, 32 }, { 0x3D8, 0x3EE, 2, 1 },
  { 0x3FD, 0x3FF, 1, -130 }, { 0x400, 0x40F, 1, 80 }, { 0x410, 0x42F, 1, 32 },
  { 0x460, 0x480, 2, 1 }, { 0x48A, 0x4BE, 2, 1 }, { 0x4C1, 0x4CD, 2, 1 },
  { 0x4D0, 0x52E, 2, 1 }, { 0x531, 0x556, 1, 48 }, { 0x10A0, 0x10C5, 1, 7264 },
  { 0x13F8, 0x13FD, 1, -8 }, { 0x1C90, 0x1CBA, 1, -3008 }, { 0x1CBD, 0x1CBF, 1, -3008 },
  { 0x1E00, 0x1E94, 2, 1 }, { 0x1EA0, 0x1EFE, 2, 1 }, { 0x1F08, 0x1F0F, 1, -8 },
  { 0x1F18, 0x1F1D, 1, -8 }, { 0x1F28, 0x1F2F, 1, -8 }, { 0x1F38, 0x1F3F, 1, -8 },
  { 0x1F48, 0x1F4D, 1, -8 }, { 0x1F59, 0x1F5F, 2, -8 }, { 0x1F68, 0x1F6F, 1, -8 },
  { 0x1FC8, 0x1FCB, 1, -86 }, { 0x2160, 0x216F, 1, 16 }, { 0x24B6, 0x24CF, 1, 26 },
  { 0x2C00, 0x2C2F, 1, 48 }, { 0x2C67, 0x2C6B, 2, 1 }, { 0x2C80, 0x2CE2, 2, 1 },
  { 0xA640, 0xA66C, 2, 1 }, { 0xA680, 0xA69A, 2, 1 }, { 0xA722, 0xA72E, 2, 1 },
  { 0xA732, 0xA76E, 2, 1 }, { 0xA77E, 0xA786, 2, 1 }, { 0xA796, 0xA7A8, 2, 1 },
  { 0xA7B4, 0xA7C2, 2, 1 }, { 0xA7CC, 0xA7DA, 2, 1 }, { 0xAB70, 0xABBF, 1, -38864 },
  { 0xFF21, 0xFF3A, 1, 32 }, { 0x10400, 0x10427, 1, 40 }, { 0x104B0, 0x104D3, 1, 40 },
  { 0x10570, 0x1057A, 1, 39 }, { 0x1057C, 0x1058A, 1, 39 }, { 0x1058C, 0x10592, 1, 39 },
  { 0x10C80, 0x10CB2, 1, 64 }, { 0x10D50, 0x10D65, 1, 32 }, { 0x118A0, 0x118BF, 1, 32 },
  { 0x16E40, 0x16E5F, 1, 32 }, { 0x16EA0, 0x16EB8, 1, 27 }, { 0x1E900, 0x1E921, 1, 34 },
}
local folds = {
  ["µ"] = "μ", ["ß"] = "ss", ["İ"] = "i̇", ["ŉ"] = "ʼn", ["Ÿ"] = "ÿ",
  ["ſ"] = "s", ["Ɓ"] = "ɓ", ["Ƃ"] = "ƃ", ["Ƅ"] = "ƅ", ["Ɔ"] = "ɔ",
  ["Ƈ"] = "ƈ", ["Ɖ"] = "ɖ", ["Ɗ"] = "ɗ", ["Ƌ"] = "ƌ", ["Ǝ"] = "ǝ",
  ["Ə"] = "ə", ["Ɛ"] = "ɛ", ["Ƒ"] = "ƒ", ["Ɠ"] = "ɠ", ["Ɣ"] = "ɣ",
  ["Ɩ"] = "ɩ", ["Ɨ"] = "ɨ", ["Ƙ"] = "ƙ", ["Ɯ"] = "ɯ", ["Ɲ"] = "ɲ",
  ["Ɵ"] = "ɵ", ["Ʀ"] = "ʀ", ["Ƨ"] = "ƨ", ["Ʃ"] = "ʃ", ["Ƭ"] = "ƭ",
  ["Ʈ"] = "ʈ", ["Ư"] = "ư", ["Ʊ"] = "ʊ", ["Ʋ"] = "ʋ", ["Ƴ"] = "ƴ",
  ["Ƶ"] = "ƶ", ["Ʒ"] = "ʒ", ["Ƹ"] = "ƹ", ["Ƽ"] = "ƽ", ["Ǆ"] = "ǆ",
  ["ǅ"] = "ǆ", ["Ǉ"] = "ǉ", ["ǈ"] = "ǉ", ["Ǌ"] = "ǌ", ["ǰ"] = "ǰ",
  ["Ǳ"] = "ǳ", ["ǲ"] = "ǳ", ["Ǵ"] = "ǵ", ["Ƕ"] = "ƕ", ["Ƿ"] = "ƿ",
  ["Ƞ"] = "ƞ", ["Ⱥ"] = "ⱥ", ["Ȼ"] = "ȼ", ["Ƚ"] = "ƚ", ["Ⱦ"] = "ⱦ",
  ["Ɂ"] = "ɂ", ["Ƀ"] = "ƀ", ["Ʉ"] = "ʉ", ["Ʌ"] = "ʌ", ["ͅ"] = "ι",
  ["Ͱ"] = "ͱ", ["Ͳ"] = "ͳ", ["Ͷ"] = "ͷ", ["Ϳ"] = "ϳ", ["Ά"] = "ά",
  ["Ό"] = "ό", ["Ύ"] = "ύ", ["Ώ"] = "ώ", ["ΐ"] = "ΐ", ["ΰ"] = "ΰ",
  ["ς"] = "σ", ["Ϗ"] = "ϗ", ["ϐ"] = "β", ["ϑ"] = "θ", ["ϕ"] = "φ",
  ["ϖ"] = "π", ["ϰ"] = "κ", ["ϱ"] = "ρ", ["ϴ"] = "θ", ["ϵ"] = "ε",
  ["Ϸ"] = "ϸ", ["Ϲ"] = "ϲ", ["Ϻ"] = "ϻ", ["Ӏ"] = "ӏ", ["և"] = "եւ",
  ["Ⴧ"] = "ⴧ", ["Ⴭ"] = "ⴭ", ["ᲀ"] = "в", ["ᲁ"] = "д", ["ᲂ"] = "о",
  ["ᲃ"] = "с", ["ᲄ"] = "т", ["ᲅ"] = "т", ["ᲆ"] = "ъ", ["ᲇ"] = "ѣ",
  ["ᲈ"] = "ꙋ", ["Ᲊ"] = "ᲊ", ["ẖ"] = "ẖ", ["ẗ"] = "ẗ", ["ẘ"] = "ẘ",
  ["ẙ"] = "ẙ", ["ẚ"] = "aʾ", ["ẛ"] = "ṡ", ["ẞ"] = "ss", ["ὐ"] = "ὐ",
  ["ὒ"] = "ὒ", ["ὔ"] = "ὔ", ["ὖ"] = "ὖ", ["ᾀ"] = "ἀι", ["ᾁ"] = "ἁι",
  ["ᾂ"] = "ἂι", ["ᾃ"] = "ἃι", ["ᾄ"] = "ἄι", ["ᾅ"] = "ἅι", ["ᾆ"] = "ἆι",
  ["ᾇ"] = "ἇι", ["ᾈ"] = "ἀι", ["ᾉ"] = "ἁι", ["ᾊ"] = "ἂι", ["ᾋ"] = "ἃι",
  ["ᾌ"] = "ἄι", ["ᾍ"] = "ἅι", ["ᾎ"] = "ἆι", ["ᾏ"] = "ἇι", ["ᾐ"] = "ἠι",
  ["ᾑ"] = "ἡι", ["ᾒ"] = "ἢι", ["ᾓ"] = "ἣι", ["ᾔ"] = "ἤι", ["ᾕ"] = "ἥι",
  ["ᾖ"] = "ἦι", ["ᾗ"] = "ἧι", ["ᾘ"] = "ἠι", ["ᾙ"] = "ἡι", ["ᾚ"] = "ἢι",
  ["ᾛ"] = "ἣι", ["ᾜ"] = "ἤι", ["ᾝ"] = "ἥι", ["ᾞ"] = "ἦι", ["ᾟ"] = "ἧι",
  ["ᾠ"] = "ὠι", ["ᾡ"] = "ὡι", ["ᾢ"] = "ὢι", ["ᾣ"] = "ὣι", ["ᾤ"] = "ὤι",
  ["ᾥ"] = "ὥι", ["ᾦ"] = "ὦι", ["ᾧ"] = "ὧι", ["ᾨ"] = "ὠι", ["ᾩ"] = "ὡι",
  ["ᾪ"] = "ὢι", ["ᾫ"] = "ὣι", ["ᾬ"] = "ὤι", ["ᾭ"] = "ὥι", ["ᾮ"] = "ὦι",
  ["ᾯ"] = "ὧι", ["ᾲ"] = "ὰι", ["ᾳ"] = "αι", ["ᾴ"] = "άι", ["ᾶ"] = "ᾶ",
  ["ᾷ"] = "ᾶι", ["Ᾰ"] = "ᾰ", ["Ᾱ"] = "ᾱ", ["Ὰ"] = "ὰ", ["Ά"] = "ά",
  ["ᾼ"] = "αι", ["ι"] = "ι", ["ῂ"] = "ὴι", ["ῃ"] = "ηι", ["ῄ"] = "ήι",
  ["ῆ"] = "ῆ", ["ῇ"] = "ῆι", ["ῌ"] = "ηι", ["ῒ"] = "ῒ", ["ΐ"] = "ΐ",
  ["ῖ"] = "ῖ", ["ῗ"] = "ῗ", ["Ῐ"] = "ῐ", ["Ῑ"] = "ῑ", ["Ὶ"] = "ὶ",
  ["Ί"] = "ί", ["ῢ"] = "ῢ", ["ΰ"] = "ΰ", ["ῤ"] = "ῤ", ["ῦ"] = "ῦ",
  ["ῧ"] = "ῧ", ["Ῠ"] = "ῠ", ["Ῡ"] = "ῡ", ["Ὺ"] = "ὺ", ["Ύ"] = "ύ",
  ["Ῥ"] = "ῥ", ["ῲ"] = "ὼι", ["ῳ"] = "ωι", ["ῴ"] = "ώι", ["ῶ"] = "ῶ",
  ["ῷ"] = "ῶι", ["Ὸ"] = "ὸ", ["Ό"] = "ό", ["Ὼ"] = "ὼ", ["Ώ"] = "ώ",
  ["ῼ"] = "ωι", ["Ω"] = "ω", ["K"] = "k", ["Å"] = "å", ["Ⅎ"] = "ⅎ",
  ["Ↄ"] = "ↄ", ["Ⱡ"] = "ⱡ", ["Ɫ"] = "ɫ", ["Ᵽ"] = "ᵽ", ["Ɽ"] = "ɽ",
  ["Ɑ"] = "ɑ", ["Ɱ"] = "ɱ", ["Ɐ"] = "ɐ", ["Ɒ"] = "ɒ", ["Ⱳ"] = "ⱳ",
  ["Ⱶ"] = "ⱶ", ["Ȿ"] = "ȿ", ["Ɀ"] = "ɀ", ["Ⳬ"] = "ⳬ", ["Ⳮ"] = "ⳮ",
  ["Ⳳ"] = "ⳳ", ["Ꝺ"] = "ꝺ", ["Ꝼ"] = "ꝼ", ["Ᵹ"] = "ᵹ", ["Ꞌ"] = "ꞌ",
  ["Ɥ"] = "ɥ", ["Ꞑ"] = "ꞑ", ["Ꞓ"] = "ꞓ", ["Ɦ"] = "ɦ", ["Ɜ"] = "ɜ",
  ["Ɡ"] = "ɡ", ["Ɬ"] = "ɬ", ["Ɪ"] = "ɪ", ["Ʞ"] = "ʞ", ["Ʇ"] = "ʇ",
  ["Ʝ"] = "ʝ", ["Ꭓ"] = "ꭓ", ["Ꞔ"] = "ꞔ", ["Ʂ"] = "ʂ", ["Ᶎ"] = "ᶎ",
  ["Ꟈ"] = "ꟈ", ["Ꟊ"] = "ꟊ", ["Ɤ"] = "ɤ", ["Ƛ"] = "ƛ", ["Ꟶ"] = "ꟶ",
  ["ﬀ"] = "ff", ["ﬁ"] = "fi", ["ﬂ"] = "fl", ["ﬃ"] = "ffi", ["ﬄ"] = "ffl",
  ["ﬅ"] = "st", ["ﬆ"] = "st", ["ﬓ"] = "մն", ["ﬔ"] = "մե", ["ﬕ"] = "մի",
  ["ﬖ"] = "վն", ["ﬗ"] = "մխ", ["𐖔"] = "𐖻", ["𐖕"] = "𐖼",
}
for _, range in ipairs(fold_ranges) do
  for c = range[1], range[2], range[3] do
    folds[utf8.char(c)] = utf8.char(c + range[4])
  end
end

function M.casefold(text)
  if not text:find("[\128-\255]") then return text:lower() end
  return (text:gsub(utf8.charpattern, folds))
end

return M
