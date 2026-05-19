-- Diagnostics Panel Extension: floating diagnostics and quickfix viewers.
-- Provides :IDEDiagnostics and :IDEQuickFix commands.

local Extension = require 'ide.Extension'

local DiagnosticsPanel = Class('DiagnosticsPanel', Extension)

function DiagnosticsPanel:init()
    Extension.init(self, 'DiagnosticsPanel')
end

function DiagnosticsPanel:on_register(ctx)
    local panel_ref = nil  -- Track the open panel for reactive refresh (#841)

    ctx:command('IDEDiagnostics', function(args)
        local Buffer = require 'ide.Buffer'
        -- Without !: show current buffer; with !: show all buffers (#840 — was always nil)
        local bufnr = nil
        if not args.bang then
            local cur = Buffer.current()
            if cur:is_normal() then
                bufnr = cur:id()
            else
                for _, b in ipairs(IDE.buffers:listed()) do
                    if b:is_normal() then bufnr = b:id(); break end
                end
            end
        end
        local panel = IDE.toolkit.QuickFix({ title = ' Diagnostics' })
        panel:from_diagnostics(bufnr)
        panel:show()
        panel_ref = { panel = panel, bufnr = bufnr }
    end, { desc = 'Show diagnostics in floating panel', bang = true })

    -- Reactively refresh the diagnostics panel when diagnostics change (#841, #982)
    -- Fixed: is_open() → is_visible(); refresh() doesn't exist → reload + re-render
    ctx:on('IDEDiagnosticsChanged', function(ev)
        if not panel_ref then return end
        local p = panel_ref.panel
        -- QuickFixUI has is_visible(), not is_open() (#982)
        if not p or not p:is_visible() then panel_ref = nil; return end
        -- Only refresh when the changed buffer matches the panel's scope
        if panel_ref.bufnr == nil or (ev.data and ev.data.buf == panel_ref.bufnr) then
            p:from_diagnostics(panel_ref.bufnr)
            p:_render()  -- QuickFixUI internal render, called after from_* to refresh display
        end
    end)

    ctx:command('IDEQuickFix', function()
        IDE.toolkit.QuickFix({ title = ' Quick Fix' })
            :from_qflist()
            :show()
    end, { desc = 'Show quickfix in floating panel' })
end

return DiagnosticsPanel
