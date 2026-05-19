-- QuickFix: abstraction over neovim's quickfix and location lists.
-- Wraps vim.fn.getqflist/setqflist into a clean API.

local QuickFix = Class('QuickFix')

function QuickFix:init() end

--- Get the quickfix list items.
---@return table[]
function QuickFix:items()
    return vim.fn.getqflist()
end

--- Set the quickfix list.
---@param items table[] # list of {filename, lnum, col, text} items
---@param opts { title?: string, action?: string }|nil
function QuickFix:set(items, opts)
    opts = opts or {}
    vim.fn.setqflist({}, opts.action or ' ', {
        title = opts.title or 'QuickFix',
        items = items,
    })
    -- Emit IDEQuickFixChanged so reactive consumers can update (#1130)
    pcall(vim.api.nvim_exec_autocmds, 'User',
        { pattern = 'IDEQuickFixChanged', modeline = false })
end

--- Add items to the quickfix list.
---@param items table[]
function QuickFix:add(items)
    self:set(items, { action = 'a' })
end

--- Clear the quickfix list.
function QuickFix:clear()
    vim.fn.setqflist({}, 'r')
    pcall(vim.api.nvim_exec_autocmds, 'User',
        { pattern = 'IDEQuickFixChanged', modeline = false })
end

--- Open the quickfix window.
function QuickFix:open()
    vim.cmd.copen()
end

--- Close the quickfix window.
function QuickFix:close()
    vim.cmd.cclose()
end

--- Toggle the quickfix window.
function QuickFix:toggle()
    local wins = vim.fn.getqflist({ winid = 0 })
    if wins.winid ~= 0 then
        self:close()
    else
        self:open()
    end
end

--- Jump to the next quickfix entry.
function QuickFix:next()
    pcall(vim.cmd.cnext)
end

--- Jump to the previous quickfix entry.
function QuickFix:prev()
    pcall(vim.cmd.cprev)
end

--- Count of quickfix items.
---@return integer
function QuickFix:count()
    return #self:items()
end

--- Populate from diagnostics.
---@param opts { bufnr?: integer, severity?: integer, title?: string }|nil
function QuickFix:from_diagnostics(opts)
    opts = opts or {}
    if opts.bufnr then
        -- vim.diagnostic.setqflist silently ignores bufnr (#1046); use get()+toqflist() instead.
        local filter = opts.severity and { severity = opts.severity } or nil
        local diags = vim.diagnostic.get(opts.bufnr, filter)
        local items = vim.diagnostic.toqflist(diags)
        vim.fn.setqflist({}, 'r', { title = opts.title or 'Diagnostics', items = items })
    else
        vim.diagnostic.setqflist(opts)
    end
end

--- Get the location list for a window.
---@param winid integer|nil # window id (0 or nil for current)
---@return table[]
function QuickFix:loclist(winid)
    return vim.fn.getloclist(winid or 0)
end

--- Set the location list for a window.
---@param winid integer|nil
---@param items table[]
---@param opts { title?: string }|nil
function QuickFix:set_loclist(winid, items, opts)
    opts = opts or {}
    vim.fn.setloclist(winid or 0, {}, ' ', {
        title = opts.title or 'Location List',
        items = items,
    })
end

--- Get details of a quickfix/location list by handle type.
---@param handle 'c'|'l' # 'c' for quickfix, 'l' for location list
---@return { id: integer, items: table[], window: integer|nil }|nil
function QuickFix:_list_details(handle)
    if handle == 'c' then
        local d = vim.fn.getqflist({ id = 0, idx = 0, items = 1 })
        return d.id ~= 0 and { id = d.id, items = d.items, window = nil } or nil
    else
        local win = vim.api.nvim_get_current_win()
        local d = vim.fn.getloclist(win, { id = 0, idx = 0, items = 1 })
        return d.id ~= 0 and { id = d.id, items = d.items, window = win } or nil
    end
end

--- Clear a quickfix or location list.
---@param handle 'c'|'l'
function QuickFix:clear_list(handle)
    local list = self:_list_details(handle)
    if not list then return end
    if list.window then
        vim.fn.setloclist(list.window, {}, 'r', { id = list.id, items = {} })
    else
        vim.fn.setqflist({}, 'r', { id = list.id, items = {} })
    end
end

--- Toggle a quickfix or location list window.
---@param handle 'c'|'l'
---@param open boolean
function QuickFix:toggle_list(handle, open)
    if handle == 'c' then
        vim.cmd('silent! ' .. (open and 'copen' or 'cclose'))
    else
        local list = self:_list_details(handle)
        if list and list.window then
            vim.api.nvim_win_call(list.window, function()
                vim.cmd('silent! ' .. (open and 'lopen' or 'lclose'))
            end)
        else
            vim.cmd('silent! ' .. (open and 'lopen' or 'lclose'))
        end
    end
end

--- Get the focused list type from the current window.
---@return 'c'|'l'|nil
function QuickFix:focused_list()
    local info = vim.fn.getwininfo(vim.api.nvim_get_current_win())[1]
    if info.quickfix == 0 then return nil end
    return info.loclist == 0 and 'c' or 'l'
end

--- Delete an item at a given index from a list.
---@param handle 'c'|'l'
---@param index integer
---@return integer # remaining item count
function QuickFix:delete_at(handle, index)
    local list = self:_list_details(handle)
    if not list then return 0 end
    if index >= 1 and index <= #list.items then
        table.remove(list.items, index)
        if list.window then
            vim.fn.setloclist(list.window, {}, 'r', { id = list.id, items = list.items })
        else
            vim.fn.setqflist({}, 'r', { id = list.id, items = list.items })
        end
    end
    return #list.items
end

--- Add the cursor position to a quickfix or location list.
---@param handle 'c'|'l'
---@param win_id? integer
---@param opts? { title?: string }
function QuickFix:add_at_cursor(handle, win_id, opts)
    opts = opts or {}
    -- Use IDE Window + Buffer abstractions instead of raw vim.api (#850)
    local Window = require 'ide.Window'
    local Buffer = require 'ide.Buffer'
    local win = win_id and Window.get(win_id) or Window.current()
    local pos = win:cursor()
    local buf = win:buffer()
    local line = buf:line(pos.row) or '<empty>'
    local entry = {
        bufnr = buf:id(),
        lnum = pos.row,
        col = pos.col,
        text = line,
        filename = buf:path() or buf:name() or '',
    }

    local list = self:_list_details(handle) or { id = 0 }
    if list.window then
        vim.fn.setloclist(list.window, {}, 'a', { id = list.id, items = { entry }, title = opts.title })
    else
        vim.fn.setqflist({}, 'a', { id = list.id, items = { entry }, title = opts.title })
    end
    -- Capture current window BEFORE toggle_list changes focus (#1043).
    -- winnr('#') is unreliable after copen changes the window stack.
    local prev = Window.current()
    self:toggle_list(handle, true)
    if prev and prev:is_valid() then prev:focus() end
end

--- Remove a file from all quickfix and location lists.
---@param file string
function QuickFix:forget(file)
    local Buffer = require 'ide.Buffer'
    for i = 1, 10 do
        local d = vim.fn.getqflist({ nr = i, id = 0, items = 1 })
        if not d.id or d.id == 0 then break end
        local filtered = vim.tbl_filter(function(item)
            local item_file = item.filename
            if (not item_file or item_file == '') and item.bufnr and item.bufnr > 0 then
                -- Use buf:path() for full path — buf:name() returns display name only (#1054).
                local buf = Buffer.get(item.bufnr)
                item_file = (buf and buf:path()) or vim.api.nvim_buf_get_name(item.bufnr) or ''
            end
            -- Resolve symlinks for comparison (macOS: /tmp → /private/tmp)
            local resolved_item = vim.uv.fs_realpath(item_file) or item_file
            local resolved_file = vim.uv.fs_realpath(file) or file
            return resolved_item ~= resolved_file
        end, d.items)
        if #filtered ~= #d.items then
            vim.fn.setqflist({}, 'r', { id = d.id, items = filtered })
        end
    end
end

--- Navigate to an older quickfix list.
---@return boolean # true if navigation succeeded
function QuickFix:older()
    return pcall(vim.cmd, 'colder')
end

--- Navigate to a newer quickfix list.
---@return boolean # true if navigation succeeded
function QuickFix:newer()
    return pcall(vim.cmd, 'cnewer')
end

---@return string
function QuickFix:__tostring()
    return string.format('QuickFix(%d items)', self:count())
end

return QuickFix
