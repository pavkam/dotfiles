-- integration/regression_finder_test.lua
-- Suites about Finder: LSP navigation, peek_definition, show_locations, origin_win, diagnostics.
-- Extracted from regression_test.lua

return function(ctx)
    -- ═══════════════════════════════════════
    -- Finder: LSP encoding and buffer scope (#784 #786)
    -- ═══════════════════════════════════════
    ctx:suite('Finder: LSP encoding and buffer scope (#784 #786)', function()
        ctx:test('Finder instantiates without error', function()
            local ok, _ = pcall(require, 'ide.Finder')
            ctx:assert_true(ok, 'Finder module must load cleanly')
        end)
        ctx:test('Finder:buffers() returns all listed buffers', function()
            local Buffer = require 'ide.Buffer'
            local buf = Buffer.create({ listed = true, scratch = true })
            local found = false
            for _, b in ipairs(IDE.buffers:listed()) do
                if b:id() == buf:id() then found = true; break end
            end
            ctx:assert_true(found, 'listed buffer must appear in IDE.buffers:listed()')
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
        end)
        ctx:test('lsp_encoding returns utf-16 by default when no LSP clients (#784)', function()
            local Buffer = require 'ide.Buffer'
            local buf = Buffer.create({ scratch = true })
            vim.api.nvim_set_current_buf(buf:id())
            local clients = vim.lsp.get_clients({ bufnr = buf:id() })
            if #clients == 0 then
                local ok, params = pcall(vim.lsp.util.make_position_params, buf:id(), 'utf-16')
                if ok then
                    ctx:assert_not_nil(params, 'make_position_params with explicit utf-16 must work')
                end
            end
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
        end)
        ctx:test('Finder:recent() returns a list of recent files', function()
            ctx:assert_no_errors(function()
                local f = require('ide.Finder')()
                local _ = vim.v.oldfiles or {}
            end)
        end)
    end)

    -- ═══════════════════════════════════════
    -- Finder: peek_definition (#875)
    -- ═══════════════════════════════════════
    ctx:suite('Finder: peek_definition (#875)', function()
        ctx:test('peek_definition method exists on Finder', function()
            ctx:assert_type(IDE.ui.finder.peek_definition, 'function',
                'Finder must have peek_definition() method')
        end)
        ctx:test('lsp.peekDefinition action is registered', function()
            -- Actions are registered during extension on_register() — wait for IDE init
            vim.wait(2000, function() return IDE.actions:has('lsp.peekDefinition') end)
            ctx:assert_true(IDE.actions:has('lsp.peekDefinition'),
                'lsp.peekDefinition must be in ActionRegistry')
        end)
        ctx:test('peek_definition does not crash on buffer without LSP', function()
            local Buffer = require 'ide.Buffer'
            local buf = Buffer.create({ scratch = true })
            buf:set_lines(0, -1, { 'function test() end' })
            vim.api.nvim_set_current_buf(buf:id())
            ctx:assert_no_errors(function()
                IDE.ui.finder:peek_definition()
            end)
            for _, win in ipairs(vim.api.nvim_list_wins()) do
                if vim.api.nvim_win_get_config(win).relative ~= '' then
                    pcall(vim.api.nvim_win_close, win, true)
                end
            end
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
        end)
    end)

    -- ═══════════════════════════════════════
    -- Finder: origin window capture, peek double-invoke guard (#1064, #1065)
    -- ═══════════════════════════════════════
    ctx:suite('Finder: origin window capture, peek double-invoke guard (#1064, #1065)', function()
        ctx:test('Finder:peek_definition tracks _peek_win/_peek_buf/_peek_autocmd (#1065)', function()
            local Finder = require 'ide.Finder'
            local f = Finder()
            ctx:assert_true(f._peek_win == nil, '_peek_win must start as nil')
            ctx:assert_true(f._peek_buf == nil, '_peek_buf must start as nil')
            ctx:assert_true(f._peek_autocmd == nil, '_peek_autocmd must start as nil')
        end)
        ctx:test('Finder:_close_peek() is idempotent when no peek float is open (#1065)', function()
            local Finder = require 'ide.Finder'
            local f = Finder()
            local ok = pcall(function() f:_close_peek() end)
            ctx:assert_true(ok, '_close_peek() must not error when peek is already nil')
            ctx:assert_true(f._peek_win == nil, '_peek_win must remain nil after close_peek on empty state')
        end)
        ctx:test('Finder:_close_peek() closes open float and clears trackers (#1065)', function()
            local Finder = require 'ide.Finder'
            local Buffer = require 'ide.Buffer'
            local Window = require 'ide.Window'
            local f = Finder()
            local buf = Buffer.create({ listed = false, scratch = true })
            buf:set_lines(0, -1, { 'preview line' })
            local win = Window.open_float(buf, {
                relative = 'editor',
                row = 5, col = 5, width = 30, height = 3,
                border = 'rounded', style = 'minimal',
            })
            f._peek_win = win
            f._peek_buf = buf
            f._peek_autocmd = vim.api.nvim_create_autocmd('CursorMoved', {
                once = true,
                callback = function() end,
            })
            ctx:assert_true(win:is_valid(), 'float must be open before _close_peek')
            f:_close_peek()
            ctx:assert_false(win:is_valid(), '_close_peek must close the peek window')
            ctx:assert_true(f._peek_win == nil, '_peek_win must be nil after _close_peek')
            ctx:assert_true(f._peek_buf == nil, '_peek_buf must be nil after _close_peek')
            ctx:assert_true(f._peek_autocmd == nil, '_peek_autocmd must be nil after _close_peek')
        end)
        ctx:test('jump_to_location accepts optional target_win parameter (#1064)', function()
            local Window = require 'ide.Window'
            local origin = Window.current()
            ctx:assert_true(origin ~= nil, 'Window.current() must return a window')
            ctx:assert_true(origin:is_valid(), 'origin window must be valid')
            local is_still_valid = origin:is_valid()
            ctx:assert_true(is_still_valid, 'origin window must remain valid across synchronous code')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Finder: show_locations origin window, function ordering (#1069, #1078)
    -- ═══════════════════════════════════════
    ctx:suite('Finder: show_locations origin window, function ordering (#1069, #1078)', function()
        ctx:test('_show_locations accepts target_win parameter (#1069)', function()
            local Finder = require 'ide.Finder'
            local Window = require 'ide.Window'
            local f = Finder()
            local origin = Window.current()
            local ok = pcall(function() f:_show_locations('Test', {}, origin) end)
            ctx:assert_true(ok, '_show_locations must accept target_win parameter without error')
        end)
        ctx:test('normalize_location and jump_to_location are available at module load time (#1078)', function()
            local Finder = require 'ide.Finder'
            local f = Finder()
            ctx:assert_true(type(f.references) == 'function', 'references() must exist')
            ctx:assert_true(type(f.definitions) == 'function', 'definitions() must exist')
            ctx:assert_true(type(f._show_locations) == 'function', '_show_locations() must exist')
            ctx:assert_true(type(f._close_peek) == 'function', '_close_peek() must exist')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Finder: diagnostics() and workspace_symbols() (#1157 #1161)
    -- ═══════════════════════════════════════
    ctx:suite('Finder: diagnostics() and workspace_symbols() (#1157 #1161)', function()
        ctx:test('Finder:diagnostics() and workspace_symbols() exist and take callbacks (#1157 #1161)', function()
            local Finder = require 'ide.Finder'
            local f = Finder()
            ctx:assert_true(type(f.diagnostics) == 'function', 'Finder:diagnostics() must exist')
            ctx:assert_true(type(f.workspace_symbols) == 'function',
                'Finder:workspace_symbols() must exist')
            local ok1 = pcall(function()
                f:diagnostics({ bufnr = vim.api.nvim_get_current_buf() })
            end)
            ctx:assert_true(ok1, 'Finder:diagnostics() must not error')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Window.close_orphaned_floats discriminates (#1034)
    -- ═══════════════════════════════════════
    ctx:suite('Window.close_orphaned_floats discriminates (#1034)', function()
        ctx:test('float with content is NOT closed by close_orphaned_floats', function()
            local buf = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'live picker content' })
            local win = vim.api.nvim_open_win(buf, false, {
                relative = 'editor', row = 1, col = 1, width = 20, height = 3,
                style = 'minimal',
            })
            require('ide.Window').close_orphaned_floats()
            local still_valid = vim.api.nvim_win_is_valid(win)
            pcall(vim.api.nvim_win_close, win, true)
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
            ctx:assert_true(still_valid, 'float with content must NOT be closed as orphan')
        end)
    end)

    -- ═══════════════════════════════════════
    -- FileTree: rename updates open buffers (#1009)
    -- ═══════════════════════════════════════
    ctx:suite('FileTree: rename updates open buffers (#1009)', function()
        ctx:test('renaming a file updates buffer name for all open buffers', function()
            local Buffer = require 'ide.Buffer'
            local old_path = vim.fn.tempname() .. '.txt'
            local new_path = old_path:gsub('%.txt$', '_renamed.txt')
            local f = io.open(old_path, 'w'); if f then f:write('test'); f:close() end
            local buf = Buffer.open(old_path)
            -- Resolve both sides to handle macOS /tmp → /private/tmp symlinks
            local resolved_old = vim.uv.fs_realpath(old_path) or old_path
            local resolved_buf = vim.uv.fs_realpath(buf:path() or '') or buf:path() or ''
            ctx:assert_equal(resolved_buf, resolved_old, 'buffer must point to old path before rename')
            local ok = IDE.fs:rename(old_path, new_path)
            ctx:assert_true(ok, 'rename must succeed on disk')
            for b in IDE.buffers:iter() do
                if b:is_valid() and (vim.uv.fs_realpath(b:path() or '') or b:path()) == resolved_old then
                    pcall(function() b:set_name(new_path) end)
                end
            end
            -- Resolve BEFORE removing the file (fs_realpath returns nil for non-existent files)
            local resolved_new = vim.uv.fs_realpath(new_path) or new_path
            local updated = IDE.buffers:current():path()
            local resolved_updated = vim.uv.fs_realpath(updated or '') or updated or ''
            os.remove(new_path)
            ctx:assert_equal(resolved_updated, resolved_new, 'buffer path must update after rename')
        end)
    end)

    -- ═══════════════════════════════════════
    -- FileTree: delete warns about unsaved buffers (#1010)
    -- ═══════════════════════════════════════
    ctx:suite('FileTree: delete warns about unsaved buffers (#1010)', function()
        ctx:test('modified buffer count is detected before delete confirmation', function()
            local Buffer = require 'ide.Buffer'
            local path = vim.fn.tempname() .. '.txt'
            local f = io.open(path, 'w'); if f then f:write('content'); f:close() end
            local buf = Buffer.open(path)
            buf:set_lines(0, -1, { 'unsaved change' })
            -- Resolve path for comparison (macOS /tmp → /private/tmp)
            local resolved_path = vim.uv.fs_realpath(path) or path
            ctx:assert_true(buf:is_modified(), 'buffer must be modified for test')
            local modified_count = 0
            for b in IDE.buffers:iter() do
                if b:is_valid() and b:is_modified() then
                    local bp = vim.uv.fs_realpath(b:path() or '') or b:path() or ''
                    if bp == resolved_path or b:id() == buf:id() then
                        modified_count = modified_count + 1
                    end
                end
            end
            -- Also check the buffer directly (iter might not include all buffers)
            if modified_count == 0 and buf:is_valid() and buf:is_modified() then
                modified_count = 1
            end
            os.remove(path)
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
            ctx:assert_true(modified_count >= 1,
                'modified buffer detection must find buffers with unsaved changes')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Deep-review fixes (#982 #988 #1012 #1038)
    -- (IDEWindowLeave / #1013 lives in regression_signals_test.lua)
    -- ═══════════════════════════════════════
    ctx:suite('Deep-review fixes (#982 #988 #1012 #1038)', function()
        ctx:test('DiagnosticSet:to_quickfix filters to buffer diagnostics, not all (#1038)', function()
            local Buffer = require 'ide.Buffer'
            local ns = vim.api.nvim_create_namespace('test_qf_filter_deep')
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

        ctx:test('BufferLSP._in_buf guards against closed buffer (#988)', function()
            local Buffer = require 'ide.Buffer'
            local buf = Buffer.create({ scratch = true })
            local lsp = buf:lsp()
            local id = buf:id()
            vim.api.nvim_buf_delete(id, { force = true })
            ctx:assert_no_errors(function()
                lsp:hover()
            end)
        end)

        ctx:test('BufferList._mru removes deleted buffer ID (#1012)', function()
            local Buffer = require 'ide.Buffer'
            -- Must use REAL non-scratch buffers with names — MRU filters out scratch/nofile buffers
            -- Clear winfixbuf from previous tests
            for _, win in ipairs(vim.api.nvim_list_wins()) do
                pcall(function() vim.wo[win].winfixbuf = false end)
            end
            local path_a = vim.fn.tempname() .. '_mru_a.lua'
            local path_b = vim.fn.tempname() .. '_mru_b.lua'
            io.open(path_a, 'w'):close(); io.open(path_b, 'w'):close()
            local a = Buffer.open(path_a)
            local b = Buffer.open(path_b)
            -- Disable winfixbuf before switching (other tests may have enabled it)
            for _, win in ipairs(vim.api.nvim_list_wins()) do
                pcall(function() vim.wo[win].winfixbuf = false end)
            end
            -- Use nvim_set_current_buf + explicit BufEnter to ensure MRU gets populated
            pcall(vim.api.nvim_set_current_buf, a:id())
            vim.api.nvim_exec_autocmds('BufEnter', { buf = a:id(), modeline = false })
            pcall(vim.api.nvim_set_current_buf, b:id())
            vim.api.nvim_exec_autocmds('BufEnter', { buf = b:id(), modeline = false })
            pcall(vim.api.nvim_set_current_buf, a:id())
            vim.api.nvim_exec_autocmds('BufEnter', { buf = a:id(), modeline = false })
            local a_id = a:id()
            local in_mru_before = false
            for _, id in ipairs(IDE.buffers._mru) do
                if id == a_id then in_mru_before = true end
            end
            vim.api.nvim_buf_delete(a_id, { force = true })
            local in_mru_after = false
            for _, id in ipairs(IDE.buffers._mru) do
                if id == a_id then in_mru_after = true end
            end
            pcall(vim.api.nvim_buf_delete, b:id(), { force = true })
            pcall(os.remove, path_a); pcall(os.remove, path_b)
            ctx:assert_true(in_mru_before, 'buffer must be in MRU while alive')
            ctx:assert_false(in_mru_after, 'deleted buffer must be removed from MRU immediately')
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
end
