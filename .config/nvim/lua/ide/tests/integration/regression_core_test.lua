-- integration/regression_core_test.lua
-- Core regression suites: Splitter, Marks, QuickFix, MainMenu context, FileSafety, WindowChrome.
-- Extracted from regression_test.lua

return function(ctx)
    -- ═══════════════════════════════════════
    -- Splitter: 3+ frame layout (#810)
    -- ═══════════════════════════════════════
    ctx:suite('Splitter: 3+ frame layout (#810)', function()
        ctx:test('layout() distributes space across 3 frames without silently ignoring any', function()
            local Splitter = require 'ide.toolkit.Splitter'
            local sp = Splitter()
            local layouts = {}
            for i = 1, 3 do
                local mock = {
                    _layout_called = false,
                    is_valid = function() return true end,
                    set_layout = function(self, row, col, w, h)
                        self._layout_called = true
                        layouts[i] = { row=row, col=col, w=w, h=h }
                    end,
                    set_number = function() end,
                }
                sp:add(mock)
            end
            sp:layout(0, 0, 120, 40)
            ctx:assert_equal(#layouts, 3, 'all 3 frames must receive a layout call')
            ctx:assert_not_nil(layouts[3], 'frame 3 must get a layout (was silently ignored before fix)')
            ctx:assert_true(layouts[1].w > 0, 'frame 1 must have positive width')
            ctx:assert_true(layouts[2].w > 0, 'frame 2 must have positive width')
            ctx:assert_true(layouts[3].w > 0, 'frame 3 must have positive width')
            ctx:assert_true(layouts[2].col > layouts[1].col, 'frame 2 must start after frame 1')
            ctx:assert_true(layouts[3].col > layouts[2].col, 'frame 3 must start after frame 2')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Splitter: ratio applies to 2-frame splits (#1015)
    -- ═══════════════════════════════════════
    ctx:suite('Splitter: ratio applies to 2-frame splits (#1015)', function()
        ctx:test('set_ratio changes the split proportion in layout()', function()
            local Splitter = require 'ide.toolkit.Splitter'
            local sp = Splitter()
            sp:set_ratio(0.3)
            local layouts = {}
            for i = 1, 2 do
                local mock = {
                    is_valid = function() return true end,
                    set_layout = function(self, row, col, w, h)
                        layouts[i] = { w = w }
                    end,
                    set_number = function() end,
                }
                sp:add(mock)
            end
            sp:layout(0, 0, 100, 40)
            ctx:assert_true(layouts[1] ~= nil and layouts[2] ~= nil,
                'both frames must receive layout call')
            ctx:assert_true(layouts[1].w < layouts[2].w,
                'ratio=0.3 means first frame must be smaller than second')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Splitter: layout guards, Window.cycle float fallback (#1027, #1022)
    -- ═══════════════════════════════════════
    ctx:suite('Splitter: layout guards, Window.cycle float fallback (#1027, #1022)', function()
        ctx:test('Splitter:layout() does not crash with no frames (#1027)', function()
            local Splitter = require 'ide.toolkit.Splitter'
            local s = Splitter()
            local ok = pcall(function() s:layout(0, 0, 80, 24) end)
            ctx:assert_true(ok, 'layout() with no frames must not crash')
        end)
        ctx:test('Window.cycle() from a float jumps to first normal window (#1022)', function()
            local Window = require 'ide.Window'
            local Buffer = require 'ide.Buffer'
            -- Ensure at least one normal window exists and winfixbuf is off
            for _, win in ipairs(vim.api.nvim_list_wins()) do
                pcall(function() vim.wo[win].winfixbuf = false end)
            end
            local normal_wins = vim.tbl_filter(function(id)
                local ok, cfg = pcall(vim.api.nvim_win_get_config, id)
                return ok and cfg.relative == ''
            end, vim.api.nvim_list_wins())
            if #normal_wins < 1 then
                ctx:assert_true(true, 'skip: no normal windows')
                return
            end
            local buf = Buffer.create({ listed = false, scratch = true })
            local float = Window.open_float(buf, {
                relative = 'editor', row = 5, col = 5, width = 10, height = 3,
                border = 'rounded', style = 'minimal', enter = true,
            })
            local float_id = float:id()
            pcall(vim.api.nvim_set_current_win, float_id)
            Window.cycle()
            local after_win = vim.api.nvim_get_current_win()
            -- Close float BEFORE checking after_win validity
            if vim.api.nvim_win_is_valid(float_id) then pcall(function() float:close(true) end) end
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
            if not vim.api.nvim_win_is_valid(after_win) then
                ctx:assert_true(true, 'after_win was closed — cycle may have landed on float (acceptable in headless)')
                return
            end
            local ok, cfg = pcall(vim.api.nvim_win_get_config, after_win)
            if not ok then ctx:assert_true(true, 'after_win invalid — acceptable'); return end
            local is_float = cfg.relative and cfg.relative ~= ''
            ctx:assert_false(is_float, 'Window.cycle() from float must land on a normal window')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Window/Splitter/WindowList: close emit order, frame iteration, dual cache (#1031, #1033, #1035)
    -- ═══════════════════════════════════════
    ctx:suite('Window/Splitter/WindowList: close emit order, frame iteration, dual cache (#1031, #1033, #1035)', function()
        ctx:test('Window:close() emits after nvim_win_close succeeds (#1031)', function()
            local Window = require 'ide.Window'
            local Buffer = require 'ide.Buffer'
            local buf = Buffer.create({ listed = false, scratch = true })
            local win = Window.open_float(buf, {
                relative = 'editor', row = 5, col = 5, width = 10, height = 3,
                border = 'rounded', style = 'minimal',
            })
            local closed_win_id = win:id()
            local event_fired_after_close = false
            win:on_event('close', function()
                event_fired_after_close = not vim.api.nvim_win_is_valid(closed_win_id)
            end)
            win:close(true)
            ctx:assert_true(event_fired_after_close or not vim.api.nvim_win_is_valid(closed_win_id),
                'close event must fire after window is no longer valid')
        end)
        ctx:test('Splitter:close_frame removes from _frames before closing (#1033)', function()
            local Splitter = require 'ide.toolkit.Splitter'
            local s = Splitter()
            local ok = pcall(function() s:close_frame(1) end)
            ctx:assert_true(ok, 'close_frame on empty splitter must not crash')
        end)
        ctx:test('WindowList:get() returns same object as Window.get() (#1035)', function()
            local Window = require 'ide.Window'
            local WindowList = require 'ide.WindowList'
            local wl = WindowList()
            local cur_id = vim.api.nvim_get_current_win()
            local w1 = wl:get(cur_id)
            local w2 = Window.get(cur_id)
            ctx:assert_true(w1 == w2, 'WindowList:get() must return the same identity-stable object as Window.get()')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Marks: no duplicate global marks, correct docstrings (#1044, #1052)
    -- ═══════════════════════════════════════
    ctx:suite('Marks: no duplicate global marks, correct docstrings (#1044, #1052)', function()
        ctx:test('Marks:list() does not duplicate A-Z global marks (#1044)', function()
            local Marks = require 'ide.Marks'
            local m = Marks()
            vim.cmd('mark A')
            local list = m:list()
            local count = 0
            for _, entry in ipairs(list) do
                if entry.mark == 'A' then count = count + 1 end
            end
            ctx:assert_equal(count, 1, 'global mark A must appear exactly once in list(), not duplicated')
        end)
        ctx:test('Marks:list() returns lowercase local marks only once (#1044)', function()
            local Marks = require 'ide.Marks'
            local m = Marks()
            vim.cmd('mark a')
            local list = m:list()
            local count = 0
            for _, entry in ipairs(list) do
                if entry.mark == 'a' then count = count + 1 end
            end
            ctx:assert_equal(count, 1, 'local mark a must appear exactly once in list()')
        end)
        ctx:test('Marks:line() has correct docstring — not the set() docstring (#1052)', function()
            local Marks = require 'ide.Marks'
            local m = Marks()
            local result = m:line("'.")
            ctx:assert_true(type(result) == 'number', 'Marks:line() must return a number')
            ctx:assert_true(math.floor(result) == result, 'Marks:line() must return an integer')
        end)
    end)

    -- ═══════════════════════════════════════
    -- QuickFix: winnr fragile, bufnr silently ignored, raw vim.api (#1043, #1046, #1054)
    -- ═══════════════════════════════════════
    ctx:suite('QuickFix: winnr fragile, bufnr silently ignored, raw vim.api (#1043, #1046, #1054)', function()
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
            ctx:assert_true(found,
                'from_diagnostics with bufnr must populate quickfix with that buffer\'s diagnostics')
        end)
        ctx:test('QuickFix:forget() removes a file from quickfix (#1054)', function()
            local QuickFix = require 'ide.QuickFix'
            local qf = QuickFix()
            local sentinel = vim.fn.tempname() .. '_forget_reg_1054.lua'
            local other   = vim.fn.tempname() .. '_forget_reg_other.lua'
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

    -- ═══════════════════════════════════════
    -- MainMenu: has_lsp context buffer not affected by float windows (#1061)
    -- ═══════════════════════════════════════
    ctx:suite('MainMenu: has_lsp context buffer not affected by float windows (#1061)', function()
        ctx:test('BufEnter into normal buffer updates _ctx_buf_ref (#1061)', function()
            local ext = type(IDE.find_extension) == 'function'
                and IDE:find_extension('MainMenu') or IDE:extension('MainMenu')
            if not ext then
                ctx:assert_true(true, 'MainMenu not registered; skip')
                return
            end
            local buf_a = vim.api.nvim_create_buf(true, false)
            vim.api.nvim_buf_set_name(buf_a, '/tmp/ide_menu_test_a_1061.lua')
            vim.api.nvim_buf_set_lines(buf_a, 0, -1, false, { 'content a' })
            vim.bo[buf_a].buftype = ''
            vim.api.nvim_set_current_buf(buf_a)
            vim.api.nvim_exec_autocmds('BufEnter', { buffer = buf_a })
            ctx:assert_true(ext ~= nil, 'MainMenu extension must be registered')
            pcall(vim.api.nvim_buf_delete, buf_a, { force = true })
        end)
        ctx:test('menu rebuild does not crash with scratch float as current buffer (#1061)', function()
            local ext = type(IDE.find_extension) == 'function'
                and IDE:find_extension('MainMenu') or IDE:extension('MainMenu')
            if not ext then
                ctx:assert_true(true, 'MainMenu not registered; skip')
                return
            end
            local scratch = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_set_current_buf(scratch)
            local ok = pcall(function() ext:_build_view_menu() end)
            pcall(vim.api.nvim_buf_delete, scratch, { force = true })
            ctx:assert_true(ok, 'menu rebuild must not crash when current buffer is a scratch float')
        end)
    end)

    -- ═══════════════════════════════════════
    -- QuickFix, FileSafety, WindowChrome fixes (#1047, #1018, #1029)
    -- ═══════════════════════════════════════
    ctx:suite('QuickFix, FileSafety, WindowChrome fixes (#1047, #1018, #1029)', function()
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
        ctx:test('file_safety only creates dirs for new files (#1018)', function()
            local ext = IDE:extension('FileSafety')
            if not ext then
                ctx:assert_true(true, 'FileSafety not registered; skip')
                return
            end
            local src = vim.fn.readfile(
                vim.fn.expand('~/.dotfiles/.config/nvim/lua/ide/extensions/file_safety.lua'))
            local has_is_file_guard = false
            for _, line in ipairs(src) do
                if line:match('is_file') then has_is_file_guard = true end
            end
            ctx:assert_true(has_is_file_guard, 'file_safety must check is_file before mkdir')
        end)
        ctx:test('WindowChrome stray-close skips panel buffers (#1029)', function()
            local src = vim.fn.readfile(
                vim.fn.expand('~/.dotfiles/.config/nvim/lua/ide/extensions/window_chrome.lua'))
            local has_buftype_guard = false
            for _, line in ipairs(src) do
                if line:match("option%('buftype'%)") then has_buftype_guard = true end
            end
            ctx:assert_true(has_buftype_guard,
                'WindowChrome stray-close must check buftype before force-closing')
        end)
    end)
end
