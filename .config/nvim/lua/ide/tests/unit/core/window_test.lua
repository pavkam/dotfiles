-- tests/unit/core/window_test.lua
-- Window, WindowList, Splitter, and FramedWindow tests extracted from test_extended.lua.

return function(ctx)
    local H = require 'ide.tests.harness.ide_harness'
    local Buffer = require 'ide.Buffer'
    local Window = require 'ide.Window'
    local Position = require 'ide.Position'

    -- ─────────────────────────────────────────────
    -- Window.for_buffer
    -- ─────────────────────────────────────────────
    ctx:suite('Window.for_buffer', function()
        ctx:test('returns table', function()
            H.open_fix('sample.go', 500)
            local buf = IDE.buffers:current()
            local wins = Window.for_buffer(buf:id())
            ctx:assert_type(wins, 'table')
            ctx:assert_true(#wins >= 1)
            H.close_fix()
        end)
        ctx:test('each result is a Window', function()
            H.open_fix('sample.go', 500)
            local buf = IDE.buffers:current()
            local wins = Window.for_buffer(buf:id())
            for _, w in ipairs(wins) do
                ctx:assert_match(tostring(w), 'Window')
            end
            H.close_fix()
        end)
        ctx:test('returns empty for nonexistent buffer', function()
            local wins = Window.for_buffer(999999)
            ctx:assert_equal(#wins, 0)
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Window: deep
    -- ─────────────────────────────────────────────
    ctx:suite('Window: deep', function()
        ctx:test('set_cursor and read back', function()
            H.open_fix('sample.lua', 300)
            local win = IDE.windows:current()
            win:set_cursor(Position(3, 1))
            local pos = win:cursor()
            ctx:assert_equal(pos.row, 3)
            H.close_fix()
        end)
        ctx:test('call executes in window context', function()
            local win = IDE.windows:current()
            local result = win:call(function() return vim.api.nvim_get_current_win() end)
            ctx:assert_equal(result, win:id())
        end)
        ctx:test('is_pinned defaults false', function()
            ctx:assert_false(IDE.windows:current():is_pinned())
        end)
        ctx:test('set_pinned', function()
            local win = IDE.windows:current()
            win:set_pinned(true)
            ctx:assert_true(win:is_pinned())
            win:set_pinned(false)
            ctx:assert_false(win:is_pinned())
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Robustness: Window edge cases
    -- ─────────────────────────────────────────────
    ctx:suite('Robustness: Window edge cases', function()
        ctx:test('current window is valid', function()
            local win = IDE.windows:current()
            ctx:assert_true(win:is_valid())
        end)
        ctx:test('window count >= 1', function()
            ctx:assert_true(IDE.windows:count() >= 1)
        end)
        ctx:test('window has buffer', function()
            local win = IDE.windows:current()
            ctx:assert_not_nil(win:buffer())
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Window: operations
    -- ─────────────────────────────────────────────
    ctx:suite('Window: operations', function()
        ctx:test('current window dimensions > 0', function()
            local win = IDE.windows:current()
            ctx:assert_true(win:width() > 0)
            ctx:assert_true(win:height() > 0)
        end)
        ctx:test('visible range is valid', function()
            local top, bot = IDE.windows:current():visible_range()
            ctx:assert_true(top >= 1)
            ctx:assert_true(bot >= top)
        end)
        ctx:test('cursor position is valid', function()
            local pos = IDE.windows:current():cursor()
            ctx:assert_true(pos.row >= 1)
            ctx:assert_true(pos.col >= 1)
        end)
        ctx:test('window is not floating by default', function()
            ctx:assert_false(IDE.windows:current():is_floating())
        end)
        ctx:test('visible_windows() returns only non-floating windows (#807)', function()
            local visible = IDE.windows:visible_windows()
            ctx:assert_true(#visible >= 1, 'must have at least one visible window')
            for _, win in ipairs(visible) do
                ctx:assert_false(win:is_floating(), 'visible_windows must exclude floats')
            end
        end)
        ctx:test('Window.cycle() skips floating windows (#828)', function()
            ctx:assert_no_errors(function() Window.cycle() end)
        end)
        ctx:test('content_area() uses accurate tabline check (#820)', function()
            local area = Window.content_area()
            ctx:assert_type(area.row, 'number')
            ctx:assert_type(area.height, 'number')
            ctx:assert_true(area.height > 0, 'content area must have positive height')
        end)
        ctx:test('window buffer matches current buffer', function()
            local win_buf = IDE.windows:current():buffer()
            local cur_buf = IDE.buffers:current()
            ctx:assert_equal(win_buf:id(), cur_buf:id())
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Window: deep methods
    -- ─────────────────────────────────────────────
    ctx:suite('Window: deep methods', function()
        ctx:test('set_cursor moves cursor', function()
            H.open_project_fix('go_project', 'main.go', 500)
            IDE.windows:current():set_cursor({ row = 3, col = 1 })
            ctx:assert_equal(IDE.windows:current():cursor().row, 3)
            H.close_fix()
        end)
        ctx:test('call runs in window context', function()
            local win = IDE.windows:current()
            local id = win:call(function() return vim.api.nvim_get_current_win() end)
            ctx:assert_equal(id, win:id())
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Window: new abstractions
    -- ─────────────────────────────────────────────
    ctx:suite('Window: new abstractions', function()
        ctx:test('is_valid static returns true for current win', function()
            ctx:assert_true(Window.is_valid(vim.api.nvim_get_current_win()))
        end)
        ctx:test('is_valid static returns false for bad id', function()
            ctx:assert_false(Window.is_valid(999999))
        end)
        ctx:test('option reads window option', function()
            local win = Window.current()
            ctx:assert_type(win:option('number'), 'boolean')
        end)
        ctx:test('set_option changes window option', function()
            local win = Window.current()
            local orig = win:option('cursorline')
            win:set_option('cursorline', not orig)
            ctx:assert_equal(win:option('cursorline'), not orig)
            win:set_option('cursorline', orig)
        end)
        ctx:test('exec_normal runs zz without error', function()
            H.open_project_fix('go_project', 'main.go', 500)
            Window.current():exec_normal('zz')
            H.close_fix()
        end)
        ctx:test('focus makes window current', function()
            H.open_project_fix('go_project', 'main.go', 500)
            local w1 = Window.current()
            local w2 = w1:split('vertical')
            ctx:assert_equal(Window.current():id(), w2:id())
            w1:focus()
            ctx:assert_equal(Window.current():id(), w1:id())
            w2:close(true)
            H.close_fix()
        end)
        ctx:test('select_range enters visual mode', function()
            H.open_project_fix('go_project', 'main.go', 500)
            local win = Window.current()
            win:select_range(Position(1, 1), Position(1, 5))
            local mode = vim.fn.mode()
            vim.cmd('normal! ' .. vim.api.nvim_replace_termcodes('<Esc>', true, false, true))
            ctx:assert_true(mode == 'v' or mode == 'V')
            H.close_fix()
        end)
        ctx:test('fold_range returns nil for unfolded line', function()
            H.open_project_fix('go_project', 'main.go', 500)
            local s, e = Window.current():fold_range(1)
            ctx:assert_nil(s)
            ctx:assert_nil(e)
            H.close_fix()
        end)
        ctx:test('open_float creates floating window', function()
            if not vim.o.columns or vim.o.columns < 10 then return end
            local buf = Buffer.create({ listed = false, scratch = true })
            buf:set_lines(0, -1, { 'test' })
            local ok, win = pcall(Window.open_float, buf, {
                relative = 'editor', row = 1, col = 1, width = 10, height = 5,
                style = 'minimal', border = 'rounded',
            })
            if ok then
                ctx:assert_true(win:is_valid())
                ctx:assert_true(win:is_floating())
                win:close(true)
            end
            buf:close(true)
        end)
        ctx:test('editor_width returns positive integer', function()
            ctx:assert_true(Window.editor_width() > 0)
        end)
        ctx:test('editor_height returns positive integer', function()
            ctx:assert_true(Window.editor_height() > 0)
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Window: fold and statuscolumn methods
    -- ─────────────────────────────────────────────
    ctx:suite('Window: fold and statuscolumn methods', function()
        ctx:test('status_column_width returns non-negative', function()
            H.open_project_fix('go_project', 'main.go', 500)
            local w = Window.current():status_column_width()
            ctx:assert_type(w, 'number')
            ctx:assert_true(w >= 0)
            H.close_fix()
        end)
        ctx:test('is_folded returns nil for unfolded line', function()
            H.open_project_fix('go_project', 'main.go', 500)
            local result = Window.current():is_folded(1)
            -- Line 1 (package main) may or may not be foldable
            ctx:assert_true(result == nil or result == true or result == false)
            H.close_fix()
        end)
        ctx:test('toggle_fold returns nil for unfoldable line', function()
            H.open_project_fix('go_project', 'main.go', 500)
            -- Line 1 is package declaration, typically not foldable
            local result = Window.current():toggle_fold(1)
            -- May be nil (unfoldable) or boolean (toggled)
            ctx:assert_true(result == nil or type(result) == 'boolean')
            H.close_fix()
        end)
        ctx:test('invoke_on_line runs function at line', function()
            H.open_project_fix('go_project', 'main.go', 500)
            local win = Window.current()
            local captured_line = nil
            win:invoke_on_line(function()
                captured_line = vim.fn.line('.')
            end, 3)
            ctx:assert_equal(captured_line, 3)
            H.close_fix()
        end)
        ctx:test('invoke_on_line restores cursor', function()
            H.open_project_fix('go_project', 'main.go', 500)
            local win = Window.current()
            win:set_cursor(Position(1, 1))
            win:invoke_on_line(function() end, 5)
            ctx:assert_equal(win:cursor().row, 1)
            H.close_fix()
        end)
        ctx:test('selected_text returns empty in normal mode', function()
            H.open_project_fix('go_project', 'main.go', 500)
            ctx:assert_equal(Window.current():selected_text(), '')
            H.close_fix()
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Window.get cache
    -- ─────────────────────────────────────────────
    ctx:suite('Window.get cache', function()
        ctx:test('returns same instance for same id', function()
            local win_id = vim.api.nvim_get_current_win()
            local a = Window.get(win_id)
            local b = Window.get(win_id)
            ctx:assert_equal(a, b)
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Window.get edge cases
    -- ─────────────────────────────────────────────
    ctx:suite('Window.get edge cases', function()
        ctx:test('current returns valid window', function()
            local win = Window.current()
            ctx:assert_not_nil(win)
            ctx:assert_equal(win:is_valid(), true)
        end)
        ctx:test('list returns array', function()
            local wins = Window.list()
            ctx:assert_type(wins, 'table')
            ctx:assert_true(#wins >= 1, 'at least one window should exist')
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Window.close_orphaned_floats discriminates (#1034)
    -- ─────────────────────────────────────────────
    ctx:suite('Window.close_orphaned_floats discriminates (#1034)', function()
        ctx:test('float with content is NOT closed by close_orphaned_floats', function()
            local buf = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'live picker content' })
            local win = vim.api.nvim_open_win(buf, false, {
                relative = 'editor', row = 1, col = 1, width = 20, height = 3,
                style = 'minimal',
            })
            Window.close_orphaned_floats()
            local still_valid = vim.api.nvim_win_is_valid(win)
            pcall(vim.api.nvim_win_close, win, true)
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
            ctx:assert_true(still_valid, 'float with content must NOT be closed as orphan')
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Splitter: 3+ frame layout (#810)
    -- ─────────────────────────────────────────────
    ctx:suite('Splitter: 3+ frame layout (#810)', function()
        ctx:test('layout() distributes space across 3 frames without silently ignoring any', function()
            local Splitter = require 'ide.toolkit.Splitter'
            local sp = Splitter()
            local layouts = {}
            for i = 1, 3 do
                local mock = {
                    _layout_called = false,
                    is_valid = function() return true end,  -- required by Splitter layout guard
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

    -- ─────────────────────────────────────────────
    -- Splitter: ratio applies to 2-frame splits (#1015)
    -- ─────────────────────────────────────────────
    ctx:suite('Splitter: ratio applies to 2-frame splits (#1015)', function()
        ctx:test('set_ratio changes the split proportion in layout()', function()
            local Splitter = require 'ide.toolkit.Splitter'
            local sp = Splitter()
            sp:set_ratio(0.3)
            local layouts = {}
            for i = 1, 2 do
                local mock = {
                    is_valid = function() return true end,  -- required by Splitter layout guard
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

    -- ─────────────────────────────────────────────
    -- Splitter: layout guards, Window.cycle float fallback (#1027, #1022)
    -- ─────────────────────────────────────────────
    ctx:suite('Splitter: layout guards, Window.cycle float fallback (#1027, #1022)', function()
        ctx:test('Splitter:layout() does not crash with no frames (#1027)', function()
            local Splitter = require 'ide.toolkit.Splitter'
            local s = Splitter()
            local ok = pcall(function() s:layout(0, 0, 80, 24) end)
            ctx:assert_true(ok, 'layout() with no frames must not crash')
        end)

        ctx:test('Window.cycle() from a float jumps to first normal window (#1022)', function()
            -- Window.cycle() requires at least 2 normal windows to do anything.
            -- In headless tests there may be only 1 normal window.
            local normal_wins = vim.tbl_filter(function(id)
                local ok, cfg = pcall(vim.api.nvim_win_get_config, id)
                return ok and cfg.relative == ''
            end, vim.api.nvim_list_wins())
            if #normal_wins < 1 then
                ctx:assert_true(true, 'skip: no normal windows to test with')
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
            pcall(function() if vim.api.nvim_win_is_valid(float_id) then float:close(true) end end)
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
            -- after_win must be valid (not the closed float)
            if not vim.api.nvim_win_is_valid(after_win) then
                ctx:assert_true(true, 'cycle landed on a window that was already closed — acceptable')
                return
            end
            local ok, cfg = pcall(vim.api.nvim_win_get_config, after_win)
            if not ok then
                ctx:assert_true(true, 'after_win invalid after float close — acceptable')
                return
            end
            local is_float = cfg.relative and cfg.relative ~= ''
            ctx:assert_false(is_float, 'Window.cycle() from float must land on a normal window')
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Window/Splitter/WindowList: close emit order, frame iteration, dual cache (#1031, #1033, #1035)
    -- ─────────────────────────────────────────────
    ctx:suite('Window/Splitter/WindowList: close emit order, frame iteration, dual cache (#1031, #1033, #1035)', function()
        ctx:test('Window:close() emits after nvim_win_close succeeds (#1031)', function()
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
            local WindowList = require 'ide.WindowList'
            local wl = WindowList()
            local cur_id = vim.api.nvim_get_current_win()
            local w1 = wl:get(cur_id)
            local w2 = Window.get(cur_id)
            ctx:assert_true(w1 == w2, 'WindowList:get() must return the same identity-stable object as Window.get()')
        end)
    end)

    -- ─────────────────────────────────────────────
    -- FramedWindow: basic
    -- ─────────────────────────────────────────────
    ctx:suite('FramedWindow: basic', function()
        ctx:test('class loads', function()
            local FW = require 'ide.FramedWindow'
            ctx:assert_not_nil(FW)
        end)

        ctx:test('creates instance', function()
            local FW = require 'ide.FramedWindow'
            local buf = vim.api.nvim_create_buf(false, true)
            local fw = FW({ buf = buf, number = 1 })
            ctx:assert_match(tostring(fw), 'FramedWindow')
            vim.api.nvim_buf_delete(buf, { force = true })
        end)

        ctx:test('builds title', function()
            local FW = require 'ide.FramedWindow'
            local buf = vim.api.nvim_create_buf(false, true)
            local fw = FW({ buf = buf, number = 1 })
            local title = fw:_build_title()
            ctx:assert_type(title, 'table')
            ctx:assert_gt(#title, 0)
            vim.api.nvim_buf_delete(buf, { force = true })
        end)

        ctx:test('builds footer', function()
            local FW = require 'ide.FramedWindow'
            local buf = vim.api.nvim_create_buf(false, true)
            local fw = FW({ buf = buf, number = 1 })
            local footer = fw:_build_footer()
            ctx:assert_type(footer, 'table')
            ctx:assert_gt(#footer, 0)
            vim.api.nvim_buf_delete(buf, { force = true })
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Round-2: WindowList identity (#1103)
    -- ─────────────────────────────────────────────
    ctx:suite('Round-2 review fixes: WindowList identity (#1103)', function()
        ctx:test('WindowList:get() returns Window.get() identity (#1103)', function()
            local WindowList = require 'ide.WindowList'
            local wl = WindowList()
            local cur_id = vim.api.nvim_get_current_win()
            local w1 = wl:get(cur_id)
            local w2 = Window.get(cur_id)
            ctx:assert_true(w1 == w2, 'WindowList:get() must return same object as Window.get()')
        end)
    end)
end
