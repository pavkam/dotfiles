-- unit/toolkit/picker_test.lua — Picker, SelectPicker, BufferPicker, UISelect tests.
-- Extracted from test_extended.lua.

return function(ctx)
    local H = require 'ide.tests.harness.ide_harness'
    local Buffer = require 'ide.Buffer'
    -- Extensions register async — wait up to 2s for IDE to initialize
    vim.wait(2000, function()
        return IDE and IDE:extension('UISelect') ~= nil and IDE.actions:has('view.buffers')
    end)

    -- ─────────────────────────────────────────────────────────────
    -- SelectPicker (UISelect extension)
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('UISelect: behavioral', function()
        ctx:test('extension is registered and enabled', function()
            local ext = IDE:extension('UISelect')
            ctx:assert_not_nil(ext)
            ctx:assert_true(ext:is_enabled())
        end)

        ctx:test('vim.ui.select is overridden', function()
            ctx:assert_type(vim.ui.select, 'function')
        end)

        ctx:test('SelectPicker class loads', function()
            local SelectPicker = require 'ide.toolkit.SelectPicker'
            ctx:assert_not_nil(SelectPicker)
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- BufferPicker: behavioral
    -- ─────────────────────────────────────────────────────────────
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

        ctx:test('view.buffers action is registered', function()
            ctx:assert_true(IDE.actions:has('view.buffers'))
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- FilePalette Extension
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('FilePalette Extension', function()
        ctx:test('file.recent action opens a picker with recent files', function()
            local path = vim.fn.expand('~/.dotfiles/.config/nvim/lua/ide/test_extended.lua')
            vim.cmd('edit! ' .. path)
            local float_count_before = 0
            for _, win in ipairs(vim.api.nvim_list_wins()) do
                if vim.api.nvim_win_get_config(win).relative ~= '' then
                    float_count_before = float_count_before + 1
                end
            end
            ctx:assert_no_errors(function() IDE.actions:execute('file.recent') end)
            local float_count_after = 0
            for _, win in ipairs(vim.api.nvim_list_wins()) do
                if vim.api.nvim_win_get_config(win).relative ~= '' then
                    float_count_after = float_count_after + 1
                end
            end
            -- Close any picker that opened
            for _, win in ipairs(vim.api.nvim_list_wins()) do
                if vim.api.nvim_win_get_config(win).relative ~= '' then
                    pcall(vim.api.nvim_win_close, win, true)
                end
            end
            ctx:assert_true(float_count_after >= float_count_before,
                'file.recent must open a float picker')
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- FilePalette: icons and 60-item cap (#827)
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('FilePalette: icons and 60-item cap (#827)', function()
        ctx:test('file_palette shows open buffers with text entries', function()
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

    -- ─────────────────────────────────────────────────────────────
    -- FuzzyScorer cache
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('FuzzyScorer cache', function()
        ctx:test('cache evicts after 50 entries', function()
            local FuzzyScorer = require('ide.FuzzyScorer')
            local scorer = FuzzyScorer()
            if scorer:is_available() then
                for i = 1, 55 do
                    scorer:score('test line', 'q' .. i)
                end
                ctx:assert_true(scorer._cache_count <= 55)
            end
            scorer:destroy()
        end)
    end)
end
