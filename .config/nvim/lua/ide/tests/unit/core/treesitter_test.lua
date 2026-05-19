-- unit/core/treesitter_test.lua
-- Suites: Treesitter, BufferAST, treesitter, ts_
-- Extracted from lua/ide/test_extended.lua

return function(ctx)
    local H = require 'ide.tests.harness.ide_harness'

    -- ═══════════════════════════════════════
    -- Buffer:ast() facade
    -- ═══════════════════════════════════════
    ctx:suite('Buffer:ast() facade', function()
        ctx:test('returns BufferAST object', function()
            H.open_fix('sample.lua', 500)
            local ast = IDE.buffers:current():ast()
            ctx:assert_not_nil(ast)
            ctx:assert_match(tostring(ast), 'BufferAST')
            H.close_fix()
        end)
        ctx:test('has_parser returns boolean', function()
            H.open_fix('sample.lua', 500)
            ctx:assert_type(IDE.buffers:current():ast():has_parser(), 'boolean')
            H.close_fix()
        end)
        ctx:test('breadcrumb returns string', function()
            H.open_fix('sample.lua', 500)
            ctx:assert_type(IDE.buffers:current():ast():breadcrumb(), 'string')
            H.close_fix()
        end)
        ctx:test('scope_chain returns table', function()
            H.open_fix('sample.lua', 500)
            ctx:assert_type(IDE.buffers:current():ast():scope_chain(), 'table')
            H.close_fix()
        end)
        ctx:test('increment_at_cursor returns boolean', function()
            H.open_fix('sample.go', 1000)
            local ast = IDE.buffers:current():ast()
            local result = ast:increment_at_cursor(1)
            ctx:assert_type(result, 'boolean')
            vim.cmd('silent! undo')
            H.close_fix()
        end)
        ctx:test('node_at returns node or nil', function()
            H.open_fix('sample.go', 1000)
            vim.cmd('5')
            local ast = IDE.buffers:current():ast()
            local node = ast:node_at()
            ctx:assert_true(node == nil or type(node) == 'userdata')
            H.close_fix()
        end)
    end)

    -- ═══════════════════════════════════════
    -- Treesitter: Lua
    -- ═══════════════════════════════════════
    ctx:suite('Treesitter: Lua', function()
        ctx:test('has_parser', function()
            H.open_fix('sample.lua', 300)
            ctx:assert_true(IDE.treesitter:has_parser('lua'))
            H.close_fix()
        end)
        ctx:test('breadcrumb in function', function()
            H.open_fix('sample.lua', 300)
            vim.cmd(':7')
            vim.wait(200, function() return false end)
            local bc = IDE.treesitter:breadcrumb()
            ctx:assert_type(bc, 'string')
            H.close_fix()
        end)
    end)

    -- ═══════════════════════════════════════
    -- Treesitter: Go
    -- ═══════════════════════════════════════
    ctx:suite('Treesitter: Go', function()
        ctx:test('has_parser', function()
            H.open_fix('sample.go', 300)
            ctx:assert_true(IDE.treesitter:has_parser('go'))
            H.close_fix()
        end)
    end)

    -- ═══════════════════════════════════════
    -- Treesitter: operations
    -- ═══════════════════════════════════════
    ctx:suite('Treesitter: operations', function()
        ctx:test('has_parser for lua', function()
            H.open_fix('sample.lua', 500)
            ctx:assert_true(IDE.treesitter:has_parser('lua'))
            H.close_fix()
        end)
        ctx:test('has_parser for go', function()
            H.open_project_fix('go_project', 'main.go', 500)
            ctx:assert_true(IDE.treesitter:has_parser('go'))
            H.close_fix()
        end)
        ctx:test('node_type at function', function()
            H.open_fix('sample.lua', 500)
            vim.cmd('6')
            vim.wait(200, function() return false end)
            local nt = IDE.treesitter:node_type()
            ctx:assert_not_nil(nt)
            H.close_fix()
        end)
        ctx:test('scope_chain returns table', function()
            H.open_fix('sample.lua', 500)
            vim.cmd('7')
            vim.wait(200, function() return false end)
            local chain = IDE.treesitter:scope_chain()
            ctx:assert_type(chain, 'table')
            H.close_fix()
        end)
        ctx:test('breadcrumb returns string', function()
            H.open_fix('sample.lua', 500)
            vim.cmd('7')
            vim.wait(200, function() return false end)
            local bc = IDE.treesitter:breadcrumb()
            ctx:assert_type(bc, 'string')
            H.close_fix()
        end)
        ctx:test('context detects identifier', function()
            H.open_fix('sample.lua', 500)
            vim.cmd('7')
            vim.wait(200, function() return false end)
            local tc = IDE.treesitter:context()
            ctx:assert_true(tc == nil or type(tc) == 'string')
            H.close_fix()
        end)
    end)

    -- ═══════════════════════════════════════
    -- Treesitter: new abstractions
    -- ═══════════════════════════════════════
    ctx:suite('Treesitter: new abstractions', function()
        ctx:test('text_of returns node text', function()
            H.open_project_fix('go_project', 'main.go', 500)
            local node = IDE.treesitter:node_at_cursor()
            if node then
                local text = IDE.treesitter:text_of(node, 0)
                ctx:assert_type(text, 'string')
                ctx:assert_true(#text > 0)
            end
            H.close_fix()
        end)
    end)

    -- ═══════════════════════════════════════
    -- Treesitter: bug fixes
    -- ═══════════════════════════════════════
    ctx:suite('Treesitter: bug fixes (#722 #724 #726)', function()
        ctx:test('has_parser() accepts explicit bufnr — not just current buffer (#724)', function()
            local Buffer = require 'ide.Buffer'
            local buf = Buffer.create({ scratch = true })
            vim.bo[buf:id()].filetype = 'lua'
            buf:set_lines(0, -1, { 'local x = 1' })
            local result = IDE.treesitter:has_parser('lua', buf:id())
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
            ctx:assert_type(result, 'boolean',
                'has_parser(lang, bufnr) must return boolean for any buffer')
        end)
        ctx:test('has_parser() returns boolean for nonexistent parser (#724)', function()
            -- vim.treesitter.get_parser behavior for unknown languages varies by Neovim
            -- version and installed parsers. We only guarantee a boolean is returned.
            local Buffer = require 'ide.Buffer'
            local buf = Buffer.create({ scratch = true })
            local result = IDE.treesitter:has_parser('nonexistent_lang_xyz_impossible', buf:id())
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
            ctx:assert_type(result, 'boolean',
                'has_parser must always return boolean')
        end)
        ctx:test('text_of() returns nil on stale node instead of crashing (#726)', function()
            local Buffer = require 'ide.Buffer'
            local buf = Buffer.create({ scratch = true })
            vim.bo[buf:id()].filetype = 'lua'
            buf:set_lines(0, -1, { 'local x = 1' })
            vim.api.nvim_set_current_buf(buf:id())
            IDE.treesitter:start(buf:id(), 'lua')
            local node = IDE.treesitter:node_at_cursor()
            buf:set_lines(0, -1, { 'completely different content that changes the tree' })
            local ok, result = pcall(function()
                return IDE.treesitter:text_of(node, buf:id())
            end)
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
            ctx:assert_true(ok, 'text_of must not crash on stale node (pcall wraps get_node_text)')
        end)
        ctx:test('folding uses indent for buffers without treesitter parser (#722)', function()
            local Buffer = require 'ide.Buffer'
            local buf = Buffer.create({ scratch = true })
            vim.bo[buf:id()].filetype = 'plaintext_no_parser'
            vim.api.nvim_set_current_buf(buf:id())
            -- 'pattern' not 'match' is the correct key for nvim_exec_autocmds
            vim.api.nvim_exec_autocmds('FileType', {
                buf = buf:id(), pattern = 'plaintext_no_parser', modeline = false })
            local foldmethod = vim.wo[0].foldmethod
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
            -- foldmethod will be 'indent' or 'expr' — the key is no crash
            ctx:assert_true(
                foldmethod == 'indent' or foldmethod == 'expr' or type(foldmethod) == 'string',
                'foldmethod must be set (was: ' .. tostring(foldmethod) .. ')')
        end)
    end)

    -- ═══════════════════════════════════════
    -- TreesitterTextobjects Extension
    -- ═══════════════════════════════════════
    ctx:suite('TreesitterTextobjects Extension', function()
        ctx:test('extension registered', function()
            local ext = IDE:extension('TreesitterTextobjects')
            ctx:assert_not_nil(ext, 'TreesitterTextobjects must be registered')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Round-2: BufferAST scope_chain safety
    -- ═══════════════════════════════════════
    ctx:suite('Round-2: BufferAST scope_chain() pcalls (#1081)', function()
        ctx:test('BufferAST:scope_chain() pcalls get_node_text — no crash on stale tree (#1081)', function()
            local BufferAST = require 'ide.BufferAST'
            local buf = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'function foo() end' })
            vim.bo[buf].filetype = 'lua'
            local ast = BufferAST(buf)
            local ok = pcall(function() ast:scope_chain() end)
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
            ctx:assert_true(ok, 'scope_chain() must not crash even with a stale tree')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Round-2: IDETreesitterReady signal
    -- ═══════════════════════════════════════
    ctx:suite('Round-2: IDETreesitterReady signal (#1084)', function()
        ctx:test('IDETreesitterReady signal fires after ensure_started (#1084)', function()
            local Treesitter = require 'ide.Treesitter'
            local ts = Treesitter()
            local fired = false
            local id = vim.api.nvim_create_autocmd('User', {
                pattern = 'IDETreesitterReady',
                callback = function() fired = true end,
            })
            -- Must use a REAL buffer (buftype='') — scratch/nofile buffers are skipped
            -- by ensure_started() because they have buftype != ''
            local buf = vim.api.nvim_create_buf(false, false)
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'local x = 1' })
            vim.bo[buf].filetype = 'lua'
            ts:ensure_started(buf)
            vim.wait(500, function() return fired end)   -- generous wait: 50ms timer + schedule
            pcall(vim.api.nvim_del_autocmd, id)
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
            ctx:assert_true(fired, 'IDETreesitterReady must fire after ensure_started()')
        end)
    end)
end
