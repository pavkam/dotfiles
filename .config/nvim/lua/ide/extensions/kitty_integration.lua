-- Kitty terminal integration: theme sync, title sync, desktop notifications,
-- tab/window management with picker.
-- Provides Kitty-native features for users running Kitty terminal emulator.

local Extension = require 'ide.Extension'
local Buffer = require 'ide.Buffer'
local Timer = require 'ide.Timer'
local SelectPicker = require 'ide.toolkit.SelectPicker'

local KittyIntegration = Class('KittyIntegration', Extension)

function KittyIntegration:init()
    Extension.init(self, 'KittyIntegration')
    -- Cache detection at init — KITTY_WINDOW_ID is the canonical identifier (#885)
    -- KITTY_PID is a process ID that changes across restarts and isn't kitty-specific
    self._in_kitty = vim.env.KITTY_WINDOW_ID ~= nil
        or vim.env.TERM == 'xterm-kitty'
    self._title_debounce = nil  -- stoppable handle; set in on_register
end

--- Whether we are running inside a Kitty terminal.
---@return boolean
function KittyIntegration:in_kitty()
    return self._in_kitty
end

--- Run a kitten command asynchronously (fire-and-forget or with callback).
---@param args string[]
---@param callback? fun(stdout: string)
function KittyIntegration:_kitten_run_async(args, callback)
    if not self:in_kitty() then return end

    local listen = vim.env.KITTY_LISTEN_ON
    if not listen or listen == '' then return end

    local full_args = { '@', '--to=' .. listen }

    for _, a in ipairs(args) do
        full_args[#full_args + 1] = a
    end

    IDE.shell:run('kitten', full_args, nil, function(result)
        if result.code == 0 then
            if callback then callback(result.stdout) end
        else
            -- Log failures so stale/invalid KITTY_LISTEN_ON sockets don't silently drop (#1070).
            IDE.ui:debug('kitten command failed (code=' .. result.code .. '): ' .. (result.stderr or ''))
        end
    end)
end

-- ── Terminal title sync ─────────────────────────────────────────────

--- Update the Kitty tab title to reflect the current project and file.
function KittyIntegration:_update_title()
    if not self:in_kitty() then return end

    local proj = IDE:project()
    local project_name = proj and proj:name() or ''
    local buf = Buffer.current()
    local file_name = buf and buf:name() or ''

    local title
    if project_name ~= '' and file_name ~= '' then
        title = project_name .. ' - ' .. file_name
    elseif project_name ~= '' then
        title = project_name
    elseif file_name ~= '' then
        title = file_name
    else
        title = 'nvim'
    end

    self:_kitten_run_async({ 'set-tab-title', title })
end

-- ── Theme sync ──────────────────────────────────────────────────────

--- Push theme colors to Kitty using a colors config file (#899).
--- Dynamically finds the kitty config based on the current colorscheme name.
--- Falls back through: ~/.config/kitty/<theme>.conf, ~/.config/kitty/theme.conf
function KittyIntegration:sync_theme()
    if not self:in_kitty() then return end

    local theme_name = IDE.theme and IDE.theme:colorscheme() or 'theme'
    local candidates = {
        IDE.fs:normalize('~/.config/kitty/' .. theme_name .. '.conf'),
        IDE.fs:normalize('~/.config/kitty/theme.conf'),
        IDE.fs:normalize('~/.config/kitty/colors.conf'),
    }
    for _, colors_file in ipairs(candidates) do
        if vim.uv.fs_stat(colors_file) then
            self:_kitten_run_async({ 'set-colors', '--all', '--configured', colors_file })
            return
        end
    end
end

-- ── Desktop notifications ───────────────────────────────────────────

--- Send a desktop notification via Kitty.
---@param title? string
---@param body? string
function KittyIntegration:notify(title, body)
    if not self:in_kitty() then return end
    IDE.shell:run('kitten', { 'notify', '--app-name', 'IDE', title or '', body or '' })
end

-- ── Tab/window management ──────────────────────────────────────────

--- List all Kitty OS windows, tabs and their inner windows.
--- Calls back with the parsed JSON array from `kitten @ ls`.
---@param callback fun(data: table[])
function KittyIntegration:list_windows(callback)
    self:_kitten_run_async({ 'ls' }, function(stdout)
        local ok, data = pcall(vim.json.decode, stdout)
        if ok and callback then callback(data) end
    end)
end

--- Focus a Kitty window by its numeric id.
---@param window_id number
function KittyIntegration:focus_window(window_id)
    self:_kitten_run_async({ 'focus-window', '--match', 'id:' .. window_id })
end

--- Create a new Kitty tab, optionally running a command in it.
---@param cmd? string shell command to run in the new tab
function KittyIntegration:new_tab(cmd)
    local args = { 'launch', '--type=tab', '--cwd=current' }
    if cmd then args[#args + 1] = cmd end
    self:_kitten_run_async(args)
end

--- Send text to a specific Kitty window.
---@param window_id number
---@param text string
function KittyIntegration:send_text(window_id, text)
    self:_kitten_run_async({ 'send-text', '--match', 'id:' .. window_id, text .. '\n' })
end

--- Show a SelectPicker with all Kitty windows for quick navigation.
function KittyIntegration:show_window_picker()
    local ext = self
    self:list_windows(function(data)
        local items = {}
        for _, os_win in ipairs(data) do
            for _, tab in ipairs(os_win.tabs or {}) do
                for _, win in ipairs(tab.windows or {}) do
                    local is_focused = win.is_focused
                    local hint = is_focused and '(active)' or ''
                    items[#items + 1] = {
                        text = string.format('[%s] %s', tab.title or 'tab', win.title or 'window'),
                        hint = hint,
                        value = win.id,
                    }
                end
            end
        end
        if #items == 0 then
            IDE.notify:info('No Kitty windows found')
            return
        end
        SelectPicker({
            title = '  Kitty Windows',
            items = items,
            on_select = function(item) ext:focus_window(item.value) end,
        }):show()
    end)
end

-- ── Extension registration ──────────────────────────────────────────

function KittyIntegration:on_register(ctx)
    local ext = self
    if not self:in_kitty() then return end

    -- Actions
    ctx:action('kitty.syncTheme', 'Sync theme to Kitty', function() ext:sync_theme() end)
    ctx:action('kitty.notify', 'Send desktop notification', function()
        IDE.ui:input('Notification: ', function(msg)
            if msg and msg ~= '' then ext:notify('IDE', msg) end
        end)
    end)
    ctx:action('kitty.newTab', 'New Kitty tab', function() ext:new_tab() end)
    ctx:action('kitty.listWindows', 'Kitty windows', function() ext:show_window_picker() end)

    -- Commands
    ctx:command('IDEKittySync', function() ext:sync_theme() end, { desc = 'Sync theme colors to Kitty' })
    ctx:command('IDEKittyTab', function() ext:new_tab() end, { desc = 'New Kitty tab' })
    ctx:command('IDEKittyWindows', function() ext:show_window_picker() end, { desc = 'Kitty window picker' })

    -- Title sync — debounced to avoid kitten command spam on rapid switching (#1074).
    -- Mirrors the tmux integration's 200ms debounce pattern.
    self._title_debounce = Timer.debounce(200, function() ext:_update_title() end)
    local title_debounce = self._title_debounce
    -- Use IDE signals instead of raw BufEnter (#1145).
    ctx:on('IDEBufferChanged', function() title_debounce() end)
    ctx:on('IDEWorkspaceChanged', function() title_debounce() end)
    ctx:on('IDEWindowEnter', function() title_debounce() end)

    -- Theme sync on colorscheme change (#1169: store timer handle for cancellation)
    ctx:hook('ColorScheme', function()
        if ext._theme_sync_timer then ext._theme_sync_timer:stop() end
        ext._theme_sync_timer = Timer.delay(50, function()
            ext._theme_sync_timer = nil
            ext:sync_theme()
        end)
    end, { desc = 'Sync Kitty colors on theme change' })

    -- Initial sync
    ext:sync_theme()

    -- Make accessible
    IDE.kitty = ext
end

function KittyIntegration:on_unregister()
    if self._title_debounce then self._title_debounce:cancel() end
    if self._theme_sync_timer then self._theme_sync_timer:stop() end
    IDE.kitty = nil
end

return KittyIntegration
