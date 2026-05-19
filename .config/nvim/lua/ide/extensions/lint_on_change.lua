-- LintOnChange Extension: auto-lint buffers on file events.
-- Hooks BufWritePost, BufReadPost, and InsertLeave with debounce.
-- Calls buffer:lint() when the auto_linting toggle is enabled.
-- Replaces the lint-on-event wiring that was previously in nvim-lint config.

local Extension = require 'ide.Extension'
local Buffer = require 'ide.Buffer'
local Timer = require 'ide.Timer'

local LintOnChange = Class('LintOnChange', Extension)

function LintOnChange:init()
    Extension.init(self, 'LintOnChange')
    self._lint_timers = {}  -- per-buffer timers, stoppable on unregister (#983)
end

--- Schedule a debounced lint for a specific buffer.
--- Per-buffer timers prevent the shared-debounce drop bug and allow proper cleanup.
function LintOnChange:_schedule_lint(bufnr)
    if not IDE.config:is_enabled('auto_linting') then return end
    if not Buffer.is_valid(bufnr) then return end
    local buf = Buffer.get(bufnr)
    if not buf or not buf:is_normal() or buf:is_special() then return end
    -- Cancel any pending lint for this buffer
    if self._lint_timers[bufnr] then
        pcall(function() self._lint_timers[bufnr]:stop() end)
    end
    local ext = self
    self._lint_timers[bufnr] = Timer.delay(150, function()
        ext._lint_timers[bufnr] = nil
        if Buffer.is_valid(bufnr) then
            Buffer.get(bufnr):lint()
        end
    end)
end

function LintOnChange:on_register(ctx)
    local ext = self

    ctx:toggle('auto_linting', {
        desc = 'Lint on change',
        default = true,
    })

    ctx:hook('BufWritePost', function(args)
        ext:_schedule_lint(args.buf)
    end, { desc = 'LintOnChange: lint after write' })

    ctx:hook('BufReadPost', function(args)
        ext:_schedule_lint(args.buf)
    end, { desc = 'LintOnChange: lint on read' })

    ctx:hook('InsertLeave', function(args)
        ext:_schedule_lint(args.buf)
    end, { desc = 'LintOnChange: lint on insert leave' })

    ctx:hook('TextChanged', function(args)
        ext:_schedule_lint(args.buf)
    end, { desc = 'LintOnChange: lint on text change' })
end

function LintOnChange:on_unregister()
    -- Stop all pending lint timers so they don't fire after unregister (#983)
    for _, t in pairs(self._lint_timers) do
        pcall(function() t:stop() end)
    end
    self._lint_timers = {}
end

return LintOnChange
