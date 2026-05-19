-- WindowList: collection of Window objects with lifecycle tracking.
--
-- Events: 'enter', 'leave', 'open', 'close'

local EventEmitter = require 'ide.EventEmitter'

local WindowList = Class('WindowList')
Class.include(WindowList, EventEmitter)

function WindowList:init()
    -- No local cache: delegate to Window.get() which maintains a global identity-stable
    -- cache. A per-WindowList cache caused identity divergence when Window._evict ran
    -- independently, creating two different Window objects for the same window id (#1035).
end

--- Get or create a Window wrapper.
---@param id integer
---@return Window|nil
function WindowList:get(id)
    local Window = require 'ide.Window'
    return Window.get(id)
end

--- The current window.
---@return Window
function WindowList:current()
    local win = self:get(vim.api.nvim_get_current_win())
    if not win then
        local Window = require 'ide.Window'
        return Window.get(vim.api.nvim_get_current_win()) or Window(vim.api.nvim_get_current_win())
    end
    return win
end

--- All valid windows.
---@return Window[]
function WindowList:all()
    local result = {}
    for _, id in ipairs(vim.api.nvim_list_wins()) do
        local win = self:get(id)
        if win then
            table.insert(result, win)
        end
    end
    return result
end

--- Iterator over all valid windows.
---@return fun(): Window|nil
function WindowList:iter()
    local windows = self:all()
    local i = 0
    return function()
        i = i + 1
        return windows[i]
    end
end

---@return integer
function WindowList:count()
    return #self:all()
end

--- Get all non-floating windows — excludes popups, floats, and other transient UI (#807).
---@return Window[]
function WindowList:visible_windows()
    local Window = require 'ide.Window'
    local result = {}
    for _, id in ipairs(vim.api.nvim_list_wins()) do
        local cfg = vim.api.nvim_win_get_config(id)
        if cfg.relative == '' then
            result[#result + 1] = Window.get(id)
        end
    end
    return result
end

--- Wire up autocommands for window lifecycle.
function WindowList:_wire_events()
    vim.api.nvim_create_autocmd('WinEnter', {
        callback = function()
            local win = self:current()
            local win_id = win and win:id()
            win:emit('enter')
            self:emit('enter', win)
            pcall(vim.api.nvim_exec_autocmds, 'User',
                { pattern = 'IDEWindowEnter', data = { win = win_id }, modeline = false })
        end,
    })

    vim.api.nvim_create_autocmd('WinLeave', {
        callback = function()
            -- WinLeave fires AFTER the window switch — nvim_get_current_win() returns
            -- the NEW window. Use winnr('#') to get the window that was just left (#805).
            -- Guard: winnr('#') returns 0 when there's no previous window (startup, first
            -- window). win_getid(0) would return current window — wrong. (#1013)
            local prev = vim.fn.winnr('#')
            if prev == 0 then return end
            local win_id = vim.fn.win_getid(prev)
            -- self._cache was removed in #1035; use get() for the identity-stable Window (#1103)
            local win = self:get(win_id)
            if win then
                win:emit('leave')
                self:emit('leave', win)
                pcall(vim.api.nvim_exec_autocmds, 'User',
                    { pattern = 'IDEWindowLeave', data = { win = win_id }, modeline = false })
            end
        end,
    })

    vim.api.nvim_create_autocmd('WinNew', {
        callback = function()
            local win = self:current()
            local win_id = win and win:id()
            self:emit('open', win)
            pcall(vim.api.nvim_exec_autocmds, 'User',
                { pattern = 'IDEWindowOpened', data = { win = win_id }, modeline = false })
        end,
    })

    vim.api.nvim_create_autocmd('WinClosed', {
        callback = function(args)
            local win_id = tonumber(args.match)
            if win_id then
                local Window = require 'ide.Window'
                -- Retrieve the Window object BEFORE evicting the global cache (#1035).
                -- WinClosed fires after close; nvim_win_is_valid may still return true
                -- briefly, so Window.get(win_id) may return a cached object. If not
                -- cached/valid, we skip emission — no object to pass to listeners.
                local ok, win = pcall(Window.get, win_id)
                if not ok then win = nil end
                Window._evict(win_id)
                if win then
                    self:emit('close', win)
                    pcall(vim.api.nvim_exec_autocmds, 'User',
                        { pattern = 'IDEWindowClosed', data = { win = win_id }, modeline = false })
                end
            end
        end,
    })
end

---@return string
function WindowList:__tostring()
    return string.format('WindowList(%d windows)', self:count())
end

return WindowList
