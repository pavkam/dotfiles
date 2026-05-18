-- Buffer keymaps extension: buffer management and diagnostic navigation.
-- Replaces scattered keymaps from init2.lua with a proper extension.

local Extension = require 'ide.Extension'
local Window = require 'ide.Window'
local Position = require 'ide.Position'
local DS = require 'ide.DiagnosticSet'

local BufferKeymaps = Class('BufferKeymaps', Extension)

function BufferKeymaps:init()
    Extension.init(self, 'BufferKeymaps')
end

function BufferKeymaps:on_register(ctx)
    -- Note: Most buffer management keymaps below use inline functions rather than
    -- registered actions. This is intentional for low-level editor operations that
    -- should not appear in the command palette (Alt-N buffer switching, undo/redo,
    -- diagnostic navigation). High-level operations (save, open, explorer) use
    -- action names for command palette discoverability.

    -- Switch to alternate buffer
    ctx:keymap('n', '<leader><leader>', function()
        local buf = IDE.buffers:current()
        if not buf:is_normal() then return end
        local alt = IDE.buffers:alternate()
        if alt then IDE.buffers:switch_to(alt) end
    end, { desc = 'Switch buffer' })

    -- Close current buffer — shows dialog if modified (#829)
    ctx:keymap('n', '<leader>c', function()
        IDE.buffers:current():confirm_delete()
    end, { desc = 'Close buffer' })

    -- Close other buffers
    ctx:keymap('n', '<leader>C', function()
        local current = IDE.buffers:current():id()
        for buf in IDE.buffers:iter() do
            if buf:id() ~= current then buf:close(true) end
        end
    end, { desc = 'Close other buffers' })

    -- Alt-N switches to buffer N
    for i = 1, 9 do
        ctx:keymap('n', '<M-' .. i .. '>', function()
            local bufs = IDE.buffers:listed()
            if bufs[i] then IDE.buffers:switch_to(bufs[i]) end
        end, { desc = 'Go to buffer ' .. i })
    end

    -- Save
    ctx:keymap('n', '<leader>w', '<cmd>w<cr>', { desc = 'Save buffer' })
    ctx:keymap('n', '<leader>W', '<cmd>wa<cr>', { desc = 'Save all buffers' })

    -- Buffer navigation
    ctx:keymap('n', '[b', '<cmd>bprevious<cr>', { desc = 'Previous buffer' })
    ctx:keymap('n', ']b', '<cmd>bnext<cr>', { desc = 'Next buffer' })

    -- Tab navigation
    ctx:keymap('n', ']t', '<cmd>tabnext<cr>', { desc = 'Next tab' })
    ctx:keymap('n', '[t', '<cmd>tabprevious<cr>', { desc = 'Previous tab' })

    -- Diagnostic navigation
    ctx:keymap('n', ']m', function() IDE.buffers:current():diagnostics():next() end, { desc = 'Next Diagnostic' })
    ctx:keymap('n', '[m', function() IDE.buffers:current():diagnostics():prev() end, { desc = 'Previous Diagnostic' })
    ctx:keymap('n', ']e', function() IDE.buffers:current():diagnostics():next(DS.ERROR) end, { desc = 'Next Error' })
    ctx:keymap('n', '[e', function() IDE.buffers:current():diagnostics():prev(DS.ERROR) end, { desc = 'Previous Error' })
    ctx:keymap('n', ']w', function() IDE.buffers:current():diagnostics():next(DS.WARN) end, { desc = 'Next Warning' })
    ctx:keymap('n', '[w', function() IDE.buffers:current():diagnostics():prev(DS.WARN) end, { desc = 'Previous Warning' })

    -- Options toggle
    ctx:keymap('n', '<leader>u', function()
        IDE.config:manage()
    end, { desc = 'Manage options' })

    -- File navigation shortcuts
    ctx:keymap('n', '<C-e>', 'file.explorer', { desc = 'File Explorer' })
    ctx:keymap('n', '<leader>e', 'file.explorer', { desc = 'File Explorer' })
    ctx:keymap('n', '<C-p>', 'file.open', { desc = 'Open file' })
    ctx:keymap('n', '<C-b>', 'view.buffers', { desc = 'Buffer picker' })

    -- Standard IDE shortcuts (action names enable command palette discovery)
    ctx:keymap('n', '<C-s>', 'file.save', { desc = 'Save file' })
    ctx:keymap('i', '<C-s>', function()
        Window.current():exit_insert()
        IDE.actions:execute('file.save')
    end, { desc = 'Save file' })

    ctx:keymap('n', '<C-S-s>', 'file.saveAs', { desc = 'Save As' })
    ctx:keymap('i', '<C-S-s>', function()
        Window.current():exit_insert()
        IDE.actions:execute('file.saveAs')
    end, { desc = 'Save As' })

    ctx:keymap('n', '<C-f>', 'file.grep', { desc = 'Find in files' })

    ctx:keymap('n', '<C-z>', function()
        local buf = IDE.buffers:current()
        if buf:is_normal() then buf:undo() end
    end, { desc = 'Undo' })

    ctx:keymap('n', '<C-y>', function()
        local buf = IDE.buffers:current()
        if buf:is_normal() then buf:redo() end
    end, { desc = 'Redo' })

    ctx:keymap('n', '<C-w>', 'editor.close', { desc = 'Close buffer' })

    -- Ctrl+N: new file (standard IDE shortcut)
    ctx:keymap('n', '<C-n>', 'file.new', { desc = 'New file' })

    -- Ctrl+Tab / Ctrl+Shift+Tab: buffer cycling (standard IDE form)
    ctx:action('buffer.next', 'Next buffer', function()
        Buffer.cycle_next()
    end)
    ctx:action('buffer.prev', 'Previous buffer', function()
        Buffer.cycle_prev()
    end)
    ctx:keymap('n', '<C-Tab>', 'buffer.next', { desc = 'Next buffer' })
    ctx:keymap('n', '<C-S-Tab>', 'buffer.prev', { desc = 'Previous buffer' })

    -- Navigation history (like VS Code Alt+Left/Right)
    ctx:keymap('n', '<M-Left>', '<C-o>', { desc = 'Go back' })
    ctx:keymap('n', '<M-Right>', '<C-i>', { desc = 'Go forward' })

    ctx:keymap('n', '<C-g>', function()
        local buf = IDE.buffers:current()
        if not buf or not buf:is_normal() then return end
        local total = buf:line_count()
        local current = Window.current():cursor().row

        IDE.ui:input('Go to line (1-' .. total .. '): ', function(input)
            if not input or input == '' then return end
            local line = tonumber(input)
            if line and line >= 1 and line <= total then
                local win = Window.current()
                win:set_cursor(Position(line, 1))
                win:center_cursor()
            end
        end, { default = tostring(current) })
    end, { desc = 'Go to line' })
end

return BufferKeymaps
