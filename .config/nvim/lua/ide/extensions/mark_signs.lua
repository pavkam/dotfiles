-- Mark signs extension: sign column indicators for marks, enhanced m keymap.
-- Replaces legacy marks.lua.

local Extension = require 'ide.Extension'
local Buffer = require 'ide.Buffer'
local Window = require 'ide.Window'

local MarkSigns = Class('MarkSigns', Extension)

local ns = nil

function MarkSigns:init()
    Extension.init(self, 'MarkSigns')
end

function MarkSigns:_update_signs(bufnr)
    -- No implicit Buffer.current() fallback (#1134) — caller must pass explicit bufnr.
    -- Callers that previously relied on the fallback now pass evt.buf explicitly.
    if not bufnr then return end
    if not Buffer.is_valid(bufnr) then return end
    if not ns then ns = Buffer.create_namespace('ide_mark_signs') end

    local buf = Buffer.get(bufnr)
    buf:clear_extmarks(ns)

    local marks = IDE.marks:list(bufnr)
    for _, m in ipairs(marks) do
        if m.pos.row > 0 then
            pcall(buf.set_extmark, buf, ns, m.pos.row - 1, 0, {
                sign_text = m.mark,
                sign_hl_group = 'MarkSign',
                priority = 12,
            })
        end
    end

    -- Extmarks update the signcolumn automatically — no explicit redraw needed.
end

function MarkSigns:on_register(ctx)
    local ext = self

    IDE.theme:link('MarkSign', 'DiagnosticWarn')

    -- Enhanced m keymap: set mark or m- to delete marks at cursor
    ctx:keymap('n', 'm', function()
        -- Capture buffer BEFORE getchar() blocks waiting for input (#1134).
        local buf = Buffer.current()
        local key = IDE.ui:getchar()
        if not key then return end

        local pos = Window.current():cursor()

        if key == '-' then
            local marks = IDE.marks:list()
            for _, m in ipairs(marks) do
                if m.pos.row == pos.row then
                    IDE.marks:delete(m.mark)
                    IDE.ui:info(string.format('Removed mark `%s`', m.mark))
                end
            end
            ext:_update_signs(buf:id())
        elseif key:match('^[a-zA-Z]$') then
            IDE.marks:set(key)
            IDE.ui:info(string.format('Set mark `%s` at %d:%d', key, pos.row, pos.col))
            ext:_update_signs(buf:id())
        end
    end, { desc = 'Set/delete mark' })

    -- Refresh signs on buffer enter
    ctx:hook('BufEnter', function(evt)
        if not Buffer.is_valid(evt.buf) or not Buffer.get(evt.buf):is_normal() then return end
        ctx:schedule(function() ext:_update_signs(evt.buf) end)
    end, { desc = 'Refresh mark signs' })

    -- Refresh after delmarks command.
    -- Capture the current buffer at hook-fire time; Buffer.current() in a deferred
    -- callback may return the wrong buffer if the user switches (#1045).
    ctx:hook('CmdlineLeave', function()
        local buf = IDE.buffers:current()  -- capture before scheduling
        ctx:schedule(function()
            if IDE.ui:get_register(':'):match('^delm') then
                -- CmdlineLeave has no ev.buf; buffer was captured above (#847, #1045)
                if buf and buf:is_valid() then ext:_update_signs(buf:id()) end
            end
        end)
    end, { pattern = ':', desc = 'Refresh after delmarks' })
end

return MarkSigns
