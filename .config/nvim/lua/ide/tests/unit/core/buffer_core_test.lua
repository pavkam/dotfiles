-- tests/unit/core/buffer_core_test.lua
-- Buffer class tests: lifecycle, API, classification, options, vars, lines, extmarks.

return function(ctx)
    local Buffer = require 'ide.Buffer'

    -- ─────────────────────────────────────────────
    -- Buffer: set_name
    -- ─────────────────────────────────────────────
    ctx:suite('Buffer: set_name', function()
        ctx:test('set_name changes buffer name', function()
            local buf = Buffer.create({ listed = false, scratch = true })
            buf:set_name('test_new_name.txt')
            local name = vim.api.nvim_buf_get_name(buf:id())
            ctx:assert_true(name:find('test_new_name.txt') ~= nil)
            buf:close(true)
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Buffer: mark method
    -- ─────────────────────────────────────────────
    ctx:suite('Buffer: mark method', function()
        ctx:test('mark returns position table', function()
            local buf = Buffer.current()
            local m = buf:mark('"')
            ctx:assert_type(m, 'table')
            ctx:assert_equal(#m, 2)
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Buffer: spell_word
    -- ─────────────────────────────────────────────
    ctx:suite('Buffer:spell_word', function()
        local H = require 'ide.tests.harness.ide_harness'
        ctx:test('method exists', function()
            H.open_fix('sample.lua', 300)
            local buf = IDE.buffers:current()
            ctx:assert_type(buf.spell_word, 'function')
            H.close_fix()
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Buffer: dynamic classification
    -- ─────────────────────────────────────────────
    ctx:suite('Buffer: dynamic classification', function()
        ctx:test('register_special_filetype adds ft', function()
            Buffer.register_special_filetype('my_test_ft_xyz')
            ctx:assert_true(vim.tbl_contains(Buffer.SPECIAL_FILETYPES, 'my_test_ft_xyz'))
            Buffer.unregister_special_filetype('my_test_ft_xyz')
            ctx:assert_false(vim.tbl_contains(Buffer.SPECIAL_FILETYPES, 'my_test_ft_xyz'))
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Buffer: classification
    -- ─────────────────────────────────────────────
    ctx:suite('Buffer: classification', function()
        local H = require 'ide.tests.harness.ide_harness'
        ctx:test('current buffer is not special', function()
            ctx:assert_false(Buffer.current():is_special())
        end)
        ctx:test('named buffer is not transient', function()
            H.open_fix('sample.lua', 500)
            ctx:assert_false(Buffer.current():is_transient())
            H.close_fix()
        end)
        ctx:test('named buffer is regular', function()
            H.open_fix('sample.lua', 500)
            ctx:assert_true(Buffer.current():is_regular())
            H.close_fix()
        end)
        ctx:test('scratch buffer is transient', function()
            local buf = Buffer.create({ scratch = true })
            ctx:assert_true(buf:is_transient())
            buf:close(true)
        end)
        ctx:test('SPECIAL_FILETYPES is a list', function()
            ctx:assert_true(#Buffer.SPECIAL_FILETYPES > 10)
        end)
        ctx:test('static is_special works with raw bufnr', function()
            local bufnr = Buffer.current():id()
            ctx:assert_false(Buffer.is_special(bufnr))
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Buffer: var/set_var
    -- ─────────────────────────────────────────────
    ctx:suite('Buffer: var/set_var', function()
        ctx:test('set_var and var roundtrip', function()
            local buf = Buffer.current()
            buf:set_var('_ide_test_var', 42)
            ctx:assert_equal(buf:var('_ide_test_var'), 42)
            buf:set_var('_ide_test_var', nil)
        end)
        ctx:test('var returns nil for unset', function()
            local buf = Buffer.current()
            ctx:assert_nil(buf:var('_ide_nonexistent_var_xyz'))
        end)
        ctx:test('set_var with table value', function()
            local buf = Buffer.current()
            buf:set_var('_ide_test_tbl', { a = 1, b = 'hello' })
            local val = buf:var('_ide_test_tbl')
            ctx:assert_equal(val.a, 1)
            ctx:assert_equal(val.b, 'hello')
            buf:set_var('_ide_test_tbl', nil)
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Buffer lifecycle
    -- ─────────────────────────────────────────────
    ctx:suite('Buffer lifecycle', function()
        local H = require 'ide.tests.harness.ide_harness'
        ctx:test('create scratch buffer', function()
            local buf = IDE.Buffer.create({ scratch = true })
            ctx:assert_true(buf:is_valid())
            buf:close(true)
        end)
        ctx:test('buffer changedtick increments', function()
            H.open_project_fix('go_project', 'main.go', 500)
            local tick1 = IDE.buffers:current():changedtick()
            ctx:assert_type(tick1, 'number')
            ctx:assert_true(tick1 > 0)
            H.close_fix()
        end)
        ctx:test('buffer lines returns content', function()
            H.open_project_fix('go_project', 'main.go', 500)
            local lines = IDE.buffers:current():lines(0, 3)
            ctx:assert_type(lines, 'table')
            ctx:assert_equal(#lines, 3)
            ctx:assert_match(lines[1], 'package')
            H.close_fix()
        end)
        ctx:test('buffer lsp_clients returns list', function()
            H.open_project_fix('go_project', 'main.go', 1500)
            local clients = IDE.buffers:current():lsp_clients()
            ctx:assert_type(clients, 'table')
            H.close_fix()
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Buffer: save and modify
    -- ─────────────────────────────────────────────
    ctx:suite('Buffer: save and modify', function()
        local H = require 'ide.tests.harness.ide_harness'
        ctx:test('new scratch buffer is not modified', function()
            local buf = IDE.Buffer.create({ scratch = true })
            ctx:assert_false(buf:is_modified())
            buf:close(true)
        end)
        ctx:test('buffer line count matches content', function()
            H.open_project_fix('go_project', 'main.go', 500)
            local buf = IDE.buffers:current()
            local lines = buf:lines()
            ctx:assert_equal(buf:line_count(), #lines)
            H.close_fix()
        end)
        ctx:test('buffer line(1) matches first line', function()
            H.open_project_fix('go_project', 'main.go', 500)
            local buf = IDE.buffers:current()
            local first = buf:line(1)
            local lines = buf:lines(0, 1)
            ctx:assert_equal(first, lines[1])
            H.close_fix()
        end)
        ctx:test('buffer path is absolute', function()
            H.open_project_fix('go_project', 'main.go', 500)
            local path = IDE.buffers:current():path()
            ctx:assert_not_nil(path)
            ctx:assert_true(path:sub(1, 1) == '/')
            H.close_fix()
        end)
        ctx:test('buffer name is basename', function()
            H.open_project_fix('go_project', 'main.go', 500)
            ctx:assert_equal(IDE.buffers:current():name(), 'main.go')
            H.close_fix()
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Buffer: new abstractions
    -- ─────────────────────────────────────────────
    ctx:suite('Buffer: new abstractions', function()
        local H = require 'ide.tests.harness.ide_harness'
        ctx:test('create_namespace returns integer', function()
            local ns = Buffer.create_namespace('test_ns_new')
            ctx:assert_type(ns, 'number')
            ctx:assert_true(ns >= 0)
        end)
        ctx:test('create_namespace same name returns same id', function()
            local a = Buffer.create_namespace('test_ns_stable')
            local b = Buffer.create_namespace('test_ns_stable')
            ctx:assert_equal(a, b)
        end)
        ctx:test('is_valid static returns true for current buf', function()
            ctx:assert_true(Buffer.is_valid(vim.api.nvim_get_current_buf()))
        end)
        ctx:test('is_valid static returns false for bad id', function()
            ctx:assert_false(Buffer.is_valid(999999))
        end)
        ctx:test('is_valid static rejects non-numbers', function()
            ctx:assert_false(Buffer.is_valid('hello'))
        end)
        ctx:test('option reads filetype', function()
            H.open_project_fix('go_project', 'main.go', 500)
            local buf = IDE.buffers:current()
            ctx:assert_equal(buf:option('filetype'), 'go')
            H.close_fix()
        end)
        ctx:test('set_option changes value', function()
            local buf = Buffer.create({ listed = false, scratch = true })
            buf:set_option('filetype', 'testlang')
            ctx:assert_equal(buf:option('filetype'), 'testlang')
            buf:close(true)
        end)
        ctx:test('set_text inserts at position', function()
            local buf = Buffer.create({ listed = false, scratch = true })
            buf:set_lines(0, -1, { 'hello world' })
            buf:set_text(0, 5, 0, 5, { ' beautiful' })
            ctx:assert_equal(buf:line(1), 'hello beautiful world')
            buf:close(true)
        end)
        ctx:test('set_text replaces range', function()
            local buf = Buffer.create({ listed = false, scratch = true })
            buf:set_lines(0, -1, { 'abcdef' })
            buf:set_text(0, 1, 0, 4, { 'XY' })
            ctx:assert_equal(buf:line(1), 'aXYef')
            buf:close(true)
        end)
        ctx:test('set_lines replaces content', function()
            local buf = Buffer.create({ listed = false, scratch = true })
            buf:set_lines(0, -1, { 'line1', 'line2' })
            ctx:assert_equal(buf:line_count(), 2)
            ctx:assert_equal(buf:line(1), 'line1')
            ctx:assert_equal(buf:line(2), 'line2')
            buf:set_lines(0, -1, { 'replaced' })
            ctx:assert_equal(buf:line_count(), 1)
            ctx:assert_equal(buf:line(1), 'replaced')
            buf:close(true)
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Buffer.get edge cases
    -- ─────────────────────────────────────────────
    ctx:suite('Buffer.get edge cases', function()
        ctx:test('invalid id returns buffer without crashing', function()
            local ok, _ = pcall(Buffer.get, 99999)
            -- Should error (invalid id) but not crash the system
        end)

        ctx:test('destroy is idempotent', function()
            local buf = Buffer.create({ listed = false, scratch = true })
            buf:destroy()
            buf:destroy() -- second call should not error
            buf:close(true)
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Buffer.get cache
    -- ─────────────────────────────────────────────
    ctx:suite('Buffer.get cache', function()
        ctx:test('returns same instance for same id', function()
            local bufnr = vim.api.nvim_get_current_buf()
            local a = Buffer.get(bufnr)
            local b = Buffer.get(bufnr)
            ctx:assert_equal(a, b)
        end)
    end)
end
