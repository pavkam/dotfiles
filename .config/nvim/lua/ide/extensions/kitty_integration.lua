-- Kitty terminal integration: theme sync, title sync, desktop notifications.
-- Provides Kitty-native features for users running Kitty terminal emulator.

local Extension = require 'ide.Extension'
local Buffer = require 'ide.Buffer'

local KittyIntegration = Class('KittyIntegration', Extension)

function KittyIntegration:init()
    Extension.init(self, 'KittyIntegration')
end

--- Whether we are running inside a Kitty terminal.
---@return boolean
function KittyIntegration:in_kitty()
    return vim.env.KITTY_PID ~= nil
end

--- Run a kitten command asynchronously (fire-and-forget or with callback).
---@param args string[]
---@param callback? fun(stdout: string)
function KittyIntegration:_kitten_run_async(args, callback)
    if not self:in_kitty() then return end

    local full_args = { '@' }
    local listen = vim.env.KITTY_LISTEN_ON
    if listen then
        table.insert(full_args, '--to=' .. listen)
    end
    for _, a in ipairs(args) do
        full_args[#full_args + 1] = a
    end

    IDE.shell:run('kitten', full_args, nil, function(result)
        if callback and result.code == 0 then
            callback(result.stdout)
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

--- Push theme colors to Kitty using a colors config file.
--- Looks for ~/.config/kitty/tokyo-night-moon.conf by default.
function KittyIntegration:sync_theme()
    if not self:in_kitty() then return end

    local colors_file = vim.fn.expand('~/.config/kitty/tokyo-night-moon.conf')
    if vim.uv.fs_stat(colors_file) then
        self:_kitten_run_async({ 'set-colors', '--all', '--configured', colors_file })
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

    -- Commands
    ctx:command('IDEKittySync', function() ext:sync_theme() end, { desc = 'Sync theme colors to Kitty' })

    -- Title sync
    ctx:hook({ 'BufEnter', 'DirChanged' }, function()
        ext:_update_title()
    end, { desc = 'Update Kitty tab title' })

    -- Theme sync on colorscheme change
    ctx:hook('ColorScheme', function()
        local Timer = require 'ide.Timer'
        Timer.delay(50, function() ext:sync_theme() end)
    end, { desc = 'Sync Kitty colors on theme change' })

    -- Initial sync
    ext:sync_theme()

    -- Make accessible
    IDE.kitty = ext
end

function KittyIntegration:on_unregister()
    IDE.kitty = nil
end

return KittyIntegration
