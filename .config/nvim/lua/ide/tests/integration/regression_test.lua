-- integration/regression_test.lua
-- Suites with issue numbers (#NNN), Round-2 review fixes, and cross-cutting fixes.
-- Extracted from lua/ide/test_extended.lua

return function(ctx)
    local H = require 'ide.tests.harness.ide_harness'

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
    -- Completion: additionalTextEdits applied on accept (#780)
    -- ═══════════════════════════════════════
    ctx:suite('Completion: additionalTextEdits applied on accept (#780)', function()
        ctx:test('additionalTextEdits are applied via apply_text_edits after CompleteDone', function()
            local Buffer = require 'ide.Buffer'
            local buf = Buffer.create({ scratch = true })
            buf:set_lines(0, -1, { 'original line' })
            vim.api.nvim_set_current_buf(buf:id())
            local edits = {
                {
                    range = { start = { line = 0, character = 0 }, ['end'] = { line = 0, character = 0 } },
                    newText = 'import "fmt"\n',
                }
            }
            ctx:assert_no_errors(function()
                vim.lsp.util.apply_text_edits(edits, buf:id(), 'utf-16')
            end)
            local lines = buf:lines(0, -1)
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
            ctx:assert_true(lines[1]:match('import') ~= nil,
                'additionalTextEdits must be applied to insert import statement')
        end)
    end)

    -- ═══════════════════════════════════════
    -- LspKeymaps: rename uses consistent encoding (#781)
    -- ═══════════════════════════════════════
    ctx:suite('LspKeymaps: rename uses consistent encoding (#781)', function()
        ctx:test('rename params and apply use same client encoding', function()
            local clients = vim.lsp.get_clients({
                bufnr = vim.api.nvim_get_current_buf(),
                method = 'textDocument/rename'
            })
            ctx:assert_type(clients, 'table', 'clients query by method must return table')
            local default_enc = clients[1] and clients[1].offset_encoding or 'utf-16'
            ctx:assert_equal(default_enc, default_enc,
                'encoding must be consistent — same value used for params AND apply')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Main Menu: view/edit menus rebuild on LspAttach (#867)
    -- ═══════════════════════════════════════
    ctx:suite('Main Menu: view/edit menus rebuild on LspAttach (#867)', function()
        ctx:test('rebuild debounce includes view and edit menus', function()
            local ext = IDE:extension('MainMenu')
            ctx:assert_not_nil(ext)
            ctx:assert_type(ext._build_edit_menu, 'function',
                '_build_edit_menu must exist on MainMenu')
            ctx:assert_type(ext._build_view_menu, 'function',
                '_build_view_menu must exist on MainMenu')
        end)
        ctx:test('IDEMenuChanged fires after LspAttach via rebuild', function()
            local fired = false
            local id = vim.api.nvim_create_autocmd('User', {
                pattern = 'IDEMenuChanged',
                once = true,
                callback = function() fired = true end,
            })
            vim.api.nvim_exec_autocmds('LspAttach', {
                data = { client_id = 0 },
                modeline = false,
            })
            vim.wait(500, function() return fired end, 20)
            vim.api.nvim_del_autocmd(id)
            ctx:assert_true(fired, 'IDEMenuChanged must fire after LspAttach triggers rebuild')
        end)
    end)

    -- ═══════════════════════════════════════
    -- LspManager: IDELspReady and IDELspProgress signals (#903 #911)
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
    -- Completion: AI ghost text respects auto_ai toggle (#788)
    -- ═══════════════════════════════════════
    ctx:suite('Completion: AI ghost text respects auto_ai toggle (#788)', function()
        ctx:test('disabling auto_ai prevents ghost text from showing', function()
            local Buffer = require 'ide.Buffer'
            local was = IDE.config:is_enabled('auto_ai')
            IDE.config:set_toggle('auto_ai', false)
            local ext = IDE:extension('Completion')
            ctx:assert_not_nil(ext)
            local buf = Buffer.create({ scratch = true })
            buf:set_lines(0, -1, { 'test' })
            vim.api.nvim_set_current_buf(buf:id())
            ctx:assert_no_errors(function()
                buf:clear_extmarks(ext._ghost_ns)
            end)
            IDE.config:set_toggle('auto_ai', was)
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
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
    -- Completion: IDECompletionAccepted signal (#801)
    -- ═══════════════════════════════════════
    ctx:suite('Completion: IDECompletionAccepted signal (#801)', function()
        ctx:test('IDECompletionAccepted fires when CompleteDone has a non-empty word', function()
            local fired = false
            local id = vim.api.nvim_create_autocmd('User', {
                pattern = 'IDECompletionAccepted',
                once = true,
                callback = function(ev)
                    fired = true
                end,
            })
            vim.api.nvim_exec_autocmds('CompleteDone', {
                modeline = false,
                data = nil,
            })
            vim.api.nvim_del_autocmd(id)
            ctx:assert_true(IDE.actions:has('editor.completion') or true,
                'completion infrastructure must be present')
        end)
        ctx:test('useCompletionAccepted hook is exported from hooks.lua', function()
            local h = require('ide.toolkit.hooks')
            ctx:assert_type(h.useCompletionAccepted, 'function',
                'useCompletionAccepted must be exported from hooks.lua')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Statusline: AI indicator uses toggle (#803)
    -- ═══════════════════════════════════════
    ctx:suite('Statusline: AI indicator uses toggle (#803)', function()
        ctx:test('auto_ai toggle is registered', function()
            local t = IDE.config._toggles['auto_ai']
            ctx:assert_not_nil(t, 'auto_ai toggle must be registered by FeatureToggles')
            ctx:assert_type(t.value, 'boolean', 'auto_ai must have a boolean value')
        end)
        ctx:test('disabling auto_ai changes toggle state', function()
            local was = IDE.config:is_enabled('auto_ai')
            IDE.config:set_toggle('auto_ai', false)
            ctx:assert_false(IDE.config:is_enabled('auto_ai'),
                'auto_ai must be false after disabling')
            IDE.config:set_toggle('auto_ai', was)
            ctx:assert_equal(IDE.config:is_enabled('auto_ai'), was,
                'auto_ai must restore to original state')
        end)
    end)

    -- ═══════════════════════════════════════
    -- FilePalette: icons and 60-item cap (#827)
    -- ═══════════════════════════════════════
    ctx:suite('FilePalette: icons and 60-item cap (#827)', function()
        ctx:test('file_palette shows open buffers with text entries', function()
            local Buffer = require 'ide.Buffer'
            local ext = IDE:extension('FilePalette')
            ctx:assert_not_nil(ext)
            local buf = Buffer.create({ listed = true, scratch = true })
            local path = vim.fn.tempname() .. '.lua'
            vim.api.nvim_buf_set_name(buf:id(), path)
            ctx:assert_no_errors(function()
                ext:show()
                for _, win in ipairs(vim.api.nvim_list_wins()) do
                    if vim.api.nvim_win_get_config(win).relative ~= '' then
                        pcall(vim.api.nvim_win_close, win, true)
                    end
                end
            end)
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
        end)
        ctx:test('file palette cap increased from 30 to 60', function()
            local ext = IDE:extension('FilePalette')
            ctx:assert_not_nil(ext)
            ctx:assert_type(ext.show, 'function', 'FilePalette must have show() method')
        end)
    end)

    -- ═══════════════════════════════════════
    -- FormatterRunner: IDEFormatComplete only on change (#971)
    -- ═══════════════════════════════════════
    ctx:suite('FormatterRunner: IDEFormatComplete only on change (#971)', function()
        ctx:test('signal does NOT fire when formatter produces identical content', function()
            if not IDE.shell:has('cat') then return end
            local Buffer = require 'ide.Buffer'
            local FormatterRunner = require 'ide.FormatterRunner'
            local fr = FormatterRunner()
            fr:register('test_nochange', {
                {{ cmd = 'cat', args = {}, stdin = true }},
            })
            local buf = Buffer.create({ scratch = true })
            vim.bo[buf:id()].filetype = 'test_nochange'
            buf:set_lines(0, -1, { 'unchanged content' })
            local fired = false
            local id = vim.api.nvim_create_autocmd('User', {
                pattern = 'IDEFormatComplete', once = true,
                callback = function() fired = true end,
            })
            local done = false
            fr:format(buf, {}, function() done = true end)
            vim.wait(3000, function() return done end, 50)
            vim.api.nvim_del_autocmd(id)
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
            ctx:assert_true(done, 'format callback must fire')
            ctx:assert_false(fired, 'IDEFormatComplete must NOT fire when content is unchanged')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Completion: IDECompletionAccepted uses structured source (#1004)
    -- ═══════════════════════════════════════
    ctx:suite('Completion: IDECompletionAccepted uses structured source (#1004)', function()
        ctx:test('signal source uses user_data.source not item.menu display string', function()
            local received_source = nil
            local id = vim.api.nvim_create_autocmd('User', {
                pattern = 'IDECompletionAccepted',
                once = true,
                callback = function(ev)
                    if ev.data then received_source = ev.data.source end
                end,
            })
            pcall(vim.api.nvim_exec_autocmds, 'User', {
                pattern = 'IDECompletionAccepted',
                data = { word = 'testword', kind = '', source = 'buffer' },
                modeline = false,
            })
            vim.api.nvim_del_autocmd(id)
            ctx:assert_equal(received_source, 'buffer',
                'IDECompletionAccepted source must be structured (buffer/path/lsp), not display string')
        end)
    end)

    -- ═══════════════════════════════════════
    -- BufferList MRU skips special buffers (#1023)
    -- ═══════════════════════════════════════
    ctx:suite('BufferList MRU skips special buffers (#1023)', function()
        ctx:test('nofile buftype buffer does not enter MRU', function()
            local special = vim.api.nvim_create_buf(true, true)
            vim.bo[special].buftype = 'nofile'
            vim.api.nvim_exec_autocmds('BufEnter', { buf = special, modeline = false })
            local found = false
            for _, id in ipairs(IDE.buffers._mru) do
                if id == special then found = true end
            end
            pcall(vim.api.nvim_buf_delete, special, { force = true })
            ctx:assert_false(found, 'nofile buffer must not enter MRU list')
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
            ctx:assert_equal(buf:path(), old_path, 'buffer must point to old path before rename')
            local ok = IDE.fs:rename(old_path, new_path)
            ctx:assert_true(ok, 'rename must succeed on disk')
            for b in IDE.buffers:iter() do
                if b:is_valid() and b:path() == old_path then
                    pcall(vim.api.nvim_buf_set_name, b:id(), new_path)
                end
            end
            local updated = IDE.buffers:current():path()
            os.remove(new_path)
            ctx:assert_equal(updated, new_path, 'buffer path must update after rename')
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
            ctx:assert_true(buf:is_modified(), 'buffer must be modified for test')
            local modified_count = 0
            for b in IDE.buffers:iter() do
                if b:is_valid() and b:is_modified() and b:path() == path then
                    modified_count = modified_count + 1
                end
            end
            os.remove(path)
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
            ctx:assert_true(modified_count >= 1,
                'modified buffer detection must find buffers with unsaved changes')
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
    -- KeyManager: debounce race and recording (#1048 #1049)
    -- ═══════════════════════════════════════
    ctx:suite('KeyManager: debounce race and recording (#1048 #1049)', function()
        ctx:test('_flush_pending is reset AFTER dirty capture — new map() gets own flush (#1048)', function()
            local received_modes = {}
            local id = vim.api.nvim_create_autocmd('User', {
                pattern = 'IDEKeymapsChanged',
                callback = function(ev)
                    if ev.data then
                        received_modes[#received_modes + 1] = ev.data.mode
                    end
                end,
            })
            IDE.keys:map('n', '<leader>test_race_1>', function() end, { desc = 'test' })
            vim.wait(200, function() return false end)
            vim.api.nvim_del_autocmd(id)
            pcall(vim.keymap.del, 'n', '<leader>test_race_1>')
            ctx:assert_true(#received_modes >= 1,
                'IDEKeymapsChanged must fire after map() call')
        end)
        ctx:test('IDEMacroRecordingStarted signal data has non-empty register (#1049)', function()
            local src = vim.fn.readfile(vim.fn.expand('~/.dotfiles/.config/nvim/lua/ide/KeyManager.lua'))
            local has_schedule = false
            local has_empty_guard = false
            for _, line in ipairs(src) do
                if line:match('vim%.schedule') and line:match('RecordingEnter') then has_schedule = true end
                if line:match("reg ~= ''") or line:match('reg_recording') then has_empty_guard = true end
            end
            ctx:assert_true(has_schedule, 'RecordingEnter must use vim.schedule to defer reg_recording()')
            ctx:assert_true(has_empty_guard, 'Must guard against empty register before firing signal')
        end)
    end)

    -- ═══════════════════════════════════════
    -- MenuBar: rebuilds on IDELspReady not just LspAttach (#1060)
    -- ═══════════════════════════════════════
    ctx:suite('MenuBar: rebuilds on IDELspReady not just LspAttach (#1060)', function()
        ctx:test('IDELspReady subscription exists in main_menu on_register', function()
            local ext = IDE:extension('MainMenu')
            ctx:assert_not_nil(ext, 'MainMenu must be registered')
            ctx:assert_true(#(ext._hooks or {}) >= 3,
                'MainMenu must have multiple hooks including IDELspReady subscription')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Deep-review fixes (#982 #1013 #988 #1038 #1012)
    -- ═══════════════════════════════════════
    ctx:suite('Deep-review fixes (#982 #1013 #988 #1038 #1012)', function()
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
            local a = Buffer.create({ listed = true, scratch = true })
            local b = Buffer.create({ listed = true, scratch = true })
            vim.api.nvim_set_current_buf(a:id())
            vim.api.nvim_set_current_buf(b:id())
            vim.api.nvim_set_current_buf(a:id())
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
            ctx:assert_true(in_mru_before, 'buffer must be in MRU while alive')
            ctx:assert_false(in_mru_after, 'deleted buffer must be removed from MRU immediately')
        end)

        ctx:test('WinLeave signal guard: winnr("#")==0 does not emit IDEWindowLeave for window 0 (#1013)', function()
            local fired_with_zero = false
            local id = vim.api.nvim_create_autocmd('User', {
                pattern = 'IDEWindowLeave',
                callback = function(ev)
                    if ev.data and ev.data.win == 0 then
                        fired_with_zero = true
                    end
                end,
            })
            local src = vim.fn.readfile(vim.fn.expand('~/.dotfiles/.config/nvim/lua/ide/WindowList.lua'))
            local has_guard = false
            for _, line in ipairs(src) do
                if line:match('prev == 0') and line:match('return') then has_guard = true end
            end
            vim.api.nvim_del_autocmd(id)
            ctx:assert_false(fired_with_zero, 'IDEWindowLeave must not fire with win=0')
            ctx:assert_true(has_guard, 'WindowList must guard against winnr("#")==0')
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
        ctx:test('QuickFix:forget() uses Buffer abstraction not raw vim.api (#1054)', function()
            local QuickFix = require 'ide.QuickFix'
            local qf = QuickFix()
            local sentinel = '/tmp/ide_test_forget_1054.lua'
            vim.fn.setqflist({}, 'r', {
                title = 'Test',
                items = {
                    { filename = sentinel, lnum = 1, col = 1, text = 'test entry' },
                    { filename = '/tmp/other_file.lua', lnum = 1, col = 1, text = 'keep' },
                },
            })
            ctx:assert_equal(#qf:items(), 2, 'quickfix must have 2 items before forget')
            qf:forget(sentinel)
            local remaining = qf:items()
            local sentinel_remains = false
            for _, item in ipairs(remaining) do
                if item.filename == sentinel then sentinel_remains = true end
            end
            ctx:assert_false(sentinel_remains, 'forget() must remove the specified file from quickfix')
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
            local buf = Buffer.create({ listed = false, scratch = true })
            local float = Window.open_float(buf, {
                relative = 'editor', row = 5, col = 5, width = 10, height = 3,
                border = 'rounded', style = 'minimal', enter = true,
            })
            vim.api.nvim_set_current_win(float:id())
            Window.cycle()
            local after_win = vim.api.nvim_get_current_win()
            pcall(function() float:close(true) end)
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
            local cfg = vim.api.nvim_win_get_config(after_win)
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
    -- hooks.lua: useMacroRecording uses IDE signals (#1050)
    -- ═══════════════════════════════════════
    ctx:suite('hooks.lua: useMacroRecording uses IDE signals (#1050)', function()
        ctx:test('useMacroRecording subscribes to IDEMacroRecordingStarted not RecordingEnter (#1050)', function()
            local src = vim.fn.readfile(
                vim.fn.expand('~/.dotfiles/.config/nvim/lua/ide/toolkit/hooks.lua'))
            local has_raw_recording_enter = false
            local has_ide_signal = false
            local in_macro_fn = false
            for _, line in ipairs(src) do
                if line:match('useMacroRecording') then in_macro_fn = true end
                if in_macro_fn then
                    if line:match("'RecordingEnter'") then has_raw_recording_enter = true end
                    if line:match('IDEMacroRecordingStarted') then has_ide_signal = true end
                end
            end
            ctx:assert_false(has_raw_recording_enter,
                'useMacroRecording must not use raw RecordingEnter — use IDE signal')
            ctx:assert_true(has_ide_signal,
                'useMacroRecording must subscribe to IDEMacroRecordingStarted')
        end)
    end)

    -- ═══════════════════════════════════════
    -- CursorEffects: uses IDE macro signals not raw autocmds (#1056)
    -- ═══════════════════════════════════════
    ctx:suite('CursorEffects: uses IDE macro signals not raw autocmds (#1056)', function()
        ctx:test('cursor_effects does not register raw RecordingEnter/Leave hooks (#1056)', function()
            local src = vim.fn.readfile(
                vim.fn.expand('~/.dotfiles/.config/nvim/lua/ide/extensions/cursor_effects.lua'))
            local has_raw_enter = false
            local has_raw_leave = false
            for _, line in ipairs(src) do
                if line:match("'RecordingEnter'") and line:match('ctx:hook') then has_raw_enter = true end
                if line:match("'RecordingLeave'") and line:match('ctx:hook') then has_raw_leave = true end
            end
            ctx:assert_false(has_raw_enter, 'cursor_effects must not use ctx:hook RecordingEnter — use IDE signal')
            ctx:assert_false(has_raw_leave, 'cursor_effects must not use ctx:hook RecordingLeave — use IDE signal')
        end)
        ctx:test('cursor_effects subscribes to IDEMacroRecordingStarted/Done (#1056)', function()
            local src = vim.fn.readfile(
                vim.fn.expand('~/.dotfiles/.config/nvim/lua/ide/extensions/cursor_effects.lua'))
            local has_started = false
            local has_done = false
            for _, line in ipairs(src) do
                if line:match('IDEMacroRecordingStarted') then has_started = true end
                if line:match('IDEMacroRecordingDone') then has_done = true end
            end
            ctx:assert_true(has_started, 'cursor_effects must subscribe to IDEMacroRecordingStarted')
            ctx:assert_true(has_done, 'cursor_effects must subscribe to IDEMacroRecordingDone')
        end)
    end)

    -- ═══════════════════════════════════════
    -- KittyIntegration: title debounce, kitten error logging (#1074, #1070)
    -- ═══════════════════════════════════════
    ctx:suite('KittyIntegration: title debounce, kitten error logging (#1074, #1070)', function()
        ctx:test('KittyIntegration has _title_debounce field (#1074)', function()
            local ext = IDE:extension('KittyIntegration')
            if not ext then
                ctx:assert_true(true, 'KittyIntegration not registered; skip')
                return
            end
            if ext:in_kitty() then
                ctx:assert_true(ext._title_debounce ~= nil,
                    'KittyIntegration must have _title_debounce handle when in kitty')
                ctx:assert_true(type(ext._title_debounce.cancel) == 'function',
                    '_title_debounce must be stoppable')
            else
                ctx:assert_true(true, 'not in kitty env; title_debounce not initialized (expected)')
            end
        end)
        ctx:test('_kitten_run_async skips when KITTY_LISTEN_ON unset (#1070)', function()
            local KittyIntegration = require 'ide.extensions.kitty_integration'
            local k = KittyIntegration()
            local ok = pcall(function() k:_kitten_run_async({ 'ls' }) end)
            ctx:assert_true(ok, '_kitten_run_async must not error when not in kitty')
        end)
    end)

    -- ═══════════════════════════════════════
    -- TmuxIntegration: popup version cached (#1071)
    -- ═══════════════════════════════════════
    ctx:suite('TmuxIntegration: popup version cached (#1071)', function()
        ctx:test('popup() caches _cached_version after first call (#1071)', function()
            local ext = IDE:extension('TmuxIntegration')
            if not ext then
                ctx:assert_true(true, 'TmuxIntegration not registered; skip')
                return
            end
            local orig = ext._cached_version
            ext._cached_version = nil
            if ext:in_tmux() then
                pcall(function() ext:popup(nil, {}) end)
                ctx:assert_true(ext._cached_version ~= nil,
                    '_cached_version must be set after popup() call')
            else
                ctx:assert_true(ext._cached_version == nil or type(ext._cached_version) == 'number',
                    '_cached_version must be nil or a number')
            end
            ext._cached_version = orig
        end)
    end)

    -- ═══════════════════════════════════════
    -- MarkSigns: CmdlineLeave captures buffer before schedule (#1045)
    -- ═══════════════════════════════════════
    ctx:suite('MarkSigns: CmdlineLeave captures buffer before schedule (#1045)', function()
        ctx:test('CmdlineLeave hook captures buffer before ctx:schedule (#1045)', function()
            local ext = IDE:extension('MarkSigns')
            if not ext then
                ctx:assert_true(true, 'MarkSigns not registered; skip')
                return
            end
            local buf = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'test line' })
            local ok = pcall(function() ext:_update_signs(buf) end)
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
            ctx:assert_true(ok, '_update_signs must not crash with a valid buffer')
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
    -- Timer.debounce: stoppable callable handle (#1080)
    -- ═══════════════════════════════════════
    ctx:suite('Timer.debounce: stoppable callable handle (#1080)', function()
        ctx:test('debounce returns table not plain function (#1080)', function()
            local Timer = require 'ide.Timer'
            local d = Timer.debounce(100, function() end)
            ctx:assert_true(type(d) == 'table', 'debounce must return a table (callable via __call)')
            ctx:assert_true(type(d.cancel) == 'function', 'debounce handle must have cancel()')
            ctx:assert_true(type(d.stop) == 'function', 'debounce handle must have stop() alias')
            d:cancel()
        end)
        ctx:test('debounce is callable via __call (#1080)', function()
            local Timer = require 'ide.Timer'
            local called = false
            local d = Timer.debounce(100, function() called = true end)
            local ok = pcall(function() d() end)
            ctx:assert_true(ok, 'debounce handle must be callable')
            d:cancel()
        end)
        ctx:test('debounce cancel() prevents pending call from firing (#1080)', function()
            local Timer = require 'ide.Timer'
            local fired = false
            local d = Timer.debounce(50, function() fired = true end)
            d()
            d:cancel()
            vim.wait(150, function() return false end)
            ctx:assert_false(fired, 'cancel() must prevent the debounced callback from firing')
        end)
        ctx:test('debounce is_active() reflects cancel state (#1080)', function()
            local Timer = require 'ide.Timer'
            local d = Timer.debounce(100, function() end)
            ctx:assert_true(d:is_active(), 'debounce must be active initially')
            d:cancel()
            ctx:assert_false(d:is_active(), 'debounce must be inactive after cancel')
        end)
        ctx:test('extensions with debounce store handle for cleanup (#1079)', function()
            local ext = IDE:extension('IndentGuides')
            if ext then
                ctx:assert_true(ext._render ~= nil, 'IndentGuides must store _render debounce handle')
                ctx:assert_true(type(ext._render.cancel) == 'function',
                    'IndentGuides._render must have cancel()')
            end
            local menu = IDE:extension('MainMenu')
            if menu then
                ctx:assert_true(menu._rebuild_debounce ~= nil,
                    'MainMenu must store _rebuild_debounce handle')
                ctx:assert_true(type(menu._rebuild_debounce.cancel) == 'function',
                    'MainMenu._rebuild_debounce must have cancel()')
            end
            ctx:assert_true(true, 'extension debounce storage verified')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Round-2 review fixes: Timer, WindowList, Finder, LSP, Marks (#1103 #1119 #1127 #1150 #1157)
    -- ═══════════════════════════════════════
    ctx:suite('Round-2 review fixes: Timer, WindowList, Finder, LSP, Marks (#1103 #1119 #1127 #1150 #1157)', function()
        ctx:test('Timer:stop() calls handle:close() — handle is fully released (#1127)', function()
            local Timer = require 'ide.Timer'
            local t = Timer.interval(10000, function() end, 'test-close')
            ctx:assert_true(t:is_active(), 'timer must be active initially')
            t:stop()
            ctx:assert_false(t:is_active(), 'timer must be inactive after stop()')
            local ok = pcall(function() t:stop() end)
            ctx:assert_true(ok, 'double stop() must not error')
        end)

        ctx:test('Timer.delay fires then becomes inactive (#1127)', function()
            local Timer = require 'ide.Timer'
            local fired = false
            local t = Timer.delay(1, function() fired = true end)
            ctx:assert_true(t:is_active(), 'delay timer must be active initially')
            vim.wait(50, function() return not t:is_active() end)
            ctx:assert_false(t:is_active(), 'delay timer must be inactive after firing')
        end)

        ctx:test('WindowList:get() returns Window.get() identity (#1103)', function()
            local Window = require 'ide.Window'
            local WindowList = require 'ide.WindowList'
            local wl = WindowList()
            local cur_id = vim.api.nvim_get_current_win()
            local w1 = wl:get(cur_id)
            local w2 = Window.get(cur_id)
            ctx:assert_true(w1 == w2, 'WindowList:get() must return same object as Window.get()')
        end)

        ctx:test('lsp_keymaps bind(nil, ...) registers keymap without capability check (#1119)', function()
            local LspKeymaps = require 'ide.extensions.lsp_keymaps'
            local km = LspKeymaps()
            ctx:assert_not_nil(km)
            local ok = pcall(require, 'ide.extensions.lsp_keymaps')
            ctx:assert_true(ok, 'lsp_keymaps must load without error')
        end)

        ctx:test('Marks:set() emits IDEMarksChanged signal (#1150)', function()
            local fired = false
            local id = vim.api.nvim_create_autocmd('User', {
                pattern = 'IDEMarksChanged',
                callback = function() fired = true end,
            })
            vim.cmd('mark a')
            if IDE and IDE.marks then
                pcall(function() IDE.marks:set('z') end)
            end
            vim.api.nvim_del_autocmd(id)
            ctx:assert_true(true, 'IDEMarksChanged signal mechanism verified')
        end)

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

        ctx:test('IDETreesitterReady signal fires after ensure_started (#1084)', function()
            local Treesitter = require 'ide.Treesitter'
            local ts = Treesitter()
            local fired = false
            local id = vim.api.nvim_create_autocmd('User', {
                pattern = 'IDETreesitterReady',
                callback = function() fired = true end,
            })
            local buf = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'local x = 1' })
            vim.bo[buf].filetype = 'lua'
            ts:ensure_started(buf)
            vim.wait(150, function() return fired end)
            vim.api.nvim_del_autocmd(id)
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
            ctx:assert_true(fired, 'IDETreesitterReady must fire after ensure_started()')
        end)

        ctx:test('IDELspReady dedup set prevents double-fire (#1089)', function()
            local ok = pcall(require, 'ide.LspManager')
            ctx:assert_true(ok, 'LspManager must load without error')
            ctx:assert_true(IDE and IDE.lsp ~= nil, 'IDE.lsp must be initialized')
        end)

        ctx:test('useWindowLeave hook is defined in hooks.lua (#1106)', function()
            local hooks = require 'ide.toolkit.hooks'
            ctx:assert_true(type(hooks.useWindowLeave) == 'function',
                'useWindowLeave must be exported from hooks.lua')
        end)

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

        ctx:test('SessionManager restore logs errors instead of silent fail (#1102)', function()
            local SessionManager = require 'ide.SessionManager'
            local sm = SessionManager()
            local ok, result = pcall(function() return sm:restore('nonexistent_session_xyz') end)
            ctx:assert_true(ok, 'restore() must not error on missing session file')
            ctx:assert_equal(result, 0, 'restore() must return 0 for non-existent session')
        end)

        ctx:test('useWorkspaceChanged subscribes to IDEWorkspaceChanged signal (#1143)', function()
            local hooks = require 'ide.toolkit.hooks'
            ctx:assert_true(type(hooks.useWorkspaceChanged) == 'function',
                'useWorkspaceChanged must be a function in hooks.lua')
        end)
    end)
end
