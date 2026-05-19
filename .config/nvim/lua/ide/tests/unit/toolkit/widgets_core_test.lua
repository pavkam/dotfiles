-- unit/toolkit/widgets_core_test.lua — Layout/display widget tests.
-- Covers: ManagedFloat, VirtualText, StyledLine, StyledText, Toast,
-- TreeNode, TreeView, StatusBar deep, Splitter.
-- Split from widgets_test.lua.

return function(ctx)
    local Buffer = require 'ide.Buffer'

    -- ─────────────────────────────────────────────────────────────
    -- ManagedFloat toolkit
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('ManagedFloat toolkit', function()
        ctx:test('create and mount', function()
            local MF = require 'ide.toolkit.ManagedFloat'
            local mf = MF({ width = 40, height = 10, title = 'Test' })
            mf:mount()
            ctx:assert_true(mf:is_visible())
            ctx:assert_not_nil(mf:window())
            ctx:assert_not_nil(mf:buffer())
            mf:unmount()
            ctx:assert_false(mf:is_visible())
        end)

        ctx:test('hide and show cycle', function()
            local MF = require 'ide.toolkit.ManagedFloat'
            local mf = MF({ width = 30, height = 8 })
            mf:mount()
            ctx:assert_true(mf:is_visible())
            mf:hide()
            ctx:assert_false(mf:is_visible())
            mf:show()
            ctx:assert_true(mf:is_visible())
            mf:unmount()
        end)

        ctx:test('set_lines populates buffer', function()
            local MF = require 'ide.toolkit.ManagedFloat'
            local mf = MF({ width = 40, height = 10 })
            mf:mount()
            mf:set_lines({ 'hello', 'world' })
            local lines = mf:buffer():lines(0, 2)
            ctx:assert_equal(lines[1], 'hello')
            ctx:assert_equal(lines[2], 'world')
            mf:unmount()
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- TreeNode toolkit
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('TreeNode toolkit', function()
        ctx:test('create leaf node', function()
            local TN = require 'ide.toolkit.TreeNode'
            local n = TN({ id = 'a', name = 'file.lua', type = 'file' })
            ctx:assert_true(n:is_leaf())
            ctx:assert_false(n:has_children())
        end)

        ctx:test('create directory node', function()
            local TN = require 'ide.toolkit.TreeNode'
            local n = TN({ id = 'b', name = 'src', type = 'directory', children = {} })
            ctx:assert_false(n:is_leaf())
            ctx:assert_true(n:has_children())
        end)

        ctx:test('expand and collapse', function()
            local TN = require 'ide.toolkit.TreeNode'
            local n = TN({ id = 'c', name = 'dir', children = {} })
            ctx:assert_false(n.is_expanded)
            n:expand()
            ctx:assert_true(n.is_expanded)
            n:collapse()
            ctx:assert_false(n.is_expanded)
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- TreeView toolkit
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('TreeView toolkit', function()
        ctx:test('create with root node', function()
            local TV = require 'ide.toolkit.TreeView'
            local TN = require 'ide.toolkit.TreeNode'
            local root = TN({ id = 'root', name = 'root', type = 'directory', children = {
                TN({ id = 'a', name = 'a.lua', type = 'file' }),
                TN({ id = 'b', name = 'b.lua', type = 'file' }),
            }})
            local tv = TV({ title = 'Test Tree', width = 40, height = 10, auto_dismiss = false })
            tv:set_root(root)
            ctx:assert_not_nil(tv:get_node('a'))
            ctx:assert_not_nil(tv:get_node('b'))
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- VirtualText toolkit
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('VirtualText toolkit', function()
        ctx:test('create and show', function()
            local VT = require 'ide.toolkit.VirtualText'
            local buf = Buffer.create({ scratch = true })
            buf:set_lines(0, -1, { 'line one', 'line two' })
            local vt = VT(buf, { line = 0, text = ' test', hl = 'Comment' })
            vt:show()
            ctx:assert_true(vt:is_visible())
            vt:hide()
            ctx:assert_false(vt:is_visible())
            vt:destroy()
            buf:close(true)
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- StyledLine and StyledText
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('StyledLine and StyledText', function()
        local StyledLine = require 'ide.toolkit.StyledLine'
        local StyledText = require 'ide.toolkit.StyledText'

        ctx:test('StyledText stores content', function()
            local t = StyledText('hello', 'Normal')
            ctx:assert_equal(t:content(), 'hello')
        end)

        ctx:test('StyledText length matches byte count', function()
            local t = StyledText('abc')
            ctx:assert_equal(t:length(), 3)
        end)

        ctx:test('StyledText width matches display width', function()
            local t = StyledText('abc')
            ctx:assert_equal(t:width(), 3)
        end)

        ctx:test('StyledLine append and content', function()
            local line = StyledLine()
            line:append(StyledText('hello', 'Normal'))
            line:append(StyledText(' world', 'Comment'))
            ctx:assert_equal(line:content(), 'hello world')
        end)

        ctx:test('StyledLine width sums chunks', function()
            local line = StyledLine()
            line:append(StyledText('ab'))
            line:append(StyledText('cd'))
            ctx:assert_equal(line:width(), 4)
        end)

        ctx:test('StyledLine append string shorthand', function()
            local line = StyledLine()
            line:append('hello', 'Normal')
            ctx:assert_equal(line:content(), 'hello')
        end)

        ctx:test('StyledLine render to buffer', function()
            local buf = Buffer.create({ listed = false, scratch = true })
            buf:set_lines(0, -1, { '' })
            local line = StyledLine()
            line:append('test line')
            line:render(buf:id(), -1, 1)
            ctx:assert_equal(buf:line(1), 'test line')
            buf:close(true)
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Toast toolkit
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Toast toolkit', function()
        local ToastClass = require 'ide.toolkit.Toast'

        ctx:test('creates without error', function()
            local t = ToastClass({ body = 'test', title = 'Test' })
            ctx:assert_not_nil(t)
        end)

        ctx:test('show and dismiss', function()
            local t = ToastClass({ body = 'hello', title = 'T', timeout = 60000 })
            t:show()
            ctx:assert_true(t:is_visible())
            t:dismiss()
            ctx:assert_false(t:is_visible())
        end)

        ctx:test('height includes header', function()
            local t = ToastClass({ body = 'line1\nline2', title = 'T' })
            t:show()
            ctx:assert_true(t:height() >= 4)
            t:dismiss()
        end)

        ctx:test('on_dismiss callback fires', function()
            local fired = false
            local t = ToastClass({
                body = 'x', title = 'T', timeout = 60000,
                on_dismiss = function() fired = true end,
            })
            t:show()
            t:dismiss()
            ctx:assert_true(fired)
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Toolkit: StatusBar deep
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Toolkit: StatusBar deep', function()
        ctx:test('center section', function()
            local sb = IDE.toolkit.StatusBar()
            sb:center('mid', function() return 'CENTER' end)
            ctx:assert_match(sb:render(), 'CENTER')
        end)

        ctx:test('empty render', function()
            local sb = IDE.toolkit.StatusBar()
            local r = sb:render()
            ctx:assert_type(r, 'string')
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Splitter toolkit
    -- ─────────────────────────────────────────────────────────────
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
                        layouts[i] = { row = row, col = col, w = w, h = h }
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

    ctx:suite('Splitter: layout guards (#1027)', function()
        ctx:test('layout() does not crash with no frames (#1027)', function()
            local Splitter = require 'ide.toolkit.Splitter'
            local s = Splitter()
            local ok = pcall(function() s:layout(0, 0, 80, 24) end)
            ctx:assert_true(ok, 'layout() with no frames must not crash')
        end)
    end)
end
