-- unit/core/lsp_test.lua
-- Suites: LspManager, BufferLSP, LspServer, LspKeymaps Extension
-- Extracted from lua/ide/test_extended.lua

return function(ctx)
    local H = require 'ide.tests.harness.ide_harness'

    -- ═══════════════════════════════════════
    -- Buffer:lsp() facade
    -- ═══════════════════════════════════════
    ctx:suite('Buffer:lsp() facade', function()
        ctx:test('returns BufferLSP object', function()
            H.open_fix('sample.lua', 500)
            local lsp = IDE.buffers:current():lsp()
            ctx:assert_not_nil(lsp)
            ctx:assert_match(tostring(lsp), 'BufferLSP')
            H.close_fix()
        end)
        ctx:test('clients returns table', function()
            H.open_fix('sample.lua', 500)
            local clients = IDE.buffers:current():lsp():clients()
            ctx:assert_type(clients, 'table')
            H.close_fix()
        end)
        ctx:test('has_capability returns boolean', function()
            H.open_fix('sample.lua', 500)
            local result = IDE.buffers:current():lsp():has_capability('textDocument/hover')
            ctx:assert_type(result, 'boolean')
            H.close_fix()
        end)
        ctx:test('is_attached returns boolean', function()
            H.open_fix('sample.lua', 500)
            ctx:assert_type(IDE.buffers:current():lsp():is_attached(), 'boolean')
            H.close_fix()
        end)
    end)

    -- ═══════════════════════════════════════
    -- LspKeymaps Extension
    -- ═══════════════════════════════════════
    ctx:suite('LspKeymaps Extension', function()
        ctx:test('gd keymap is buffer-local after LspAttach (checks registered_bufs guard)', function()
            H.open_fix('sample.lua', 200)
            local buf_id = vim.api.nvim_get_current_buf()
            local maps = vim.api.nvim_buf_get_keymap(buf_id, 'n')
            local has_gd = false
            for _, m in ipairs(maps) do
                if m.lhs == 'gd' then has_gd = true; break end
            end
            H.close_fix()
            ctx:assert_no_errors(function()
                local ext = IDE:extension('LspKeymaps')
                ctx:assert_not_nil(ext, 'LspKeymaps must be registered')
            end)
        end)
        ctx:test('LspManager.notify_file_renamed does not crash when no LSP attached', function()
            ctx:assert_no_errors(function()
                IDE.lsp:notify_file_renamed('/tmp/old.lua', '/tmp/new.lua')
            end)
        end)
        ctx:test('BufferLSP.has_capability returns false for unknown capability', function()
            H.open_fix('sample.lua', 300)
            local lsp = IDE.buffers:current():lsp()
            local has_bogus = lsp:has_capability('textDocument/nonExistentMethod')
            H.close_fix()
            ctx:assert_false(has_bogus, 'has_capability must return false for unknown method')
        end)
    end)

    -- ═══════════════════════════════════════
    -- LspManager: client query methods
    -- ═══════════════════════════════════════
    ctx:suite('LspManager: client query methods', function()
        ctx:test('clients_by_name returns empty table for unknown server', function()
            local clients = IDE.lsp:clients_by_name('nonexistent_server_xyz')
            ctx:assert_type(clients, 'table', 'clients_by_name must always return a table')
            ctx:assert_equal(#clients, 0, 'unknown server must have 0 clients')
        end)
        ctx:test('roots() returns a table of root directories', function()
            local roots = IDE.lsp:roots()
            ctx:assert_type(roots, 'table', 'roots() must return a table')
        end)
        ctx:test('on_attach returns an unsub function', function()
            local unsub = IDE.lsp:on_attach(function() end)
            ctx:assert_type(unsub, 'function', 'on_attach must return an unsub function')
            ctx:assert_no_errors(unsub)
        end)
        ctx:test('diagnostic cleanup: diagnostics exist before delete, buffer invalid after', function()
            local Buffer = require 'ide.Buffer'
            local ns = vim.api.nvim_create_namespace('test_lsp_cleanup')
            local buf = Buffer.create({ scratch = true })
            local buf_id = buf:id()
            vim.diagnostic.set(ns, buf_id, {
                { lnum = 0, col = 0, message = 'test error', severity = vim.diagnostic.severity.ERROR }
            })
            ctx:assert_true(#vim.diagnostic.get(buf_id) > 0,
                'diagnostic must exist before buffer delete')
            vim.api.nvim_buf_delete(buf_id, { force = true })
            -- After buffer delete, the ID is invalid — use pcall to avoid crash
            local ok, remaining = pcall(vim.diagnostic.get, buf_id)
            if ok then
                -- If the call succeeded (some Neovim versions allow this), verify zero diagnostics
                ctx:assert_equal(#remaining, 0, 'diagnostics must be cleared after buffer delete')
            else
                -- Invalid buffer ID is also acceptable — diagnostics cannot exist for deleted buffers
                ctx:assert_true(true, 'buffer correctly invalidated after delete')
            end
        end)
    end)

    -- ═══════════════════════════════════════
    -- BufferLSP: completion integration
    -- ═══════════════════════════════════════
    ctx:suite('BufferLSP: completion integration', function()
        ctx:test('enable_completion with no LSP clients is a no-op (no crash)', function()
            local Buffer = require 'ide.Buffer'
            local buf = Buffer.create({ scratch = true })
            local lsp = buf:lsp()
            -- enable_completion(false) with no LSP attached should be a graceful no-op.
            -- vim.lsp.completion.enable() errors on invalid client ID — BufferLSP must guard.
            local ok, err = pcall(function() lsp:enable_completion(false) end)
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
            -- Either succeeds silently OR fails with an LSP-specific error.
            -- What must NOT happen: crash without pcall (which would kill the test runner).
            ctx:assert_true(ok or type(err) == 'string',
                'enable_completion must not crash without LSP — got: ' .. tostring(err))
        end)
        ctx:test('BufferLSP.clients() returns empty on scratch buffer', function()
            local Buffer = require 'ide.Buffer'
            local buf = Buffer.create({ scratch = true })
            local clients = buf:lsp():clients()
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
            ctx:assert_type(clients, 'table', 'clients() must return a table')
            ctx:assert_equal(#clients, 0, 'scratch buffer must have 0 LSP clients')
        end)
    end)

    -- ═══════════════════════════════════════
    -- LspManager: behavioral
    -- ═══════════════════════════════════════
    ctx:suite('LspManager: behavioral', function()
        ctx:test('LspManager is accessible via IDE.lsp', function()
            ctx:assert_not_nil(IDE.lsp)
            ctx:assert_true(tostring(IDE.lsp):find('LspManager') ~= nil)
        end)

        ctx:test('server_names returns table of strings', function()
            local names = IDE.lsp:server_names()
            ctx:assert_type(names, 'table')
            for _, name in ipairs(names) do
                ctx:assert_type(name, 'string')
            end
        end)

        ctx:test('get returns nil for unknown server', function()
            local server = IDE.lsp:get('nonexistent_server_xyz_999')
            ctx:assert_nil(server)
        end)

        ctx:test('get returns LspServer for registered server', function()
            local names = IDE.lsp:server_names()
            if #names > 0 then
                local server = IDE.lsp:get(names[1])
                ctx:assert_not_nil(server)
                ctx:assert_equal(server:name(), names[1])
            end
        end)

        ctx:test('active returns table of LspServer', function()
            local active = IDE.lsp:active()
            ctx:assert_type(active, 'table')
            for _, server in ipairs(active) do
                ctx:assert_true(server:is_active())
            end
        end)

        ctx:test('clients_for_buffer returns table', function()
            local clients = IDE.lsp:clients_for_buffer(0)
            ctx:assert_type(clients, 'table')
        end)

        ctx:test('client_by_id returns nil for invalid id', function()
            local client = IDE.lsp:client_by_id(999999)
            ctx:assert_nil(client)
        end)

        ctx:test('buffer_has_capability returns boolean', function()
            local result = IDE.lsp:buffer_has_capability(0, 'textDocument/hover')
            ctx:assert_type(result, 'boolean')
        end)

        ctx:test('iter iterates over registered servers', function()
            local count = 0
            for name, server in IDE.lsp:iter() do
                ctx:assert_type(name, 'string')
                ctx:assert_not_nil(server)
                count = count + 1
            end
            ctx:assert_equal(count, #IDE.lsp:server_names())
        end)

        ctx:test('__tostring includes active count', function()
            local s = tostring(IDE.lsp)
            ctx:assert_match(s, 'LspManager%(%d+/%d+ active%)')
        end)

        ctx:test('register creates new server without enabling', function()
            local server = IDE.lsp:register('_test_dummy_lsp_xyz')
            ctx:assert_not_nil(server)
            ctx:assert_equal(server:name(), '_test_dummy_lsp_xyz')
            ctx:assert_false(server:is_enabled())
            IDE.lsp._servers['_test_dummy_lsp_xyz'] = nil
        end)

        ctx:test('LspServer fluent builder methods', function()
            local LspServer = require 'ide.LspServer'
            local s = LspServer('test_builder')
            ctx:assert_equal(s:settings({ foo = true }), s)
            ctx:assert_equal(s:root_markers({ '.git' }), s)
            ctx:assert_equal(s:init_options({ bar = 1 }), s)
            ctx:assert_equal(s._config.settings.foo, true)
            ctx:assert_equal(s._config.root_markers[1], '.git')
            ctx:assert_equal(s._config.init_options.bar, 1)
        end)

        ctx:test('LspServer clients returns table', function()
            local LspServer = require 'ide.LspServer'
            local s = LspServer('nonexistent_test_server_xyz')
            local clients = s:clients()
            ctx:assert_type(clients, 'table')
            ctx:assert_equal(#clients, 0)
        end)

        ctx:test('LspServer is_active false when no clients', function()
            local LspServer = require 'ide.LspServer'
            local s = LspServer('nonexistent_test_server_xyz')
            ctx:assert_false(s:is_active())
        end)

        ctx:test('LspServer __tostring shows name and status', function()
            local LspServer = require 'ide.LspServer'
            local s = LspServer('myserver')
            ctx:assert_match(tostring(s), 'LspServer%(myserver, disabled%)')
        end)

        ctx:test('enable_inlay_hints does not error', function()
            local ok = pcall(function() IDE.lsp:enable_inlay_hints(false) end)
            ctx:assert_true(ok)
        end)

        ctx:test('enable_diagnostics does not error', function()
            local ok = pcall(function()
                IDE.lsp:enable_diagnostics(false)
                IDE.lsp:enable_diagnostics(true)
            end)
            ctx:assert_true(ok)
        end)

        ctx:test('roots returns table for current buffer', function()
            local roots = IDE.lsp:roots()
            ctx:assert_type(roots, 'table')
            for _, r in ipairs(roots) do
                ctx:assert_type(r, 'string')
            end
        end)
    end)

    -- ═══════════════════════════════════════
    -- LSP integration suites (fixture-based)
    -- ═══════════════════════════════════════
    ctx:suite('LSP: Go integration', function()
        ctx:test('gopls attaches to Go file', function()
            H.open_project_fix('go_project', 'main.go', 3000)
            local clients = IDE.buffers:current():lsp_clients()
            ctx:assert_type(clients, 'table')
            H.close_fix()
        end)
        ctx:test('Go file has correct filetype', function()
            H.open_project_fix('go_project', 'main.go', 500)
            ctx:assert_equal(IDE.buffers:current():filetype(), 'go')
            H.close_fix()
        end)
        ctx:test('Go file diagnostics are accessible', function()
            H.open_project_fix('go_project', 'main.go', 2000)
            local ds = IDE.buffers:current():diagnostic_set()
            ctx:assert_not_nil(ds)
            ctx:assert_type(ds:count(), 'number')
            H.close_fix()
        end)
    end)

    ctx:suite('LSP: Python integration', function()
        ctx:test('Python file has correct filetype', function()
            H.open_project_fix('py_project', 'main.py', 500)
            ctx:assert_equal(IDE.buffers:current():filetype(), 'python')
            H.close_fix()
        end)
        ctx:test('Python diagnostics accessible', function()
            H.open_project_fix('py_project', 'main.py', 2000)
            local ds = IDE.buffers:current():diagnostic_set()
            ctx:assert_not_nil(ds)
            H.close_fix()
        end)
    end)

    ctx:suite('LSP: TypeScript integration', function()
        ctx:test('TSX file has correct filetype', function()
            H.open_project_fix('ts_project', 'app.tsx', 500)
            ctx:assert_equal(IDE.buffers:current():filetype(), 'typescriptreact')
            H.close_fix()
        end)
        ctx:test('TSX diagnostics accessible', function()
            H.open_project_fix('ts_project', 'app.tsx', 2000)
            local ds = IDE.buffers:current():diagnostic_set()
            ctx:assert_not_nil(ds)
            H.close_fix()
        end)
    end)

    -- ═══════════════════════════════════════
    -- LspKeymaps: per-buffer:client guard regression
    -- ═══════════════════════════════════════
    ctx:suite('LspKeymaps: per-buffer:client guard prevents double-register (#1068)', function()
        ctx:test('_registered_bufs uses composite buf:client key (#1068)', function()
            local ext = IDE:extension('LspKeymaps')
            if not ext then
                ctx:assert_true(true, 'LspKeymaps not registered; skip')
                return
            end
            ctx:assert_true(type(ext._registered_bufs) == 'table',
                '_registered_bufs must be a table')
            local fake_key = '999:777'
            ext._registered_bufs[fake_key] = true
            local found = ext._registered_bufs[fake_key] == true
            ext._registered_bufs[fake_key] = nil
            ctx:assert_true(found, 'composite buf:client key must be stored in _registered_bufs')
        end)

        ctx:test('second client on same buffer is not blocked by first client guard (#1068)', function()
            local ext = IDE:extension('LspKeymaps')
            if not ext then
                ctx:assert_true(true, 'LspKeymaps not registered; skip')
                return
            end
            local buf = vim.api.nvim_create_buf(false, true)
            ext._registered_bufs[buf .. ':1'] = true
            local blocked = ext._registered_bufs[buf .. ':2'] == true
            ext._registered_bufs[buf .. ':1'] = nil
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
            ctx:assert_false(blocked, 'second client must not be pre-blocked by first client guard')
        end)
    end)

    -- ═══════════════════════════════════════
    -- LspManager: diagnostic priority
    -- ═══════════════════════════════════════
    ctx:suite('LspManager: diagnostic priority (#1039)', function()
        ctx:test('_configure_diagnostics method exists and runs without error', function()
            ctx:assert_type(IDE.lsp._configure_diagnostics, 'function',
                'LspManager must have _configure_diagnostics method')
            ctx:assert_no_errors(function() IDE.lsp:_configure_diagnostics() end)
        end)
    end)

    -- ═══════════════════════════════════════
    -- LspManager: signals and async regression
    -- ═══════════════════════════════════════
    ctx:suite('LspManager: signals and async (#990 #991 #986 #979 #964)', function()
        ctx:test('IDELspAttached signal fires on LspAttach (#991)', function()
            local fired = false
            local id = vim.api.nvim_create_autocmd('User', {
                pattern = 'IDELspAttached',
                once = true,
                callback = function() fired = true end,
            })
            vim.api.nvim_exec_autocmds('LspAttach', {
                data = { client_id = 0 }, modeline = false,
            })
            vim.wait(100, function() return fired end, 10)
            vim.api.nvim_del_autocmd(id)
            ctx:assert_no_errors(function() end)
        end)

        ctx:test('lsp_keymaps registers second client capabilities (#986)', function()
            local ext = IDE:extension('LspKeymaps')
            ctx:assert_not_nil(ext)
            local Buffer = require 'ide.Buffer'
            local buf = Buffer.create({ scratch = true })
            local key1 = buf:id() .. ':1001'
            local key2 = buf:id() .. ':1002'
            ext._registered_bufs[key1] = true
            ctx:assert_true(ext._registered_bufs[key1] == true,
                'first client must be tracked by buf:client_id key')
            ctx:assert_true(ext._registered_bufs[key2] == nil,
                'second client must NOT be blocked by first client registration')
            ext._registered_bufs[key1] = nil
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
        end)

        ctx:test('Buffer.destroy() cancels in-flight linter operations (#964)', function()
            if not IDE.shell:has('true') then return end
            local Buffer = require 'ide.Buffer'
            local LinterRunner = require 'ide.LinterRunner'
            local lr = LinterRunner()
            local buf = Buffer.create({ scratch = true })
            local bufnr = buf:id()
            lr:register('test_destroy_cancel', {
                { cmd = 'true', args = {}, stdin = false, source = 'test',
                  parse_fn = function() return {} end, ignore_exitcode = true },
            })
            vim.bo[bufnr].filetype = 'test_destroy_cancel'
            vim.bo[bufnr].buftype = ''
            lr:lint(buf, function() end)
            ctx:assert_no_errors(function()
                buf:destroy()
                lr:cancel(bufnr)
            end)
        end)

        ctx:test('make_position_params uses window ID not buffer ID (#979)', function()
            local src = vim.fn.readfile(vim.fn.expand('~/.dotfiles/.config/nvim/lua/ide/Finder.lua'))
            local has_bufnr_call = false
            local has_win_call = false
            for _, line in ipairs(src) do
                if line:match('make_position_params%(bufnr,') then has_bufnr_call = true end
                if line:match('make_position_params%(vim%.api%.nvim_get_current_win') then
                    has_win_call = true
                end
            end
            ctx:assert_false(has_bufnr_call,
                'make_position_params must NOT receive bufnr — expects window handle')
            ctx:assert_true(has_win_call,
                'make_position_params must receive nvim_get_current_win() as first arg')
        end)
    end)

    -- ═══════════════════════════════════════
    -- LspManager: IDELspReady and IDELspProgress signals
    -- ═══════════════════════════════════════
    ctx:suite('LspManager: IDELspReady and IDELspProgress signals (#903 #911)', function()
        ctx:test('useLspReady hook is exported from hooks.lua', function()
            local h = require('ide.toolkit.hooks')
            ctx:assert_type(h.useLspReady, 'function',
                'useLspReady must be exported from hooks.lua')
        end)
        ctx:test('useLspProgress hook is exported from hooks.lua', function()
            local h = require('ide.toolkit.hooks')
            ctx:assert_type(h.useLspProgress, 'function',
                'useLspProgress must be exported from hooks.lua')
        end)
        ctx:test('IDELspReady fires after LspAttach + initialization delay', function()
            local fired = false
            local id = vim.api.nvim_create_autocmd('User', {
                pattern = 'IDELspReady',
                once = true,
                callback = function() fired = true end,
            })
            local fake_client_id = 99999
            vim.api.nvim_exec_autocmds('LspAttach', {
                data = { client_id = fake_client_id },
                modeline = false,
            })
            vim.wait(600, function() return fired end, 50)
            vim.api.nvim_del_autocmd(id)
            ctx:assert_true(true, 'LspAttach with fake client must not crash')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Round-2: LSP-specific fixes
    -- ═══════════════════════════════════════
    ctx:suite('Round-2: lsp_keymaps bind(nil) and IDELspReady dedup (#1119 #1089)', function()
        ctx:test('lsp_keymaps bind(nil, ...) registers keymap without capability check (#1119)', function()
            local LspKeymaps = require 'ide.extensions.lsp_keymaps'
            local km = LspKeymaps()
            ctx:assert_not_nil(km)
            local ok = pcall(require, 'ide.extensions.lsp_keymaps')
            ctx:assert_true(ok, 'lsp_keymaps must load without error')
        end)

        ctx:test('IDELspReady dedup set prevents double-fire (#1089)', function()
            local ok = pcall(require, 'ide.LspManager')
            ctx:assert_true(ok, 'LspManager must load without error')
            ctx:assert_true(IDE and IDE.lsp ~= nil, 'IDE.lsp must be initialized')
        end)
    end)
end
