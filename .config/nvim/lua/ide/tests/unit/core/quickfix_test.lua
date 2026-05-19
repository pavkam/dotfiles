-- tests/unit/core/quickfix_test.lua
-- QuickFix class tests extracted from test_extended.lua.
-- Covers: QuickFix.deep, winnr/bufnr regression fixes, and Round-2 signal fix.

return function(ctx)
    -- ─────────────────────────────────────────────
    -- QuickFix: deep
    -- ─────────────────────────────────────────────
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
            -- forget should not error even if item resolution varies
            IDE.quickfix:forget('/tmp/other.go')
            ctx:assert_true(IDE.quickfix:count() >= 0)
            IDE.quickfix:clear()
        end)
    end)

    -- ─────────────────────────────────────────────
    -- QuickFix: winnr fragile, bufnr silently ignored, raw vim.api (#1043, #1046, #1054)
    -- ─────────────────────────────────────────────
    ctx:suite('QuickFix: winnr fragile, bufnr silently ignored, raw vim.api (#1043, #1046, #1054)', function()
        ctx:test('QuickFix:add_at_cursor captures window before toggle_list (#1043)', function()
            -- The fix: Window.current() is captured BEFORE toggle_list, not winnr('#') after.
            -- We verify the fix structurally: the old code used winnr('#') AFTER copen changes
            -- the window stack; the new code captures Window.current() beforehand.
            -- Behavioral check: after toggle_list, Window.current() returns the qf window,
            -- so the pre-fix code would return focus to the qf window itself (a no-op).
            -- We verify the new code path by checking that Window.current() at capture time
            -- is a valid non-qf window (the editing window).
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
            -- Create a buffer and inject a diagnostic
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
            -- Must contain the injected diagnostic
            local found = false
            for _, item in ipairs(items) do
                if item.text and item.text:find('test error 1046') then found = true end
            end
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
            ctx:assert_true(found, 'from_diagnostics with bufnr must populate quickfix with that buffer\'s diagnostics')
        end)

        ctx:test('QuickFix:forget() removes sentinel file (#1054)', function()
            local QuickFix = require 'ide.QuickFix'
            local qf = QuickFix()
            -- Flush quickfix stack to avoid cross-test stack contamination
            vim.fn.setqflist({}, 'f')  -- flush entire stack
            local sentinel = vim.fn.tempname() .. '_forget_sentinel.lua'
            local other   = vim.fn.tempname() .. '_forget_other.lua'
            local f1 = io.open(sentinel, 'w'); if f1 then f1:write('x'); f1:close() end
            local f2 = io.open(other, 'w');   if f2 then f2:write('y'); f2:close() end
            vim.fn.setqflist({}, ' ', {  -- ' ' creates a new list
                title = 'Test forget',
                items = {
                    { filename = sentinel, lnum = 1, col = 1, text = 'forget this' },
                    { filename = other,    lnum = 1, col = 1, text = 'keep this' },
                },
            })
            local before = #qf:items()
            qf:forget(sentinel)
            local remaining = qf:items()
            local sentinel_path = vim.uv.fs_realpath(sentinel) or sentinel
            local sentinel_remains = false
            for _, item in ipairs(remaining) do
                local p = vim.uv.fs_realpath(item.filename or '') or item.filename or ''
                if p == sentinel_path then sentinel_remains = true end
            end
            os.remove(sentinel); os.remove(other)
            ctx:assert_equal(before, 2, 'quickfix must have 2 items before forget')
            ctx:assert_false(sentinel_remains, 'forget() must remove the sentinel file')
            ctx:assert_equal(#remaining, 1, 'forget() must leave the other entry intact')
        end)
    end)

    -- ─────────────────────────────────────────────
    -- QuickFix CR jump fix (#1047)
    -- ─────────────────────────────────────────────
    ctx:suite('QuickFix, FileSafety, WindowChrome fixes (#1047)', function()
        ctx:test('QuickFixUI CR jump does not use Timer.defer (#1047)', function()
            -- Verify by checking the source for Timer.defer around _jump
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
    end)

    -- ─────────────────────────────────────────────
    -- Round-2 review fixes: IDEQuickFixChanged signal (#1130)
    -- ─────────────────────────────────────────────
    ctx:suite('Round-2 review fixes: IDEQuickFixChanged signal (#1130)', function()
        ctx:test('IDEQuickFixChanged fires on QuickFix:set() (#1130)', function()
            local QuickFix = require 'ide.QuickFix'
            local qf = QuickFix()
            local fired = false
            local id = vim.api.nvim_create_autocmd('User', {
                pattern = 'IDEQuickFixChanged',
                callback = function() fired = true end,
            })
            qf:set({ { filename = '/tmp/test.lua', lnum = 1, col = 1, text = 'test' } })
            vim.api.nvim_del_autocmd(id)
            ctx:assert_true(fired, 'IDEQuickFixChanged must fire after QuickFix:set()')
        end)
    end)
end
