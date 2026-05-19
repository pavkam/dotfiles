-- Tmux integration extension: seamless window/pane navigation, session management,
-- terminal title sync, and clipboard integration.
-- Replaces the legacy lua/tmux.lua module.

local Extension = require 'ide.Extension'
local Window = require 'ide.Window'
local Buffer = require 'ide.Buffer'
local MenuItem = require 'ide.toolkit.MenuItem'

local TmuxIntegration = Class('TmuxIntegration', Extension)

function TmuxIntegration:init()
    Extension.init(self, 'TmuxIntegration')
    self._tmux_had_control = true
    -- Cache env vars at init — they never change during a session (#894)
    local tmux = vim.env.TMUX
    self._socket = tmux and tmux:match('^([^,]+)') or nil
    self._in_tmux = self._socket ~= nil
    self._cached_version = nil  -- lazily populated by popup() (#1071)
end

--- Get the tmux socket path, or nil if not in tmux.
---@return string|nil
function TmuxIntegration:socket()
    return self._socket
end

--- Whether we are running inside a tmux session.
---@return boolean
function TmuxIntegration:in_tmux()
    return self._in_tmux
end

--- Run a tmux command via the IDE shell and return stdout.
---@param args string[]
---@return string|nil
function TmuxIntegration:_tmux_run(args)
    local socket = self:socket()
    if not socket then return nil end

    local full_args = { '-S', socket }
    for _, a in ipairs(args) do
        full_args[#full_args + 1] = a
    end

    local result = IDE.shell:run_sync('tmux', full_args)
    return result.code == 0 and result.stdout or nil
end

--- Run a tmux command asynchronously (fire-and-forget or with callback).
---@param args string[]
---@param callback? fun(stdout: string)
function TmuxIntegration:_tmux_run_async(args, callback)
    local socket = self:socket()
    if not socket then return end

    local full_args = { '-S', socket }
    for _, a in ipairs(args) do
        full_args[#full_args + 1] = a
    end

    IDE.shell:run('tmux', full_args, nil, function(result)
        if callback and result.code == 0 then
            callback(result.stdout)
        end
    end)
end

--- Get the current tmux pane ID and zoom state.
---@return string|nil pane_id
---@return boolean zoomed
function TmuxIntegration:_current_pane()
    local pane = self:_tmux_run({ 'display-message', '-p', '#{window_zoomed_flag},#D' })
    if pane and pane ~= '' then
        local clean = pane:gsub('\n', '')
        local zoomed, id = clean:match('^([^,]+),(.+)$')
        return id, zoomed == '1'
    end
    return nil, false
end

local TMUX_DIRS = { h = 'L', j = 'D', k = 'U', l = 'R', p = 'l' }

--- Try to change the tmux pane in the given direction.
---@param direction string
---@return boolean
function TmuxIntegration:_change_pane(direction)
    local id, zoomed = self:_current_pane()
    if not id or zoomed then return false end
    self:_tmux_run({ 'select-pane', '-' .. TMUX_DIRS[direction] })
    local new_id = self:_current_pane()
    return new_id ~= id
end

--- Try to change the neovim window in the given direction.
---@param direction string
---@return boolean
function TmuxIntegration:_change_win(direction)
    local cur = Window.current():id()
    pcall(function() Window.wincmd(direction) end)
    return cur ~= Window.current():id()
end

--- Navigate to window/pane in the given direction.
---@param direction string # 'h', 'j', 'k', 'l', or 'p'
function TmuxIntegration:navigate(direction)
    if not self:in_tmux() then
        self:_change_win(direction)
        return
    end
    if direction == 'p' then
        if self._tmux_had_control then self:_change_pane(direction) else self:_change_win(direction) end
        return
    end
    local win_changed = self:_change_win(direction)
    if win_changed then
        self._tmux_had_control = false
    else
        self._tmux_had_control = self:_change_pane(direction)
    end
end

-- ── Project directory discovery ──────────────────────────────────────

--- Get the project root directory, falling back to cwd.
--- Used when creating new tmux sessions to set the working directory.
---@return string
function TmuxIntegration:_project_dir()
    local proj = IDE:project()
    if proj then
        return proj:root()
    end
    return IDE.fs:cwd()
end

-- ── Session management ───────────────────────────────────────────────

--- Manage tmux sessions — list, create, switch.
function TmuxIntegration:manage_sessions()
    if not self:in_tmux() then
        IDE.ui:warn('Not inside a tmux session')
        return
    end

    -- Gather session data
    local out = self:_tmux_run({
        'list-sessions', '-F', '#{session_name}:#{pane_current_path}:#{session_attached}',
    })
    if not out then
        IDE.ui:warn('Failed to list tmux sessions')
        return
    end
    local current_out = self:_tmux_run({ 'display-message', '-p', '-F', '#{session_name}' })
    local current_name = current_out and current_out:gsub('\n', '') or ''

    local items = {}
    for line in out:gmatch('[^\n]+') do
        local name, cwd, attached = line:match('^(.-):(.-):(.+)$')
        if name then
            items[#items + 1] = {
                name = name,
                cwd = cwd,
                attached = attached == '1',
                current = name == current_name,
            }
        end
    end

    -- Build display list — new sessions use project root as the working directory
    local project_dir = self:_project_dir()
    local display_items = { ' <new session>' }
    local display_data = { { new = true, dir = project_dir } }
    for _, s in ipairs(items) do
        local tag = s.current and ' [current]' or s.attached and ' [attached]' or ''
        local dir = IDE.fs:shorten(s.cwd or '')
        display_items[#display_items + 1] = string.format('%s%s  %s', s.name, tag, dir)
        display_data[#display_data + 1] = s
    end

    IDE.ui:select(display_items, { prompt = 'Tmux Sessions' }, function(_, idx)
        if not idx then return end
        local picked = display_data[idx]
        if picked.new then
            IDE.ui:input('Session name:', function(name)
                if not name or name == '' then return end
                name = name:gsub('%.', '_')
                self:_tmux_run({ 'new', '-d', '-s', name, '-c', project_dir })
                self:_tmux_run({ 'switch', '-t', name })
                IDE.ui:info('Switched to session ' .. name)
            end)
        elseif picked.current then
            IDE.ui:info('Already in session ' .. picked.name)
        else
            self:_tmux_run({ 'switch', '-t', picked.name })
            IDE.ui:info('Switched to session ' .. picked.name)
        end
    end)
end

-- ── Terminal title sync ──────────────────────────────────────────────

--- Update the tmux window title to reflect the current project and file.
--- Debounced to avoid command spam on rapid buffer switches (#882).
--- Disables automatic-rename first so tmux doesn't override our title (#883).
function TmuxIntegration:_update_title()
    if not self:in_tmux() then return end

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

    -- Disable automatic-rename so tmux doesn't override our title (#883)
    -- Then rename — both are async fire-and-forget
    self:_tmux_run_async({ 'set-option', 'automatic-rename', 'off' })
    self:_tmux_run_async({ 'rename-window', title })
end

-- ── Clipboard integration ────────────────────────────────────────────

--- Set up tmux clipboard integration.
--- When running in tmux and OSC 52 is not available, use tmux's paste buffer
--- for clipboard synchronization.
function TmuxIntegration:_setup_clipboard()
    if not self:in_tmux() then return end

    -- Check if OSC 52 is already handling clipboard (nvim 0.10+)
    -- If the terminal supports OSC 52, let nvim handle it natively.
    if vim.g.clipboard ~= nil then return end

    -- Only override when the system clipboard is not accessible
    -- (e.g. SSH into a tmux session without X11/Wayland forwarding)
    if IDE.shell:has('pbcopy') or IDE.shell:has('xclip') or IDE.shell:has('xsel') or IDE.shell:has('wl-copy') then
        return
    end

    vim.g.clipboard = {
        name = 'tmux',
        copy = {
            ['+'] = { 'tmux', 'load-buffer', '-' },
            ['*'] = { 'tmux', 'load-buffer', '-' },
        },
        paste = {
            ['+'] = { 'tmux', 'save-buffer', '-' },
            ['*'] = { 'tmux', 'save-buffer', '-' },
        },
        cache_enabled = false,
    }
end

-- ── Send to pane ────────────────────────────────────────────────────

--- Send text to an adjacent tmux pane (useful for REPL workflows).
---@param text string
---@param target? string  Pane target (default: next pane)
function TmuxIntegration:send_to_pane(text, target)
    if not self:in_tmux() then
        IDE.ui:warn('Not inside a tmux session')
        return
    end
    target = target or '{next}'
    self:_tmux_run_async({ 'send-keys', '-t', target, text, 'Enter' })
end

--- Send the current line to the next tmux pane.
function TmuxIntegration:send_line_to_pane()
    if not self:in_tmux() then
        IDE.ui:warn('Not inside a tmux session')
        return
    end
    local buf = Buffer.current()
    if not buf then return end

    -- In visual mode, send the actual visual selection (#893)
    local mode = vim.fn.mode()
    local lines
    if mode == 'v' or mode == 'V' or mode == '\22' then
        local start_pos = vim.fn.getpos('v')
        local end_pos = vim.fn.getpos('.')
        local start_row = math.min(start_pos[2], end_pos[2]) - 1
        local end_row = math.max(start_pos[2], end_pos[2])
        lines = buf:lines(start_row, end_row)
        -- Exit visual mode
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'n', false)
    else
        local pos = Window.current():cursor()
        lines = buf:lines(pos.row - 1, pos.row)
    end

    if lines and #lines > 0 then
        for _, line in ipairs(lines) do
            self:send_to_pane(line)
        end
    end
end

--- Parse a tmux version string like "tmux 3.3a" into a comparable number.
---@param ver_str string
---@return number
local function _parse_tmux_version(ver_str)
    local major, minor = ver_str:match('tmux%s+(%d+)%.(%d+)')
    if major and minor then
        return tonumber(major) * 1000 + tonumber(minor)
    end
    return 0
end

--- Open a tmux popup overlay (tmux 3.2+).
---@param cmd? string  Command to run (default: shell)
---@param opts? { width?: string, height?: string }
function TmuxIntegration:popup(cmd, opts)
    if not self:in_tmux() then
        IDE.ui:warn('Not inside a tmux session')
        return
    end

    -- Version check: display-popup requires tmux 3.2+.
    -- Cache the result — tmux version never changes during a session (#1071).
    if self._cached_version == nil then
        local ver_out = IDE.shell:run_sync('tmux', { '-V' })
        self._cached_version = (ver_out and ver_out.code == 0)
            and _parse_tmux_version(ver_out.stdout or '') or 0
    end
    if self._cached_version < 3002 then
        IDE.ui:warn('tmux popup requires tmux 3.2+')
        return
    end

    opts = opts or {}
    local args = { 'display-popup', '-E',
        '-w', opts.width or '80%',
        '-h', opts.height or '80%',
    }
    if cmd then
        args[#args + 1] = cmd
    end
    self:_tmux_run_async(args)
end

-- ── Extension registration ───────────────────────────────────────────

function TmuxIntegration:on_register(ctx)
    local ext = self

    -- Clipboard integration (must be set up early, before any yank/paste)
    self:_setup_clipboard()

    -- Actions (always registered, guards check in_tmux internally)
    ctx:action('tmux.sessions', 'Tmux session manager', function() ext:manage_sessions() end)
    ctx:action('tmux.sendLine', 'Send line to tmux pane', function() ext:send_line_to_pane() end)
    ctx:action('tmux.popup', 'Open tmux popup', function() ext:popup() end)

    -- Commands
    ctx:command('IDETmuxSessions', function() ext:manage_sessions() end, { desc = 'Manage tmux sessions' })
    ctx:command('IDETmuxSend', function(args)
        if args.args ~= '' then
            ext:send_to_pane(args.args)
        else
            ext:send_line_to_pane()
        end
    end, { desc = 'Send to tmux pane', nargs = '*', range = true })
    ctx:command('IDETmuxPopup', function(args)
        local cmd = args.args ~= '' and args.args or nil
        ext:popup(cmd)
    end, { desc = 'Open tmux popup', nargs = '*' })

    -- Session management keymaps (only inside tmux)
    if self:in_tmux() then
        ctx:keymap('n', '<leader>s', function() ext:manage_sessions() end, { desc = 'Tmux sessions' })
        ctx:keymap('n', '<leader>tp', function() ext:send_line_to_pane() end, { desc = 'Send to tmux pane' })
        ctx:keymap('v', '<leader>tp', function() ext:send_line_to_pane() end, { desc = 'Send selection to tmux pane' })
    end

    -- Tmux pane navigation — only when inside tmux, to avoid conflicting
    -- with Alt+Left/Right (Go back/forward) from buffer_keymaps.
    if self:in_tmux() then
        ctx:keymap('n', '<M-Tab>', function() ext:navigate('p') end, { desc = 'Switch tmux pane' })
        ctx:keymap('n', '<M-Left>', function() ext:navigate('h') end, { desc = 'Left tmux pane' })
        ctx:keymap('n', '<M-Right>', function() ext:navigate('l') end, { desc = 'Right tmux pane' })
        ctx:keymap('n', '<M-Down>', function() ext:navigate('j') end, { desc = 'Tmux pane below' })
        ctx:keymap('n', '<M-Up>', function() ext:navigate('k') end, { desc = 'Tmux pane above' })
    end

    -- Terminal title sync — debounced, using IDE signals (#880 + #882)
    -- useWorkspaceChanged + useBufferEnter → debounced to avoid tmux command spam
    if self:in_tmux() then
        local Timer = require 'ide.Timer'
        self._title_debounce = Timer.debounce(200, function() ext:_update_title() end)
        local title_debounce = self._title_debounce
        -- Use IDE signals instead of raw BufEnter (#1149).
        -- IDEBufferChanged fires after the buffer list is updated; BufEnter fires
        -- before IDE bookkeeping completes and may see the old buffer name.
        ctx:on('IDEBufferChanged', function() title_debounce() end)
        ctx:on('IDEWorkspaceChanged', function() title_debounce() end)
        ctx:on('IDEWindowEnter', function() title_debounce() end)
    end

    -- Menu entries
    if IDE.menu_bar then
        if self:in_tmux() then
            IDE.menu_bar:add_item('View', MenuItem({
                text = 'Tmux Sessions', icon = '',
                action = function() ext:manage_sessions() end,
                shortcut = '<leader>s',
            }))
            IDE.menu_bar:add_item('View', MenuItem({
                text = 'Tmux Popup', icon = '',
                action = function() ext:popup() end,
            }))
        end
    end
end

function TmuxIntegration:on_unregister()
    if self._title_debounce then self._title_debounce:cancel() end
end

return TmuxIntegration
