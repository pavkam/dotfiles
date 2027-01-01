-- Pictures on the board as artifacts: where they come from (the clipboard, or
-- files that were pasted or dropped as paths), how they are sent to the board
-- (op attach_image) and how they come back to be opened (op attachment).
-- The viewer owns the screen and the requests: this file holds what is
-- decided without one, so that it can be tested alone. See "Images" in README.md.
return function(ui)
  local clipboard = require("dot.tools.clipboard")
  local images = { limit = 20 * 1024 * 1024, clipboard = clipboard }

  -- 1.2 MB, 340 KB or 12 B.
  function images.size_text(bytes)
    bytes = tonumber(bytes) or 0
    if bytes >= 1024 * 1024 then return ("%.1f MB"):format(bytes / (1024 * 1024)) end
    if bytes >= 1024 then return ("%d KB"):format(math.floor(bytes / 1024 + 0.5)) end
    return ("%d B"):format(bytes)
  end

  local kinds = { png = "PNG", jpeg = "JPEG", gif = "GIF", webp = "WebP", bmp = "BMP", tiff = "TIFF",
    heic = "HEIC", heif = "HEIC" }
  -- PNG, from image/png.
  function images.type_text(mime)
    local name = type(mime) == "string" and mime:lower():match("^image/x?%-?([%w]+)")
    return name and (kinds[name] or name:upper()) or nil
  end

  -- 1.2 MB, 800x600 (the picture itself may be too small or odd for a header to say).
  function images.detail_text(attachment, dimensions)
    if type(attachment) ~= "table" then return "" end
    local parts = { images.size_text(attachment.size) }
    if dimensions ~= false and attachment.width and attachment.height then
      parts[#parts + 1] = attachment.width .. "x" .. attachment.height
    end
    return table.concat(parts, ", ")
  end

  -- The name of a picture that came from the clipboard.
  local extensions = { jpeg = "jpg", tiff = "tiff" }
  function images.pasted_name(now, mime)
    local kind = type(mime) == "string" and mime:lower():match("^image/x?%-?([%w]+)") or "png"
    return os.date("pasted-%Y%m%d-%H%M%S", now) .. "." .. (extensions[kind] or kind)
  end

  -- Paths ---------------------------------------------------------------------

  local picture_files = { png = true, jpg = true, jpeg = true, gif = true, webp = true, bmp = true, tif = true,
    tiff = true, heic = true, heif = true }

  -- A path as a terminal pastes it: quoted, escaped with backslashes, or a file:// URL.
  local function path_of(line)
    local quote = line:match("^(['\"])")
    if quote and #line >= 2 and line:sub(-1) == quote then line = line:sub(2, -2) end
    local url = line:match("^file://[^/]*(/.*)$")
    if url then
      return (url:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end))
    end
    line = line:gsub("\\(.)", "%1")
    local home = os.getenv("HOME")
    if home and home ~= "" and (line == "~" or line:sub(1, 2) == "~/") then line = home .. line:sub(2) end
    return line
  end

  -- A regular file with something in it. A folder opens too, but has nothing to read.
  local function readable(path)
    local file = io.open(path, "rb")
    if not file then return false end
    local byte = file:read(1)
    file:close()
    return byte ~= nil
  end

  -- The picture files that pasted text names, one on each line, or nil when any line is
  -- something else: then it is text, and whoever pasted it meant text.
  function images.parse_paths(text)
    if type(text) ~= "string" or text == "" or #text > 16384 then return nil end
    local found = {}
    for line in text:gmatch("[^\r\n]+") do
      line = line:match("^%s*(.-)%s*$")
      if line ~= "" then
        local path = path_of(line)
        local extension = path:match("%.(%w+)$")
        if path:sub(1, 1) ~= "/" or not extension or not picture_files[extension:lower()] or path:find("%z")
            or not readable(path) then
          return nil
        end
        found[#found + 1] = { path = path, name = path:match("([^/]+)$") }
        if #found > 20 then return nil end
      end
    end
    return #found > 0 and found or nil
  end

  -- Reading --------------------------------------------------------------------

  -- A system for the clipboard tools that runs a command through exec, which waits for it
  -- without holding up the screen.
  local function system(exec)
    local real = ui.here()
    return {
      run = function(_, argv, options)
        local result, err = exec(argv, options)
        return result or { ok = false, stdout = "", stderr = tostring(err or "Command failed") }
      end,
      which = function(_, name) return real:which(name) end,
      getenv = function(_, name) return os.getenv(name) end,
    }
  end

  local function file_size(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local size = file:seek("end")
    file:close()
    return size
  end

  -- The bytes of a file as base64, through the system's own tool. Plain Lua is the way
  -- when there is none.
  local function encode_file(exec, path)
    local result = exec({ "sh", "-c", 'base64 < "$1" | tr -d "\\n"', "sh", path }, { timeout = 60 })
    local data = result and result.ok and type(result.stdout) == "string" and result.stdout:gsub("%s+", "") or ""
    if data ~= "" then return data end
    local file = io.open(path, "rb")
    if not file then return nil, "Cannot read the file" end
    local bytes = file:read("*a")
    file:close()
    return clipboard.base64_encode(bytes)
  end

  local function too_large(who)
    return (who and who .. " is too" or "The image is too") .. " large (over 20 MiB)"
  end

  -- What to send for one source: { name, data, title?, size } or nil and a reason.
  -- A source is { clipboard = true } or { path = "/p/a.png", name = "a.png" }.
  function images.load(exec, source)
    if source.clipboard then
      local data, mime, size = clipboard.read_image_base64(system(exec))
      if not data then return nil, mime end
      if (size or clipboard.base64_size(data)) > images.limit then return nil, too_large() end
      return { name = images.pasted_name(os.time(), mime), title = "Pasted image", data = data, size = size }
    end
    local size = file_size(source.path)
    if not size then return nil, source.name .. ": cannot read the file" end
    if size > images.limit then return nil, too_large(source.name) end
    local data, problem = encode_file(exec, source.path)
    if not data then return nil, source.name .. ": " .. problem end
    return { name = source.name, data = data, size = size }
  end

  -- Attach every source of request.images to request.id, one op each. send(payload) returns
  -- the board's answer, or nil and why. One that fails does not stop the others.
  -- Returns { attached = { answers }, problems = { text }, id, kind }.
  function images.attach(exec, request, send)
    local outcome = { attached = {}, problems = {}, id = request.id, kind = request.kind }
    for _, source in ipairs(request.images) do
      local item, why = images.load(exec, source)
      if not item then
        outcome.problems[#outcome.problems + 1] = why
      else
        local data, problem = send({ op = "attach_image", id = request.id, name = item.name, title = item.title,
          data = item.data })
        if data then
          outcome.attached[#outcome.attached + 1] = data
        else
          local label = source.name and source.name .. ": " or ""
          outcome.problems[#outcome.problems + 1] = label .. tostring(problem)
        end
      end
    end
    return outcome
  end

  -- The words for what attach did: text and kind of notice, or nil when nothing happened.
  function images.notice(outcome)
    local where = (outcome.kind or "item") .. " #" .. outcome.id
    local count, problems = #outcome.attached, outcome.problems
    if count == 0 then
      if #problems == 0 then return end
      return table.concat(problems, "; "), "warning"
    end
    local text
    if count == 1 then
      local attachment = outcome.attached[1].attachment
      local detail = images.detail_text(attachment)
      text = "Attached image" .. (detail ~= "" and " (" .. detail .. ")" or "") .. " to " .. where
    else
      local total = 0
      for _, answer in ipairs(outcome.attached) do
        total = total + (type(answer.attachment) == "table" and tonumber(answer.attachment.size) or 0)
      end
      text = ("Attached %d images (%s) to %s"):format(count, images.size_text(total), where)
    end
    if #problems > 0 then
      return text .. ". " .. #problems .. " failed: " .. table.concat(problems, "; "), "warning"
    end
    return text, "success"
  end

  -- Opening ----------------------------------------------------------------------

  -- The file name on the board's disk that an image artifact stands for.
  function images.stored_name(artifact)
    local name = type(artifact.location) == "string" and artifact.location:match("^attachment:(.+)$")
    name = name or type(artifact.attachment) == "table" and artifact.attachment.name
    if type(name) ~= "string" or #name > 160 or not name:match("^[%w][%w._%-]*$") then return nil end
    return name
  end

  function images.is_image(artifact)
    return artifact.kind == "image" and images.stored_name(artifact) ~= nil
  end

  function images.cache_dir()
    local base = os.getenv("XDG_CACHE_HOME")
    if not base or base == "" then base = (os.getenv("HOME") or "") .. "/.cache" end
    return base .. "/rex/tasks-attachments"
  end

  -- The file on this computer's disk when the board is here: .tasks/.attachments in the folder
  -- of the repository, or in one above it. Nil when it is not there.
  function images.local_file(folder, name, size)
    if type(folder) ~= "string" or folder:sub(1, 1) ~= "/" then return nil end
    local dir = folder:gsub("/+$", "")
    for _ = 1, 40 do
      local path = dir .. "/.tasks/.attachments/" .. name
      local found = file_size(path)
      if found and (size == nil or found == size) then return path end
      if dir == "" then return nil end
      dir = dir:match("^(.*)/[^/]*$") or ""
    end
  end

  -- A copy of the file in the cache, kept under its stored name (the name holds the hash of
  -- the bytes, so one that is there is the same picture). ask(request) reads from the board.
  -- Returns the path, or nil and why.
  function images.fetch(exec, ask, artifact, item, size)
    local name = images.stored_name(artifact)
    if not name then return nil, "This image has no file on the board" end
    local directory = images.cache_dir()
    local path = directory .. "/" .. name
    local have = file_size(path)
    if have and have > 0 and (size == nil or have == size) then return path end
    local reply, problem = ask({ op = "attachment", artifact = artifact.id, id = item })
    if not reply then return nil, problem end
    if type(reply.data) ~= "string" then return nil, "The board sent no image data" end
    local bytes, invalid = clipboard.base64_decode(reply.data)
    if not bytes then return nil, invalid end
    if reply.size and reply.size ~= #bytes then return nil, "The image arrived incomplete. Try again" end
    local made = exec({ "install", "-d", "-m", "700", "--", directory }, { timeout = 10 })
    if not made or not made.ok then return nil, "Cannot create " .. directory end
    local partial = path .. ".part"
    local file, why = io.open(partial, "wb")
    if not file then return nil, "Cannot save the image: " .. tostring(why) end
    local written, failure = file:write(bytes)
    file:close()
    if not written or not os.rename(partial, path) then
      os.remove(partial)
      return nil, "Cannot save the image: " .. tostring(failure or directory)
    end
    return path
  end

  return images
end
