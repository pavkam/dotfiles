-- SessionManager: session save/restore abstraction.
-- Persists vim session, shada, IDE config, quickfix lists,
-- and per-buffer cursor positions.

local EventEmitter = require 'ide.EventEmitter'

local SessionManager = Class('SessionManager')
Class.include(SessionManager, EventEmitter)

function SessionManager:init()
    self._dir = vim.fs.joinpath(vim.fn.stdpath('data') --[[@as string]], 'sessions')
    self._enabled = #vim.api.nvim_list_uis() > 0 and vim.fn.argc() == 0
    -- Note: current() computes session name dynamically; git:root() is cached (#957).
end

--- Whether session persistence is enabled (has UI and no file args).
---@return boolean
function SessionManager:is_enabled()
    return self._enabled
end

--- Detect the current session name based on git root + branch.
---@return string|nil
function SessionManager:current()
    if not self._enabled then return nil end

    local git_root = IDE.git:root()
    local name = git_root or (vim.uv.cwd() or 'default')

    local git_branch = IDE.git:branch()
    if git_branch and git_branch ~= '' then
        name = name .. '-' .. git_branch
    end

    return name
end

--- Encode a session name to a safe file path (#719).
--- Each special char maps to its own hex code to avoid collisions:
---   / → _2F   \ → _5C   : → _3A
---@param name string
---@return string, string, string # session file, shada file, json file
function SessionManager:_files(name)
    local safe = name
        :gsub('/', '_2F')
        :gsub('\\', '_5C')
        :gsub(':', '_3A')
    local base = vim.fs.joinpath(self._dir, safe)
    return base .. '.vim', base .. '.shada', base .. '.json'
end

--- Export quickfix list items to a serializable format.
--- Converts buffer numbers to file paths for persistence.
---@return table[]
function SessionManager:_export_quickfix()
    local items = vim.fn.getqflist()
    local exported = {}
    for _, item in ipairs(items) do
        local file = ''
        if item.bufnr and item.bufnr > 0 and vim.api.nvim_buf_is_valid(item.bufnr) then
            file = vim.api.nvim_buf_get_name(item.bufnr)
        end
        if file ~= '' then
            exported[#exported + 1] = {
                file = file,
                lnum = item.lnum,
                end_lnum = item.end_lnum,
                col = item.col,
                end_col = item.end_col,
                text = item.text,
                type = item.type,
                nr = item.nr,
            }
        end
    end
    return exported
end

--- Import quickfix list items from saved data.
--- Converts file paths back to buffer numbers, skipping missing files.
---@param items table[]
function SessionManager:_import_quickfix(items)
    if not items or #items == 0 then return end
    local restored = {}
    for _, item in ipairs(items) do
        if item.file and vim.fn.filereadable(item.file) == 1 then
            local bufnr = vim.fn.bufadd(item.file)
            if bufnr > 0 then
                restored[#restored + 1] = {
                    bufnr = bufnr,
                    lnum = item.lnum or 0,
                    end_lnum = item.end_lnum,
                    col = item.col or 0,
                    end_col = item.end_col,
                    text = item.text or '',
                    type = item.type or '',
                    nr = item.nr or 0,
                }
            end
        end
    end
    if #restored > 0 then
        vim.fn.setqflist(restored, 'r')
    end
end

--- Collect cursor positions for all normal buffers with files.
---@return table<string, { row: integer, col: integer }>
function SessionManager:_export_cursors()
    local cursors = {}
    for _, id in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(id) and vim.bo[id].buftype == '' then
            local file = vim.api.nvim_buf_get_name(id)
            if file ~= '' then
                local wins = vim.fn.getbufinfo(id)[1].windows
                if wins and #wins > 0 then
                    local ok, pos = pcall(vim.api.nvim_win_get_cursor, wins[1])
                    if ok then
                        cursors[file] = { row = pos[1], col = pos[2] }
                    end
                end
            end
        end
    end
    return cursors
end

--- Restore cursor positions for loaded buffers.
---@param cursors table<string, { row: integer, col: integer }>
function SessionManager:_import_cursors(cursors)
    if not cursors then return end
    for _, id in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(id) and vim.bo[id].buftype == '' then
            local file = vim.api.nvim_buf_get_name(id)
            local pos = cursors[file]
            if pos then
                local wins = vim.fn.getbufinfo(id)[1].windows
                if wins and #wins > 0 then
                    local line_count = vim.api.nvim_buf_line_count(id)
                    local row = math.min(pos.row, line_count)
                    pcall(vim.api.nvim_win_set_cursor, wins[1], { row, pos.col })
                end
            end
        end
    end
end

--- Save the current session (vim session + shada + config + quickfix + cursors).
---@param name string|nil # defaults to current() name
function SessionManager:save(name)
    name = name or self:current() or vim.uv.cwd() or 'default'
    vim.fn.mkdir(self._dir, 'p')

    -- Terminal buffers are excluded by sessionoptions (no 'terminal' in the list).
    -- This prevents mksession from writing terminal buffer entries, so they are
    -- not reopened on restore. The buffers are not deleted — running processes survive (#721).
    -- See lua/options.lua for the sessionoptions setting (#948).
    local session_file, shada_file, custom_file = self:_files(name)

    -- fnameescape() prevents breakage on paths with spaces or special chars (#723).
    -- Capture mksession errors and warn — previously swallowed silently (#1090).
    local mks_ok, mks_err = pcall(vim.cmd, 'mks! ' .. vim.fn.fnameescape(session_file))
    if not mks_ok then
        vim.notify('Session save failed (mksession): ' .. tostring(mks_err), vim.log.levels.WARN)
    end

    -- Only write shada if it's enabled globally (#740)
    -- vim.o.shada == '' means shada is disabled — writing is a no-op that produces an empty file
    if vim.o.shada ~= '' then
        pcall(vim.cmd, 'wshada! ' .. vim.fn.fnameescape(shada_file))
    end

    -- Save IDE config state, quickfix list, and cursor positions
    local custom = {}
    if IDE and IDE.config then
        custom.config = IDE.config:export()
    end
    custom.quickfix = self:_export_quickfix()
    custom.cursors = self:_export_cursors()

    local ok, json = pcall(vim.json.encode, custom)
    if ok and json then
        local write_ok, err = IDE.fs:write(custom_file, json)
        if not write_ok then
            vim.notify('Session save failed: ' .. tostring(err), vim.log.levels.WARN)
        end
    end

    self:emit('save', name)
    pcall(vim.api.nvim_exec_autocmds, 'User',
        { pattern = 'IDESessionSaved', data = { name = name }, modeline = false })
end

--- Restore a saved session (vim session + shada + config + quickfix + cursors).
---@param name string|nil
---@return integer # number of buffers restored
function SessionManager:restore(name)
    name = name or self:current() or vim.uv.cwd() or 'default'
    local session_file, shada_file, custom_file = self:_files(name)

    if not vim.uv.fs_stat(session_file) then return 0 end

    pcall(vim.cmd, 'silent! tabonly!')
    pcall(vim.cmd, 'silent! %bd!')

    -- fnameescape() prevents breakage on paths with spaces (#723)
    if vim.uv.fs_stat(shada_file) and vim.o.shada ~= '' then
        pcall(vim.cmd, 'rshada ' .. vim.fn.fnameescape(shada_file))
    end
    -- Log failures when sourcing session file (#1102)
    local src_ok, src_err = pcall(vim.cmd, 'source ' .. vim.fn.fnameescape(session_file))
    if not src_ok then
        vim.notify('Session restore failed (source): ' .. tostring(src_err), vim.log.levels.WARN)
    end

    -- Restore IDE config state, quickfix list, and cursor positions
    if vim.uv.fs_stat(custom_file) then
        local content = IDE.fs:read(custom_file)
        if content then
            local ok, data = pcall(vim.json.decode, content)
            if ok and data then
                if data.config and IDE.config then
                    pcall(function() IDE.config:import(data.config) end)
                end
                if data.quickfix then
                    pcall(function() self:_import_quickfix(data.quickfix) end)
                end
                if data.cursors then
                    -- Defer cursor restore so buffers are fully loaded.
                    -- IDESessionRestored is emitted AFTER this via the outer vim.schedule below (#1096).
                    pcall(function() self:_import_cursors(data.cursors) end)
                end
            end
        end
    end

    local buf_count = #vim.tbl_filter(function(id)
        return vim.api.nvim_buf_is_valid(id) and vim.bo[id].buftype == '' and vim.api.nvim_buf_get_name(id) ~= ''
    end, vim.api.nvim_list_bufs())

    pcall(function() IDE.ui:redraw() end)
    self:emit('restore', name, buf_count)
    -- Defer IDESessionRestored until next event loop tick so _import_cursors (which
    -- is now synchronous but was previously vim.schedule'd) completes first (#1096).
    local captured_name, captured_count = name, buf_count
    vim.schedule(function()
        pcall(vim.api.nvim_exec_autocmds, 'User',
            { pattern = 'IDESessionRestored',
              data = { name = captured_name, buf_count = captured_count },
              modeline = false })
    end)
    return buf_count
end

--- Check if a session exists.
---@param name string
---@return boolean
function SessionManager:exists(name)
    local session_file = self:_files(name)
    return vim.uv.fs_stat(session_file) ~= nil
end

--- List saved session names.
---@return string[]
function SessionManager:list()
    local result = {}
    if vim.uv.fs_stat(self._dir) then
        for name, _ in vim.fs.dir(self._dir) do
            if name:match('%.vim$') then
                -- Reverse all three encodings from _files() (#953): _2F=/, _5C=\, _3A=:
                result[#result + 1] = name:gsub('%.vim$', '')
                    :gsub('_2F', '/')
                    :gsub('_5C', '\\')
                    :gsub('_3A', ':')
            end
        end
    end
    return result
end

---@return string
function SessionManager:__tostring()
    return string.format('SessionManager(%d sessions)', #self:list())
end

return SessionManager
