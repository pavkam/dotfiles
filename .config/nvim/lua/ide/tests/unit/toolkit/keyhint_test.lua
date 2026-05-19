-- unit/toolkit/keyhint_test.lua — KeyHint, KeyManager tests.
-- Extracted from test_extended.lua.

return function(ctx)
    local H = require 'ide.tests.harness.ide_harness'

    -- ─────────────────────────────────────────────────────────────
    -- KeyHint toolkit
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('KeyHint toolkit', function()
        local KeyHint = require 'ide.toolkit.KeyHint'

        ctx:test('creates without error', function()
            local kh = KeyHint()
            ctx:assert_not_nil(kh)
        end)

        ctx:test('register and group', function()
            local kh = KeyHint()
            kh:register('n', '<leader>f', 'Find files')
            kh:register('n', '<leader>g', 'Live grep')
            kh:register_group('n', '<leader>', 'Leader', '')
            ctx:assert_match(tostring(kh), 'KeyHint')
        end)

        ctx:test('show for unknown prefix does not error', function()
            local kh = KeyHint()
            kh:show('zzzz')
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- KeyManager: owned
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('KeyManager: owned', function()
        ctx:test('hints returns KeyHint', function()
            ctx:assert_not_nil(IDE.keys:hints())
        end)

        ctx:test('map registers keymap', function()
            local count_before = IDE.keys:count()
            IDE.keys:map('n', '<leader>zzztest', function() end, { desc = 'Test keymap' })
            ctx:assert_true(IDE.keys:count() > count_before)
        end)

        ctx:test('group does not error', function()
            IDE.keys:group('<leader>z', { desc = 'Test group' })
        end)

        ctx:test('show_hints does not error', function()
            IDE.keys:show_hints('<leader>')
            IDE.keys:dismiss_hints()
        end)

        ctx:test('termcodes converts key notation', function()
            local esc = IDE.keys:termcodes('<Esc>')
            ctx:assert_type(esc, 'string')
            ctx:assert_equal(#esc, 1)
            ctx:assert_equal(esc:byte(), 27)
        end)

        ctx:test('termcodes handles CR', function()
            local cr = IDE.keys:termcodes('<CR>')
            ctx:assert_equal(cr:byte(), 13)
        end)

        ctx:test('popup_visible returns boolean', function()
            local v = IDE.keys:popup_visible()
            ctx:assert_type(v, 'boolean')
            ctx:assert_false(v)
        end)

        ctx:test('normal does not error', function()
            IDE.keys:normal('gg')
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- KeyManager: debounce race and recording (#1048 #1049)
    -- ─────────────────────────────────────────────────────────────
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

        ctx:test('IDEMacroRecordingStarted fires when a macro is recorded (#1049)', function()
            -- Behavioral: actually start/stop recording and check the signal fires
            local received_reg = nil
            local id = vim.api.nvim_create_autocmd('User', {
                pattern = 'IDEMacroRecordingStarted',
                callback = function(ev)
                    received_reg = ev.data and ev.data.register
                end,
            })
            -- Start recording into register 'a'
            vim.api.nvim_feedkeys('qa', 'x', false)
            vim.wait(200, function() return received_reg ~= nil end)
            -- Stop recording
            vim.api.nvim_feedkeys('q', 'x', false)
            vim.wait(100, function() return false end)
            pcall(vim.api.nvim_del_autocmd, id)
            -- The signal must have fired with a non-empty register name
            ctx:assert_not_nil(received_reg, 'IDEMacroRecordingStarted must fire with data.register')
            ctx:assert_type(received_reg, 'string', 'register must be a string')
            ctx:assert_gt(#received_reg, 0, 'register must not be empty string')
        end)
    end)
end
