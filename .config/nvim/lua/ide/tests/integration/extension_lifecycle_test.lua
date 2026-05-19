-- integration/extension_lifecycle_test.lua
-- Suites: Extension, IDE singleton, IDETest, extensions available
-- Extracted from lua/ide/test_extended.lua

return function(ctx)
    local H = require 'ide.tests.harness.ide_harness'

    -- ═══════════════════════════════════════
    -- IDE extensions available for extended tests
    -- ═══════════════════════════════════════
    ctx:suite('IDE singleton', function()
        ctx:test('IDE extensions available for extended tests', function()
            vim.wait(1000, function()
                return IDE and IDE._extensions and vim.tbl_count(IDE._extensions) >= 40
            end)
            local count = IDE and IDE._extensions and vim.tbl_count(IDE._extensions) or 0
            ctx:assert_true(count >= 40, 'must have >=40 extensions, got ' .. count)
        end)
    end)

    -- ═══════════════════════════════════════
    -- All 37 extensions
    -- ═══════════════════════════════════════
    ctx:suite('All 37 extensions', function()
        ctx:test('total >= 37', function()
            ctx:assert_true(vim.tbl_count(IDE._extensions) >= 37)
        end)
        ctx:test('all expected exist', function()
            local expected = {
                'Notifications', 'Statusline', 'AutoTag', 'IconPicker',
                'MarkdownPreview', 'TsComments', 'TsErrorTranslator',
                'IndentGuides', 'Jump', 'Folding', 'GitSigns',
                'ContextMenus', 'Panels', 'DiagnosticsPanel',
                'BufferPicker', 'TestRunner', 'FeatureToggles', 'UISelect',
                'FileOperations', 'EditorDefaults', 'BufferKeymaps',
                'EditingKeymaps', 'CursorEffects', 'FileSafety', 'SearchKeymaps',
                'Snippets', 'DebugKeymaps', 'Notes', 'Spelling', 'MarkSigns',
                'FilePalette', 'TmuxIntegration', 'SessionPersistence',
                'QuickfixKeymaps', 'LspKeymaps', 'Lazygit', 'ShellCommands',
            }
            for _, name in ipairs(expected) do
                ctx:assert_not_nil(IDE:extension(name), 'missing: ' .. name)
            end
        end)
    end)

    -- ═══════════════════════════════════════
    -- Extension: deep
    -- ═══════════════════════════════════════
    ctx:suite('Extension: deep', function()
        ctx:test('register and unregister roundtrip', function()
            local T = Class('TLife', IDE.Extension)
            function T:init() IDE.Extension.init(self, 'TLife') end
            local reg = false
            function T:on_register() reg = true end
            IDE:register_extension(T())
            ctx:assert_true(reg)
            IDE:unregister_extension('TLife')
            ctx:assert_nil(IDE:extension('TLife'))
        end)
        ctx:test('all 8 extensions active', function()
            local exts = IDE:extensions()
            ctx:assert_true(#exts >= 8)
            for _, ext in ipairs(exts) do ctx:assert_true(ext:is_enabled()) end
        end)
    end)

    -- ═══════════════════════════════════════
    -- Extension lifecycle (new runner format)
    -- ═══════════════════════════════════════
    ctx:suite('Extension lifecycle', function()
        ctx:test('register and unregister roundtrip', function()
            local T = Class('TLifeNew', IDE.Extension)
            function T:init() IDE.Extension.init(self, 'TLifeNew') end
            local reg = false
            function T:on_register() reg = true end
            IDE:register_extension(T())
            ctx:assert_true(reg)
            IDE:unregister_extension('TLifeNew')
            ctx:assert_nil(IDE:extension('TLifeNew'))
        end)
        ctx:test('all extensions active', function()
            local exts = IDE:extensions()
            ctx:assert_true(#exts >= 8)
            for _, ext in ipairs(exts) do ctx:assert_true(ext:is_enabled()) end
        end)
    end)

    -- ═══════════════════════════════════════
    -- Extension: ctx stored
    -- ═══════════════════════════════════════
    ctx:suite('Extension: ctx stored', function()
        ctx:test('extension has _ctx after registration', function()
            local found = false
            for name, ext in pairs(IDE._extensions) do
                if ext._ctx then
                    found = true
                    break
                end
            end
            ctx:assert_true(found)
        end)
        ctx:test('ctx:hook supports once option', function()
            local ext = IDE._extensions['Folding'] or IDE._extensions['Jump']
            if ext and ext._ctx then
                local hook_count_before = #ext._hooks
                ext._ctx:hook('User', function() end, { once = true, desc = 'test once hook' })
                ctx:assert_true(#ext._hooks > hook_count_before)
            end
        end)
    end)

    -- ═══════════════════════════════════════
    -- Extension: ctx:toggle slot
    -- ═══════════════════════════════════════
    ctx:suite('Extension: ctx:toggle slot', function()
        ctx:test('ctx:toggle registers toggle', function()
            local Ext = Class('TestToggleExt', IDE.Extension)
            function Ext:init() IDE.Extension.init(self, 'TestToggleExt') end
            function Ext:on_register(c)
                c:toggle('test_ctx_toggle', { desc = 'Test', default = true })
            end
            local ext = Ext()
            IDE:register_extension(ext)
            ctx:assert_true(IDE.config:is_enabled('test_ctx_toggle'))
            IDE:unregister_extension('TestToggleExt')
        end)
        ctx:test('ctx:toggle auto-cleans on disable', function()
            local Ext = Class('TestToggleClean', IDE.Extension)
            function Ext:init() IDE.Extension.init(self, 'TestToggleClean') end
            function Ext:on_register(c)
                c:toggle('test_clean_toggle', { desc = 'Clean', default = true })
            end
            local ext = Ext()
            IDE:register_extension(ext)
            ctx:assert_true(IDE.config:is_enabled('test_clean_toggle'))
            IDE:unregister_extension('TestToggleClean')
            ctx:assert_false(IDE.config:is_enabled('test_clean_toggle'))
        end)
    end)

    -- ═══════════════════════════════════════
    -- Diamond architecture: decomposed extensions
    -- ═══════════════════════════════════════
    ctx:suite('Diamond architecture: decomposed extensions', function()
        ctx:test('Panels extension registered', function()
            ctx:assert_not_nil(IDE:extension('Panels'))
        end)
        ctx:test('DiagnosticsPanel extension registered', function()
            ctx:assert_not_nil(IDE:extension('DiagnosticsPanel'))
        end)
        ctx:test('BufferPicker extension registered', function()
            ctx:assert_not_nil(IDE:extension('BufferPicker'))
        end)
        ctx:test('TestRunner extension registered', function()
            ctx:assert_not_nil(IDE:extension('TestRunner'))
        end)
        ctx:test('FeatureToggles extension registered', function()
            ctx:assert_not_nil(IDE:extension('FeatureToggles'))
        end)
        ctx:test('ContextMenus extension registered', function()
            ctx:assert_not_nil(IDE:extension('ContextMenus'))
        end)
        ctx:test('UISelect extension registered', function()
            ctx:assert_not_nil(IDE:extension('UISelect'))
        end)
        ctx:test('feature toggles are registered', function()
            ctx:assert_true(IDE.config:is_enabled('diagnostics_enabled'))
        end)
        ctx:test('total extensions >= 17', function()
            ctx:assert_true(vim.tbl_count(IDE._extensions) >= 17)
        end)
        ctx:test('IDE emits ready event', function()
            ctx:assert_not_nil(IDE.emit)
        end)
        ctx:test('buffers:switch_to exists', function()
            ctx:assert_type(IDE.buffers.switch_to, 'function')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Dispatch cleanup
    -- ═══════════════════════════════════════
    ctx:suite('Dispatch cleanup', function()
        ctx:test('Dispatch module loads without error', function()
            local ok = pcall(require, 'ide.Dispatch')
            ctx:assert_true(ok, 'Dispatch must load cleanly')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Panels: behavioral
    -- ═══════════════════════════════════════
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

    -- ═══════════════════════════════════════
    -- BufferPicker: behavioral
    -- ═══════════════════════════════════════
    ctx:suite('BufferPicker: behavioral', function()
        ctx:test('extension is registered and enabled', function()
            local ext = IDE:extension('BufferPicker')
            ctx:assert_not_nil(ext)
            ctx:assert_true(ext:is_enabled())
        end)
        ctx:test('IDEBuffers command exists', function()
            local cmds = vim.api.nvim_get_commands({})
            ctx:assert_not_nil(cmds['IDEBuffers'])
        end)
    end)

    -- ═══════════════════════════════════════
    -- FeatureToggles: behavioral
    -- ═══════════════════════════════════════
    ctx:suite('FeatureToggles: behavioral', function()
        ctx:test('extension is registered and enabled', function()
            local ext = IDE:extension('FeatureToggles')
            ctx:assert_not_nil(ext)
            ctx:assert_true(ext:is_enabled())
        end)
        ctx:test('diagnostics_enabled toggle registered', function()
            ctx:assert_true(IDE.config:is_enabled('diagnostics_enabled'))
        end)
        ctx:test('auto_ai toggle registered', function()
            local t = IDE.config._toggles['auto_ai']
            ctx:assert_not_nil(t, 'auto_ai toggle must be registered by FeatureToggles')
        end)
    end)

    -- ═══════════════════════════════════════
    -- ContextMenus: behavioral
    -- ═══════════════════════════════════════
    ctx:suite('ContextMenus: behavioral', function()
        ctx:test('extension is registered and enabled', function()
            local ext = IDE:extension('ContextMenus')
            ctx:assert_not_nil(ext)
            ctx:assert_true(ext:is_enabled())
        end)
    end)

    -- ═══════════════════════════════════════
    -- UISelect: behavioral
    -- ═══════════════════════════════════════
    ctx:suite('UISelect: behavioral', function()
        ctx:test('extension is registered and enabled', function()
            local ext = IDE:extension('UISelect')
            ctx:assert_not_nil(ext)
            ctx:assert_true(ext:is_enabled())
        end)
    end)

    -- ═══════════════════════════════════════
    -- Extension ctx:menu slot
    -- ═══════════════════════════════════════
    ctx:suite('Extension ctx:menu slot', function()
        ctx:test('MainMenu extension registered', function()
            ctx:assert_not_nil(IDE:extension('MainMenu'))
        end)
        ctx:test('MainMenu has _build_edit_menu', function()
            local ext = IDE:extension('MainMenu')
            if ext then
                ctx:assert_type(ext._build_edit_menu, 'function')
            end
        end)
    end)

    -- ═══════════════════════════════════════
    -- Notifications Extension
    -- ═══════════════════════════════════════
    ctx:suite('Notifications Extension', function()
        ctx:test('extension is registered', function()
            ctx:assert_not_nil(IDE:extension('Notifications'))
        end)
        ctx:test('debug level is suppressed', function()
            local ext = IDE:extension('Notifications')
            if ext then
                local before = #ext._visible
                ext:show('debug msg', vim.log.levels.DEBUG)
                ctx:assert_equal(#ext._visible, before)
            end
        end)
        ctx:test('dismiss_all clears state', function()
            local ext = IDE:extension('Notifications')
            if ext then
                ext._startup_suppressed = false
                ext:show('to dismiss', vim.log.levels.INFO)
                ext:dismiss_all()
                ctx:assert_equal(#ext._visible, 0)
                ctx:assert_equal(#ext._queue, 0)
            end
        end)
        ctx:test('fixed highlight groups exist', function()
            ctx:assert_not_nil(vim.api.nvim_get_hl(0, { name = 'IDENotifyInfo', link = false }).fg)
            ctx:assert_not_nil(vim.api.nvim_get_hl(0, { name = 'IDENotifyWarn', link = false }).fg)
            ctx:assert_not_nil(vim.api.nvim_get_hl(0, { name = 'IDENotifyError', link = false }).fg)
        end)
    end)

    -- ═══════════════════════════════════════
    -- Statusline Extension
    -- ═══════════════════════════════════════
    ctx:suite('Statusline Extension', function()
        ctx:test('extension is registered', function()
            ctx:assert_not_nil(IDE:extension('Statusline'))
        end)
        ctx:test('bars are wired to IDE singleton', function()
            ctx:assert_not_nil(IDE.statusbar)
            ctx:assert_not_nil(IDE.tabbar)
            ctx:assert_not_nil(IDE.winbar)
        end)
        ctx:test('statusbar renders non-empty', function()
            local s = IDE.statusbar:render()
            ctx:assert_type(s, 'string')
            ctx:assert_true(#s > 0)
        end)
        ctx:test('statusbar contains mode', function()
            local s = IDE.statusbar:render()
            ctx:assert_true(s:find('Ready') ~= nil or s:find('Editing') ~= nil or s:find('Command') ~= nil)
        end)
        ctx:test('tabbar renders non-empty', function()
            ctx:assert_true(#IDE.tabbar:render() > 0)
        end)
        ctx:test('mode highlights defined with bg', function()
            ctx:assert_not_nil(vim.api.nvim_get_hl(0, { name = 'IDEModeNormal', link = false }).bg)
            ctx:assert_not_nil(vim.api.nvim_get_hl(0, { name = 'IDEModeInsert', link = false }).bg)
            ctx:assert_not_nil(vim.api.nvim_get_hl(0, { name = 'IDEModeVisual', link = false }).bg)
        end)
        ctx:test('diff highlights defined', function()
            ctx:assert_not_nil(vim.api.nvim_get_hl(0, { name = 'IDEStatusDiffAdd', link = false }).fg)
            ctx:assert_not_nil(vim.api.nvim_get_hl(0, { name = 'IDEStatusDiffChange', link = false }).fg)
        end)
    end)

    -- ═══════════════════════════════════════
    -- ActionRegistry
    -- ═══════════════════════════════════════
    ctx:suite('ActionRegistry', function()
        ctx:test('IDE.actions exists', function()
            ctx:assert_not_nil(IDE.actions)
        end)
        ctx:test('has() returns boolean', function()
            ctx:assert_type(IDE.actions:has('view.ideStatus'), 'boolean')
        end)
        ctx:test('known actions exist', function()
            ctx:assert_true(IDE.actions:has('view.ideStatus'))
            ctx:assert_true(IDE.actions:has('view.lspStatus'))
        end)
    end)
end
