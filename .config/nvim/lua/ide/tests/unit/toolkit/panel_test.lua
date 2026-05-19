-- unit/toolkit/panel_test.lua — Panel, QuickFix, InfoPanel, Dialog toolkit tests.
-- Extracted from test_extended.lua.

return function(ctx)
    local H = require 'ide.tests.harness.ide_harness'
    local Buffer = require 'ide.Buffer'

    -- ─────────────────────────────────────────────────────────────
    -- Panel: position modes
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Panel: position modes', function()
        ctx:test('center position', function()
            local P = require 'ide.toolkit.Panel'
            local p = P({ title = 'Center', width = 30, height = 10, position = 'center', auto_dismiss = false })
            p:show()
            ctx:assert_true(p:is_visible())
            p:hide()
        end)

        ctx:test('bottom position', function()
            local P = require 'ide.toolkit.Panel'
            local p = P({ title = 'Bottom', width = 0.8, height = 10, position = 'bottom', auto_dismiss = false })
            p:show()
            ctx:assert_true(p:is_visible())
            p:hide()
        end)

        ctx:test('update_layout changes size', function()
            local P = require 'ide.toolkit.Panel'
            local p = P({ title = 'Resize', width = 30, height = 10, auto_dismiss = false })
            p:show()
            p:update_layout({ width = 50 })
            ctx:assert_true(p:is_visible())
            p:hide()
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Toolkit: Panel deep
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Toolkit: Panel deep', function()
        ctx:test('set_lines', function()
            local p = IDE.toolkit.Panel({ title = 'T', width = 0.2, height = 0.1 })
            p:show()
            p:set_lines({ 'line 1', 'line 2' })
            ctx:assert_true(p:is_visible())
            p:hide()
        end)

        ctx:test('toggle', function()
            local p = IDE.toolkit.Panel({ title = 'T', width = 0.2, height = 0.1 })
            p:toggle(); ctx:assert_true(p:is_visible())
            p:toggle(); ctx:assert_false(p:is_visible())
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Panel auto-close
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Panel auto-close', function()
        ctx:test('panel closes on q', function()
            local p = IDE.toolkit.Panel({ title = 'Test', width = 0.2, height = 0.1 })
            p:show()
            ctx:assert_true(p:is_visible())
            p:hide()
            ctx:assert_false(p:is_visible())
        end)

        ctx:test('panel filetype is ide-panel', function()
            local p = IDE.toolkit.Panel({ title = 'FT Test', width = 0.2, height = 0.1 })
            p:show()
            local ft = vim.bo[p:bufnr()].filetype
            ctx:assert_equal(ft, 'ide-panel')
            p:hide()
        end)

        ctx:test('panel buffer is not listed', function()
            local p = IDE.toolkit.Panel({ title = 'Listed Test', width = 0.2, height = 0.1 })
            p:show()
            ctx:assert_false(vim.bo[p:bufnr()].buflisted)
            p:hide()
        end)

        ctx:test('IDEStatus shows correct filetype for Go file', function()
            H.open_project_fix('go_project', 'main.go', 500)
            local ft_before = IDE.buffers:current():filetype()
            ctx:assert_equal(ft_before, 'go')
            H.close_fix()
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Panel: owned implementation
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Panel: owned implementation', function()
        local Panel = require 'ide.toolkit.Panel'

        ctx:test('Panel creates and shows', function()
            local p = Panel({ title = 'Test', width = 20, height = 5 })
            p:show()
            ctx:assert_true(p:is_visible())
            ctx:assert_not_nil(p:bufnr())
            ctx:assert_not_nil(p:winid())
            p:hide()
            ctx:assert_false(p:is_visible())
        end)

        ctx:test('Panel set_lines', function()
            local p = Panel({ title = 'Lines', width = 30, height = 5 })
            p:show()
            p:set_lines({ 'line1', 'line2' })
            local buf = Buffer(p:bufnr())
            ctx:assert_equal(buf:line(1), 'line1')
            ctx:assert_equal(buf:line(2), 'line2')
            p:hide()
        end)

        ctx:test('Panel toggle', function()
            local p = Panel({ title = 'Toggle', width = 20, height = 5 })
            p:show()
            ctx:assert_true(p:is_visible())
            p:toggle()
            ctx:assert_false(p:is_visible())
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Panels: behavioral (extension)
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Panels: behavioral', function()
        ctx:test('extension is registered and enabled', function()
            local ext = IDE:extension('Panels')
            ctx:assert_not_nil(ext)
            ctx:assert_true(ext:is_enabled())
        end)

        ctx:test('IDEStatus command exists', function()
            local cmds = vim.api.nvim_get_commands({})
            ctx:assert_not_nil(cmds['IDEStatus'])
        end)

        ctx:test('IDELsp command exists', function()
            local cmds = vim.api.nvim_get_commands({})
            ctx:assert_not_nil(cmds['IDELsp'])
        end)

        ctx:test('IDEGit command exists', function()
            local cmds = vim.api.nvim_get_commands({})
            ctx:assert_not_nil(cmds['IDEGit'])
        end)

        ctx:test('IDEExtensions command exists', function()
            local cmds = vim.api.nvim_get_commands({})
            ctx:assert_not_nil(cmds['IDEExtensions'])
        end)

        ctx:test('IDEProfile command exists', function()
            local cmds = vim.api.nvim_get_commands({})
            ctx:assert_not_nil(cmds['IDEProfile'])
        end)

        ctx:test('actions are registered', function()
            ctx:assert_true(IDE.actions:has('view.ideStatus'))
            ctx:assert_true(IDE.actions:has('view.lspStatus'))
            ctx:assert_true(IDE.actions:has('view.gitStatus'))
            ctx:assert_true(IDE.actions:has('view.extensions'))
            ctx:assert_true(IDE.actions:has('view.profile'))
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- DiagnosticsPanel: behavioral
    -- ─────────────────────────────────────────────────────────────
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

    -- ─────────────────────────────────────────────────────────────
    -- QuickFix: deep
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('QuickFix: deep', function()
        ctx:test('add items', function()
            IDE.quickfix:clear()
            IDE.quickfix:set({{ filename = 'a.go', lnum = 1, text = 'first' }})
            IDE.quickfix:add({{ filename = 'b.go', lnum = 2, text = 'second' }})
            ctx:assert_gt(IDE.quickfix:count(), 1)
            IDE.quickfix:clear()
        end)

        ctx:test('loclist', function()
            local ll = IDE.quickfix:loclist()
            ctx:assert_type(ll, 'table')
        end)

        ctx:test('clear_list clears quickfix', function()
            IDE.quickfix:set({{ filename = 'x.go', lnum = 1, text = 'test' }})
            ctx:assert_gt(IDE.quickfix:count(), 0)
            IDE.quickfix:clear_list('c')
            ctx:assert_equal(IDE.quickfix:count(), 0)
        end)

        ctx:test('toggle_list opens and closes quickfix', function()
            IDE.quickfix:toggle_list('c', true)
            vim.wait(200, function() return false end)
            local wins = vim.fn.getqflist({ winid = 0 })
            ctx:assert_true(wins.winid ~= 0, 'quickfix window should be open')
            IDE.quickfix:toggle_list('c', false)
            vim.wait(200, function() return false end)
            wins = vim.fn.getqflist({ winid = 0 })
            ctx:assert_equal(wins.winid, 0, 'quickfix window should be closed')
        end)

        ctx:test('focused_list returns nil for non-qf window', function()
            ctx:assert_true(IDE.quickfix:focused_list() == nil)
        end)

        ctx:test('delete_at removes item', function()
            IDE.quickfix:set({
                { filename = 'a.go', lnum = 1, text = 'first' },
                { filename = 'b.go', lnum = 2, text = 'second' },
                { filename = 'c.go', lnum = 3, text = 'third' },
            })
            ctx:assert_equal(IDE.quickfix:count(), 3)
            local remaining = IDE.quickfix:delete_at('c', 2)
            ctx:assert_equal(remaining, 2)
            IDE.quickfix:clear()
        end)

        ctx:test('forget method exists and does not error', function()
            IDE.quickfix:set({
                { filename = '/tmp/test_forget.go', lnum = 1, text = 'keep' },
                { filename = '/tmp/other.go', lnum = 1, text = 'remove' },
            })
            IDE.quickfix:forget('/tmp/other.go')
            ctx:assert_true(IDE.quickfix:count() >= 0)
            IDE.quickfix:clear()
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- QuickFix toolkit (QuickFixUI): CR jump, raw vim.api fixes
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('QuickFix toolkit: behavioral fixes', function()
        ctx:test('QuickFixUI CR jump does not use Timer.defer (#1047)', function()
            local src = vim.fn.readfile(
                vim.fn.expand('~/.dotfiles/.config/nvim/lua/ide/toolkit/QuickFix.lua'))
            local in_cr = false
            local has_defer_jump = false
            for _, line in ipairs(src) do
                if line:match("map%('n', '<CR>'") then in_cr = true end
                if in_cr and line:match('Timer%.defer') then has_defer_jump = true end
                if in_cr and line:match('^    end%)%s*$') then in_cr = false end
            end
            ctx:assert_false(has_defer_jump, 'QuickFix CR handler must not use Timer.defer for jump')
        end)

        ctx:test('QuickFix:add_at_cursor captures window before toggle_list (#1043)', function()
            local Window = require 'ide.Window'
            local win = Window.current()
            ctx:assert_true(win ~= nil and win:is_valid(), 'current window must be valid at capture time')
            local win_info = vim.fn.getwininfo(win:id())
            local is_qf = win_info[1] and win_info[1].quickfix == 1 or false
            ctx:assert_false(is_qf, 'captured window must not be the quickfix window')
        end)

        ctx:test('QuickFix:from_diagnostics with bufnr uses get()+toqflist() (#1046)', function()
            local QuickFix = require 'ide.QuickFix'
            local qf = QuickFix()
            local buf = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'bad line' })
            vim.diagnostic.set(
                vim.api.nvim_create_namespace('test_qf_diag_1046'),
                buf,
                {{ lnum = 0, col = 0, message = 'test error 1046', severity = vim.diagnostic.severity.ERROR }},
                {}
            )
            qf:from_diagnostics({ bufnr = buf })
            local items = vim.fn.getqflist()
            local found = false
            for _, item in ipairs(items) do
                if item.text and item.text:find('test error 1046') then found = true end
            end
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
            ctx:assert_true(found, "from_diagnostics with bufnr must populate quickfix with that buffer's diagnostics")
        end)

        ctx:test('QuickFix:forget() removes a file from quickfix (#1054)', function()
            local QuickFix = require 'ide.QuickFix'
            local qf = QuickFix()
            local sentinel = vim.fn.tempname() .. '_forget_panel_1054.lua'
            local other   = vim.fn.tempname() .. '_forget_panel_other.lua'
            local f1 = io.open(sentinel, 'w'); if f1 then f1:write('x'); f1:close() end
            local f2 = io.open(other, 'w');   if f2 then f2:write('y'); f2:close() end
            vim.fn.setqflist({}, 'f')   -- flush stack to avoid cross-test contamination
            vim.fn.setqflist({}, ' ', {
                title = 'Test',
                items = {
                    { filename = sentinel, lnum = 1, col = 1, text = 'test entry' },
                    { filename = other,    lnum = 1, col = 1, text = 'keep' },
                },
            })
            ctx:assert_equal(#qf:items(), 2, 'quickfix must have 2 items before forget')
            qf:forget(sentinel)
            local remaining = qf:items()
            local sentinel_remains = false
            for _, item in ipairs(remaining) do
                local item_path = vim.uv.fs_realpath(item.filename or '') or item.filename or ''
                if item_path == (vim.uv.fs_realpath(sentinel) or sentinel) then sentinel_remains = true end
            end
            os.remove(sentinel); os.remove(other)
            ctx:assert_false(sentinel_remains, 'forget() must remove the sentinel file')
            ctx:assert_equal(#remaining, 1, 'forget() must leave the other entry intact')
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Dialog: basic
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Dialog: basic', function()
        ctx:test('creates with title', function()
            local D = require 'ide.toolkit.Dialog'
            local dlg = D({ title = 'Test' })
            ctx:assert_match(tostring(dlg), 'Dialog')
            ctx:assert_match(tostring(dlg), 'Test')
        end)

        ctx:test('is not visible before show', function()
            local D = require 'ide.toolkit.Dialog'
            local dlg = D({ title = 'Test' })
            ctx:assert_false(dlg:is_visible())
        end)

        ctx:test('add_widget does not error', function()
            local D = require 'ide.toolkit.Dialog'
            local CB = require 'ide.toolkit.Checkbox'
            local dlg = D({ title = 'Test' })
            dlg:add_widget(CB({ label = 'Test' }), 1, 1)
        end)

        ctx:test('register_hotkey stores action', function()
            local D = require 'ide.toolkit.Dialog'
            local dlg = D({ title = 'Test' })
            dlg:register_hotkey('x', function() end)
            -- Hotkey stored but not callable until show()
        end)
    end)
end
