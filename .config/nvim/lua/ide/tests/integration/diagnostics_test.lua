-- integration/diagnostics_test.lua
-- Suites: DiagnosticSet, diagnostics, Diagnostic
-- Extracted from lua/ide/test_extended.lua

return function(ctx)
    local H = require 'ide.tests.harness.ide_harness'

    -- ═══════════════════════════════════════
    -- Buffer:diagnostics() facade
    -- ═══════════════════════════════════════
    ctx:suite('Buffer:diagnostics() facade', function()
        ctx:test('returns DiagnosticSet object', function()
            H.open_fix('sample.lua', 500)
            local ds = IDE.buffers:current():diagnostics()
            ctx:assert_not_nil(ds)
            ctx:assert_match(tostring(ds), 'DiagnosticSet')
            H.close_fix()
        end)
        ctx:test('count returns number', function()
            H.open_fix('sample.lua', 500)
            local DS = require 'ide.DiagnosticSet'
            ctx:assert_type(IDE.buffers:current():diagnostics():count(DS.ERROR), 'number')
            H.close_fix()
        end)
    end)

    -- ═══════════════════════════════════════
    -- DiagnosticSet constants (pass 1)
    -- ═══════════════════════════════════════
    ctx:suite('DiagnosticSet constants', function()
        ctx:test('ERROR is 1', function()
            local DS = require 'ide.DiagnosticSet'
            ctx:assert_equal(DS.ERROR, vim.diagnostic.severity.ERROR)
        end)
        ctx:test('WARN is 2', function()
            local DS = require 'ide.DiagnosticSet'
            ctx:assert_equal(DS.WARN, vim.diagnostic.severity.WARN)
        end)
        ctx:test('ERROR equals vim severity', function()
            local DS = require 'ide.DiagnosticSet'
            ctx:assert_equal(DS.ERROR, vim.diagnostic.severity.ERROR)
        end)
        ctx:test('WARN equals vim severity', function()
            local DS = require 'ide.DiagnosticSet'
            ctx:assert_equal(DS.WARN, vim.diagnostic.severity.WARN)
        end)
    end)

    -- ═══════════════════════════════════════
    -- DiagnosticSet: deep
    -- ═══════════════════════════════════════
    ctx:suite('DiagnosticSet: deep', function()
        ctx:test('clean file has 0 errors', function()
            H.open_fix('sample.lua', 500)
            local ds = IDE.buffers:current():diagnostic_set()
            ctx:assert_equal(ds:errors(), 0)
            H.close_fix()
        end)
        ctx:test('summary for clean file', function()
            H.open_fix('sample.lua', 500)
            ctx:assert_equal(IDE.buffers:current():diagnostic_set():summary(), 'clean')
            H.close_fix()
        end)
        ctx:test('is_clean for clean file', function()
            H.open_fix('sample.lua', 500)
            ctx:assert_true(IDE.buffers:current():diagnostic_set():is_clean())
            H.close_fix()
        end)
        ctx:test('clear() takes no namespace param — API hides internal namespaces (#856)', function()
            local Buffer = require 'ide.Buffer'
            local DiagnosticSet = require 'ide.DiagnosticSet'
            local buf = Buffer.create({ scratch = true })
            local ds = DiagnosticSet(buf:id())
            ctx:assert_no_errors(function() ds:clear() end)
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
        end)
        ctx:test('to_quickfix() only adds diagnostics from the scoped buffer (#839)', function()
            local Buffer = require 'ide.Buffer'
            local DiagnosticSet = require 'ide.DiagnosticSet'
            local ns = vim.api.nvim_create_namespace('test_diag_qflist')
            local bufA = Buffer.create({ scratch = true })
            local bufB = Buffer.create({ scratch = true })
            vim.diagnostic.set(ns, bufA:id(), {
                { lnum = 0, col = 0, message = 'error in A', severity = vim.diagnostic.severity.ERROR }
            })
            local ds = DiagnosticSet(bufA:id())
            ds:to_quickfix()
            local qf = vim.fn.getqflist()
            local found_a = vim.tbl_filter(function(e) return e.bufnr == bufA:id() end, qf)
            local found_b = vim.tbl_filter(function(e) return e.bufnr == bufB:id() end, qf)
            ctx:assert_true(#found_a > 0, 'qflist must contain bufA diagnostics')
            ctx:assert_equal(#found_b, 0, 'qflist must NOT contain bufB diagnostics')
            vim.diagnostic.reset(ns, bufA:id())
            pcall(vim.fn.setqflist, {}, 'r')
            pcall(vim.api.nvim_buf_delete, bufA:id(), { force = true })
            pcall(vim.api.nvim_buf_delete, bufB:id(), { force = true })
        end)
    end)

    -- ═══════════════════════════════════════
    -- DiagnosticsPanel: behavioral
    -- ═══════════════════════════════════════
    ctx:suite('DiagnosticsPanel: behavioral', function()
        ctx:test('extension is registered and enabled', function()
            local ext = IDE:extension('DiagnosticsPanel')
            ctx:assert_not_nil(ext)
            ctx:assert_true(ext:is_enabled())
        end)
        ctx:test('IDEDiagnostics command exists', function()
            local cmds = vim.api.nvim_get_commands({})
            ctx:assert_not_nil(cmds['IDEDiagnostics'])
        end)
        ctx:test('IDEQuickFix command exists', function()
            local cmds = vim.api.nvim_get_commands({})
            ctx:assert_not_nil(cmds['IDEQuickFix'])
        end)
    end)

    -- ═══════════════════════════════════════
    -- DiagnosticSet:clear() documented as nuclear (#1036)
    -- ═══════════════════════════════════════
    ctx:suite('DiagnosticSet:clear() documented as nuclear (#1036)', function()
        ctx:test('clear() resets all namespaces for buffer', function()
            local Buffer = require 'ide.Buffer'
            local ns = vim.api.nvim_create_namespace('test_clear_nuclear')
            local buf = Buffer.create({ scratch = true })
            vim.diagnostic.set(ns, buf:id(), {
                { lnum = 0, col = 0, message = 'test diag', severity = vim.diagnostic.severity.ERROR }
            })
            ctx:assert_true(#vim.diagnostic.get(buf:id()) > 0, 'diagnostic must exist before clear')
            local DiagnosticSet = require 'ide.DiagnosticSet'
            DiagnosticSet(buf:id()):clear()
            local after = vim.diagnostic.get(buf:id())
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
            ctx:assert_equal(#after, 0, 'clear() must remove all diagnostics from buffer')
        end)
    end)

    -- ═══════════════════════════════════════
    -- LinterRunner: generation counter prevents zombie diagnostics (#967)
    -- ═══════════════════════════════════════
    ctx:suite('LinterRunner: generation counter prevents zombie diagnostics (#967)', function()
        ctx:test('clear() increments generation so in-flight callbacks are discarded', function()
            local Buffer = require 'ide.Buffer'
            local LinterRunner = require 'ide.LinterRunner'
            local lr = LinterRunner()
            local buf = Buffer.create({ scratch = true })
            local bufnr = buf:id()
            local gen_before = lr._generation[bufnr] or 0
            lr:clear(bufnr)
            local gen_after = lr._generation[bufnr] or 0
            pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
            ctx:assert_true(gen_after > gen_before,
                'clear() must increment generation counter to invalidate in-flight callbacks')
        end)
    end)

    -- ═══════════════════════════════════════
    -- LspManager: diagnostic priority (#1039)
    -- ═══════════════════════════════════════
    ctx:suite('LspManager: diagnostic priority (#1039)', function()
        ctx:test('_configure_diagnostics method exists and runs without error', function()
            ctx:assert_type(IDE.lsp._configure_diagnostics, 'function',
                'LspManager must have _configure_diagnostics method')
            ctx:assert_no_errors(function() IDE.lsp:_configure_diagnostics() end)
        end)
    end)

    -- ═══════════════════════════════════════
    -- Deep-review: DiagnosticSet fixes
    -- ═══════════════════════════════════════
    ctx:suite('Deep-review: DiagnosticSet fixes (#982 #1013 #1038)', function()
        ctx:test('DiagnosticSet:to_quickfix filters to buffer diagnostics, not all (#1038)', function()
            local Buffer = require 'ide.Buffer'
            local ns = vim.api.nvim_create_namespace('test_qf_filter')
            local bufA = Buffer.create({ scratch = true })
            local bufB = Buffer.create({ scratch = true })
            vim.diagnostic.set(ns, bufA:id(), {
                { lnum = 0, col = 0, message = 'only in A', severity = vim.diagnostic.severity.ERROR }
            })
            local DiagnosticSet = require 'ide.DiagnosticSet'
            DiagnosticSet(bufA:id()):to_quickfix()
            local qf = vim.fn.getqflist()
            local in_b = vim.tbl_filter(function(e) return e.bufnr == bufB:id() end, qf)
            local in_a = vim.tbl_filter(function(e) return e.bufnr == bufA:id() end, qf)
            vim.diagnostic.reset(ns, bufA:id())
            vim.fn.setqflist({}, 'r')
            pcall(vim.api.nvim_buf_delete, bufA:id(), { force = true })
            pcall(vim.api.nvim_buf_delete, bufB:id(), { force = true })
            ctx:assert_equal(#in_b, 0, 'qflist must NOT contain bufB diagnostics')
            ctx:assert_true(#in_a >= 1, 'qflist must contain bufA diagnostics')
        end)

        ctx:test('diagnostics_panel reactive refresh uses is_visible() not is_open() (#982)', function()
            local src = vim.fn.readfile(
                vim.fn.expand('~/.dotfiles/.config/nvim/lua/ide/extensions/diagnostics_panel.lua'))
            local uses_is_open = false
            local uses_is_visible = false
            for _, line in ipairs(src) do
                if line:match(':is_open%(%)') then uses_is_open = true end
                if line:match(':is_visible%(%)') then uses_is_visible = true end
            end
            ctx:assert_false(uses_is_open,
                'diagnostics_panel must not call is_open() — method does not exist')
            ctx:assert_true(uses_is_visible,
                'diagnostics_panel must use is_visible() for panel state check')
        end)
    end)

    -- ═══════════════════════════════════════
    -- StatusColumn: diagnostic click uses LSP abstraction (#1059)
    -- ═══════════════════════════════════════
    ctx:suite('StatusColumn: diagnostic click uses LSP abstraction (#1059)', function()
        ctx:test('status_column does not call raw vim.diagnostic.open_float (#1059)', function()
            local found_raw = false
            local src = vim.fn.readfile(
                vim.fn.expand('~/.dotfiles/.config/nvim/lua/ide/extensions/status_column.lua'))
            for _, line in ipairs(src) do
                if line:match('vim%.diagnostic%.open_float') then found_raw = true end
            end
            ctx:assert_false(found_raw,
                'status_column must not call raw vim.diagnostic.open_float — use buf:lsp():show_diagnostic()')
        end)
    end)

    -- ═══════════════════════════════════════
    -- LintOnChange: per-buffer timers and cleanup (#983)
    -- ═══════════════════════════════════════
    ctx:suite('LintOnChange: per-buffer timers and cleanup (#983)', function()
        ctx:test('on_unregister stops all pending lint timers', function()
            local LintOnChange = require 'ide.extensions.lint_on_change'
            local ext = LintOnChange()
            ext._lint_timers = {}
            local stopped_count = 0
            ext._lint_timers[1] = { stop = function() stopped_count = stopped_count + 1 end }
            ext._lint_timers[2] = { stop = function() stopped_count = stopped_count + 1 end }
            ext:on_unregister()
            ctx:assert_equal(stopped_count, 2, 'on_unregister must stop all pending lint timers')
            ctx:assert_equal(vim.tbl_count(ext._lint_timers), 0, 'lint_timers must be empty after unregister')
        end)
    end)
end
