-- Cursor effects extension: visual feedback and lifecycle behaviors.
-- Cursorline tracking, yank highlight, external change detection, resize, macro tracking.

local Extension = require 'ide.Extension'
local Buffer = require 'ide.Buffer'
local Window = require 'ide.Window'

local CursorEffects = Class('CursorEffects', Extension)

function CursorEffects:init()
    Extension.init(self, 'CursorEffects')
end

function CursorEffects:on_register(ctx)
    -- Show cursorline only in the active window with a normal buffer
    ctx:hook({ 'InsertLeave', 'WinEnter' }, function(evt)
        if Buffer.is_valid(evt.buf) and Buffer.get(evt.buf):is_normal() then
            Window.current():set_option('cursorline', true)
        end
    end, { desc = 'Show cursorline on focus' })

    ctx:hook({ 'InsertEnter', 'WinLeave' }, function()
        Window.current():set_option('cursorline', false)
    end, { desc = 'Hide cursorline on leave' })

    -- Brief highlight on yank
    ctx:hook('TextYankPost', function()
        IDE.ui:highlight_yank()
    end, { desc = 'Highlight yanked text' })

    -- Check for external changes on focus
    ctx:hook({ 'FocusGained', 'TermClose', 'TermLeave' }, function()
        local buf = IDE.buffers:current()
        if buf:is_valid() and buf:is_normal() then
            IDE.ui:checktime()
        end
    end, { desc = 'Check external changes on focus' })

    ctx:hook({ 'CursorHold', 'CursorHoldI' }, function(evt)
        if Buffer.is_valid(evt.buf) and Buffer.get(evt.buf):is_normal() then
            IDE.ui:checktime()
        end
    end, { desc = 'Check external changes on idle' })

    -- VimResized: Neovim redraws automatically on resize — no explicit redraw needed.

    -- Macro recording notifications — use IDE signals, not raw RecordingEnter/Leave (#1056).
    -- IDEMacroRecordingStarted/Done are fired by KeyManager with the correct timing
    -- (deferred so reg_recording() is already populated at handler time).
    ctx:on('IDEMacroRecordingStarted', function()
        IDE.ui:info(' Recording actions...')
    end)
    ctx:on('IDEMacroRecordingDone', function()
        IDE.ui:info(' Recording saved')
    end)
end

return CursorEffects
