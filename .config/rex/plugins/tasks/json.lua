-- JSON used by both the wire protocol and the Python-compatible board documents.
local json = {}
json.null = setmetatable({}, {__tostring = function() return "null" end})

local array_mt = {}
local integer_mt = {__tostring = function(n) return n.digits end}
local member_order = setmetatable({}, {__mode = "k"})

function json.array(t)
    return setmetatable(t or {}, array_mt)
end

function json.is_array(t)
    return type(t) == "table" and (getmetatable(t) == array_mt or rawget(t, 1) ~= nil)
end

local escapes = {
    ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f',
    ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t',
}

local function check_utf8(s)
    if not utf8.len(s) or s:find('\237[\160-\191][\128-\191]') then
        error("Invalid UTF-8 in JSON string", 0)
    end
end

local function quote(s)
    check_utf8(s)
    return '"' .. s:gsub('[%z\1-\31\\"]', function(c)
        return escapes[c] or string.format("\\u%04x", c:byte())
    end) .. '"'
end

-- Find the shortest decimal that round-trips, then use Python's repr thresholds.
-- Lua's tostring may use too few digits or choose a different exponent notation.
local function decimal(n)
    if math.type(n) == "integer" then return tostring(n) end
    if n ~= n or math.abs(n) == math.huge then error("Non-finite JSON number", 0) end
    if n == 0 then return 1 / n < 0 and "-0.0" or "0.0" end
    local magnitude, mantissa, exponent = math.abs(n)
    for digits = 0, 16 do
        local candidate = string.format("%." .. digits .. "e", magnitude)
        if tonumber(candidate) == magnitude then
            mantissa, exponent = candidate:match("^([^e]+)e(.*)$")
            exponent = tonumber(exponent)
            break
        end
    end
    local digits = mantissa:gsub("%D", ""):gsub("0+$", "")
    local sign = n < 0 and "-" or ""
    if exponent < -4 or exponent >= 16 then
        local tail = #digits > 1 and "." .. digits:sub(2) or ""
        return sign .. digits:sub(1, 1) .. tail .. string.format("e%+03d", exponent)
    end
    local point = exponent + 1
    if point <= 0 then return sign .. "0." .. string.rep("0", -point) .. digits end
    if point >= #digits then return sign .. digits .. string.rep("0", point - #digits) .. ".0" end
    return sign .. digits:sub(1, point) .. "." .. digits:sub(point + 1)
end

local function serialize(value, pretty, inline)
    local active = {}
    local function encode(v, depth)
        if v == json.null then return "null" end
        local kind = type(v)
        if kind == "string" then return quote(v) end
        if kind == "number" then return decimal(v) end
        if kind == "boolean" then return tostring(v) end
        if kind ~= "table" then error("Expected a JSON value, got " .. kind, 0) end
        if getmetatable(v) == integer_mt then return v.digits end
        if active[v] then error("Cycle in JSON value", 0) end
        active[v] = true
        local parts, array = {}, json.is_array(v)
        if array then
            local length = 0
            for k in pairs(v) do
                if math.type(k) ~= "integer" or k <= 0 then error("Invalid JSON array index", 0) end
                length = length + 1
            end
            for i = 1, length do parts[i] = encode(v[i], depth + 1) end
        else
            local keys, seen = {}, {}
            -- Python preserves nested member order in YAML front-matter literals.
            if inline and member_order[v] then
                for _, k in ipairs(member_order[v]) do
                    if v[k] ~= nil then
                        keys[#keys + 1], seen[k] = k, true
                    end
                end
            end
            local extra = {}
            for k in pairs(v) do
                if type(k) ~= "string" then error("Expected a string key in JSON object", 0) end
                if not seen[k] then extra[#extra + 1] = k end
            end
            table.sort(extra)
            for _, k in ipairs(extra) do keys[#keys + 1] = k end
            local colon = (pretty or inline) and ": " or ":"
            for i, k in ipairs(keys) do parts[i] = quote(k) .. colon .. encode(v[k], depth + 1) end
        end
        active[v] = nil
        local open, close = array and "[" or "{", array and "]" or "}"
        if pretty and #parts > 0 then
            local indent = "\n" .. string.rep("  ", depth)
            local next_line = indent .. "  "
            return open .. next_line .. table.concat(parts, "," .. next_line) .. indent .. close
        end
        return open .. table.concat(parts, inline and ", " or ",") .. close
    end
    return encode(value, 0)
end

function json.encode(value, pretty)
    return serialize(value, pretty, false)
end

function json.inline(value)
    return serialize(value, false, true)
end

local unescape = {['"'] = '"', ['\\'] = '\\', ['/'] = '/', b = '\b', f = '\f', n = '\n', r = '\r', t = '\t'}

function json.decode(s)
    if type(s) ~= "string" then error("Expected JSON text", 0) end
    check_utf8(s)
    local pos = 1
    local function fail(message)
        error(message .. " at byte " .. pos, 0)
    end
    local function whitespace()
        local _, last = s:find("^[ \t\r\n]*", pos)
        pos = last + 1
    end
    local function hex4()
        local h = s:sub(pos, pos + 3)
        if #h ~= 4 or h:find("[^0-9a-fA-F]") then fail("Invalid Unicode escape") end
        pos = pos + 4
        return tonumber(h, 16)
    end
    local function string_value()
        local parts = {}
        pos = pos + 1
        while true do
            local stop = s:find('[%z\1-\31\\"]', pos)
            if not stop then fail("Unterminated JSON string") end
            local span, char = s:sub(pos, stop - 1), s:sub(stop, stop)
            pos = stop + 1
            if char == '"' and #parts == 0 then return span end
            parts[#parts + 1] = span
            if char == '"' then return table.concat(parts) end
            if char ~= '\\' then fail("Control character in JSON string") end
            local escape = s:sub(pos, pos)
            pos = pos + 1
            if escape == "u" then
                local code = hex4()
                if code >= 0xd800 and code <= 0xdbff then
                    if s:sub(pos, pos + 1) ~= "\\u" then fail("Missing low surrogate") end
                    pos = pos + 2
                    local low = hex4()
                    if low < 0xdc00 or low > 0xdfff then fail("Invalid low surrogate") end
                    code = 0x10000 + (code - 0xd800) * 0x400 + low - 0xdc00
                elseif code >= 0xdc00 and code <= 0xdfff then
                    fail("Unexpected low surrogate")
                end
                parts[#parts + 1] = utf8.char(code)
            elseif unescape[escape] then
                parts[#parts + 1] = unescape[escape]
            else
                fail("Invalid JSON escape")
            end
        end
    end
    local function number_value()
        local first = pos
        if s:byte(pos) == 45 then pos = pos + 1 end
        local _, last = s:find("^%d+", pos)
        if not last or (s:byte(pos) == 48 and last ~= pos) then fail("Invalid JSON number") end
        pos = last + 1
        local floating = false
        if s:byte(pos) == 46 then
            floating = true
            _, last = s:find("^%d+", pos + 1)
            if not last then fail("Expected digits after decimal point") end
            pos = last + 1
        end
        local c = s:byte(pos)
        if c == 69 or c == 101 then
            floating = true
            _, last = s:find("^[+-]?%d+", pos + 1)
            if not last then fail("Expected exponent") end
            pos = last + 1
        end
        local literal = s:sub(first, pos - 1)
        local n = tonumber(literal)
        if not floating and math.type(n) ~= "integer" then
            -- Keep otherwise unrepresentable integer literals exact in opaque documents.
            return setmetatable({digits = literal}, integer_mt)
        end
        if not n or math.abs(n) == math.huge then fail("JSON number out of range") end
        return n
    end
    local parse
    function parse()
        whitespace()
        local char = s:sub(pos, pos)
        if char == '"' then return string_value() end
        if char == "-" or char:match("%d") then return number_value() end
        if char == "[" or char == "{" then
            local array = char == "["
            local close, t = array and "]" or "}", array and json.array() or {}
            pos = pos + 1
            whitespace()
            if s:sub(pos, pos) ~= close then
                local order = {}
                repeat
                    if array then
                        t[#t + 1] = parse()
                    else
                        if s:sub(pos, pos) ~= '"' then fail("Expected JSON object key") end
                        local key = string_value()
                        if t[key] == nil then order[#order + 1] = key end
                        whitespace()
                        if s:sub(pos, pos) ~= ":" then fail("Expected ':'") end
                        pos = pos + 1
                        t[key] = parse()
                    end
                    whitespace()
                    char = s:sub(pos, pos)
                    if char == close then break end
                    if char ~= "," then fail("Expected ',' or '" .. close .. "'") end
                    pos = pos + 1
                    whitespace()
                until false
                if not array and #order > 1 then member_order[t] = order end
            end
            pos = pos + 1
            return t
        end
        for literal, value in pairs({["true"] = true, ["false"] = false, ["null"] = json.null}) do
            if s:sub(pos, pos + #literal - 1) == literal then
                pos = pos + #literal
                return value
            end
        end
        fail("Expected JSON value")
    end
    local result = parse()
    whitespace()
    if pos <= #s then fail("Unexpected trailing content") end
    return result
end

return json
