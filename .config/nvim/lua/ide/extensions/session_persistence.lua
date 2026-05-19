-- Session persistence extension: auto-save/restore sessions.
-- Replaces legacy sessions.lua autocommands.
--
-- Features:
--   - Restore session on startup with notification
--   - Save session on exit
--   - Swap sessions on focus change (project/branch switch)
--   - Periodic auto-save every 5 minutes
--   - Quickfix list and cursor position persistence (via SessionManager)

local Extension = require 'ide.Extension'
local Timer = require 'ide.Timer'

local SessionPersistence = Class('SessionPersistence', Extension)

function SessionPersistence:init()
    Extension.init(self, 'SessionPersistence')
end

function SessionPersistence:on_register(ctx)
    if not IDE.session:is_enabled() then return end

    -- Restore session on startup — deferred so LSP has time to start (#730).
    -- Immediate restore on LazyVimStarted means LSP isn't ready: diagnostics and
    -- codelens for restored files never fire because LspAttach happened before files opened.
    -- Delay gives plugin loader time to start LSP servers before opening session files.
    ctx:hook('User', function()
        local Timer = require 'ide.Timer'
        Timer.delay(500, function()
            local name = IDE.session:current()
            if name then
                local buf_count = IDE.session:restore(name)
                if buf_count > 0 then
                    IDE.ui:info('Session restored: ' .. buf_count .. ' buffers')
                end
            end
        end)
    end, { pattern = 'LazyVimStarted', once = true, desc = 'Restore session on startup (deferred)' })

    -- Save session before quitting
    ctx:hook('VimLeavePre', function()
        local name = IDE.session:current()
        if name then
            IDE.session:save(name)
        end
    end, { desc = 'Save session on exit' })

    -- Swap sessions on focus change (project switch) — debounced (#725).
    -- FocusGained fires rapidly when tmux/window-manager cycles focus.
    -- Without debounce, each focus event triggered a full save+restore disk cycle.
    -- Initialize current_name to the active session so early FocusGained events don't
    -- trigger a redundant restore right after startup (#1063).
    local current_name = IDE.session:current()
    self._focus_debounce = Timer.debounce(500, function()
        local new_name = IDE.session:current()
        if new_name ~= current_name then
            if current_name then IDE.session:save(current_name) end
            if new_name then
                local buf_count = IDE.session:restore(new_name)
                if buf_count > 0 then
                    IDE.ui:info('Session restored: ' .. buf_count .. ' buffers')
                end
            end
            current_name = new_name
        end
    end)
    local focus_debounce = self._focus_debounce
    -- FocusGained covers "returned from external tool" when tmux focus-events is enabled.
    -- TermClose/TermLeave were removed (#1062): they fire globally on ANY terminal close
    -- (lazygit, floating shells) and trigger session I/O the user did not intend.
    ctx:hook('FocusGained', function()
        focus_debounce()
    end, { desc = 'Swap sessions on focus change (debounced)' })

    -- Periodic auto-save every 5 minutes
    local save_timer = Timer.interval(300000, function()
        local name = IDE.session:current()
        if name then
            local ok, err = pcall(function() IDE.session:save(name) end)
            if not ok then vim.notify('Session autosave failed: ' .. tostring(err), vim.log.levels.WARN) end
        end
    end, 'session-autosave')
    -- Keep reference so it doesn't get GC'd
    self._save_timer = save_timer
end

function SessionPersistence:on_unregister()
    if self._focus_debounce then self._focus_debounce:cancel() end
    if self._save_timer then
        self._save_timer:stop()
        self._save_timer = nil
    end
end

return SessionPersistence
