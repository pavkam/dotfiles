-- MainMenu Extension: Turbo Pascal-style menu bar for the IDE.
-- Populates context-sensitive menus (File, Edit, View, Build, Debug, Git, Help)
-- and takes control of vim.o.tabline from the Statusline extension.

local Extension = require 'ide.Extension'
local Buffer = require 'ide.Buffer'
local Window = require 'ide.Window'
local MenuItem = require 'ide.toolkit.MenuItem'
local MenuBar = require 'ide.toolkit.MenuBar'
local Timer = require 'ide.Timer'
local Dialog = require 'ide.toolkit.Dialog'
local Button = require 'ide.toolkit.Button'
local Dispatch = require 'ide.Dispatch'

local MainMenu = Class('MainMenu', Extension)

function MainMenu:init()
    Extension.init(self, 'MainMenu')
    self._menu_bar = nil ---@type MenuBar|nil
    self._ctx_buf = nil  ---@type Buffer|nil -- last focused normal buffer for menu enabled checks
end

-- ── Helpers ──────────────────────────────────────────────────────

-- Menu `enabled` functions are evaluated while a float dropdown may be the current window.
-- Buffer.current() in that context returns the float's scratch buffer, not the user's file (#1061).
-- _ctx_buf is updated in on_register via BufEnter and always points to the last normal buffer.
local _ctx_buf_ref = { buf = nil }

--- The context buffer for menu enabled checks: last known normal buffer.
local function ctx_buf()
    local b = _ctx_buf_ref.buf
    if b and b:is_valid() and b:is_normal() then return b end
    -- Fallback: Buffer.current() works when no float is open
    local cur = Buffer.current()
    if cur:is_valid() and cur:is_normal() then return cur end
    return nil
end

--- Check if the current buffer is a normal file buffer (not scratch, not special).
local function has_normal_buf()
    local buf = ctx_buf()
    return buf ~= nil and buf:is_valid() and buf:is_normal()
end

--- Check if the current buffer has a file path on disk.
local function has_file()
    local buf = ctx_buf()
    return buf ~= nil and buf:is_valid() and buf:is_normal() and buf:path() ~= nil
end

--- Check if any LSP client is attached to the current buffer.
local function has_lsp()
    local buf = ctx_buf()
    if not buf or not buf:is_valid() or not buf:is_normal() then return false end
    local clients = buf:lsp():clients()
    return #clients > 0
end


--- Execute an IDE command if it exists.
local function ide_cmd(name)
    return function()
        local ok, err = pcall(function() IDE.commands:execute(name) end)
        if not ok then
            IDE.ui:error('Command failed: ' .. tostring(err))
        end
    end
end

--- Run an LSP IDE action if LSP is available (guarded) (#862).
--- Routes through ActionRegistry instead of raw vim.lsp.buf[].
local function lsp_action(action_name)
    return function()
        if has_lsp() then
            IDE.actions:execute(action_name)
        end
    end
end

-- ── Highlights ───────────────────────────────────────────────────

function MainMenu:_define_highlights(ctx)
    -- Menu bar (the top strip)
    ctx:highlight('IDEMenuBar', { bg = '#1e2030', fg = '#565f89' })
    -- Normal menu name in the bar
    ctx:highlight('IDEMenuNormal', { bg = '#1e2030', fg = '#a9b1d6' })
    -- Hovered/active menu name in the bar
    ctx:highlight('IDEMenuActive', { bg = '#3b4261', fg = '#c0caf5', bold = true })
    -- Hotkey underline letter
    ctx:highlight('IDEMenuHotkey', { bg = '#1e2030', fg = '#e0af68', bold = true })
    -- Hovered menu name
    ctx:highlight('IDEMenuHover', { bg = '#292e42', fg = '#c0caf5' })
    -- Dropdown window background
    ctx:highlight('IDEMenuDropdownNormal', { bg = '#1e2030', fg = '#a9b1d6' })
    -- Dropdown border
    ctx:highlight('IDEMenuDropdownBorder', { bg = '#1e2030', fg = '#3b4261' })
    -- Normal dropdown item
    ctx:highlight('IDEMenuItemNormal', { bg = '#1e2030', fg = '#c0caf5' })
    -- Selected/highlighted dropdown item
    ctx:highlight('IDEMenuItemSelected', { bg = '#3b4261', fg = '#c0caf5', bold = true })
    -- Disabled/grayed out item
    ctx:highlight('IDEMenuItemDisabled', { bg = '#1e2030', fg = '#3b4261', italic = true })
    -- Right-aligned shortcut text
    ctx:highlight('IDEMenuShortcut', { bg = '#1e2030', fg = '#565f89' })
    -- Separator line
    ctx:highlight('IDEMenuSeparator', { bg = '#1e2030', fg = '#292e42' })
    -- Icon in menu items
    ctx:highlight('IDEMenuIcon', { bg = '#1e2030', fg = '#7aa2f7' })
    -- Buffer tab highlights in the menu bar
    ctx:highlight('IDEMenuTabActive', { bg = '#3b4261', fg = '#c0caf5', bold = true })
    ctx:highlight('IDEMenuTabInactive', { bg = '#1e2030', fg = '#565f89' })
end

-- ── Menu population ──────────────────────────────────────────────

function MainMenu:_build_file_menu()
    local bar = self._menu_bar
    bar:add_item('File', MenuItem({
        text = 'New', icon = '4',
        action = function() IDE.actions:execute('file.new') end,
    }))
    bar:add_item('File', MenuItem({
        text = 'Open...', icon = '󰝰', shortcut = 'Ctrl+P',
        action = function() IDE.actions:execute('file.open') end,
    }))
    bar:add_item('File', MenuItem({
        text = 'Recent...', icon = '󰋚',
        action = function() IDE.actions:execute('file.recent') end,
    }))
    bar:add_separator('File')
    bar:add_item('File', MenuItem({
        text = 'Save', icon = '󰆓', shortcut = 'Ctrl+S',
        action = function() IDE.actions:execute('file.save') end,
        enabled = has_normal_buf,
    }))
    bar:add_item('File', MenuItem({
        text = 'Save All', icon = '󰆔',
        action = function() IDE.actions:execute('editor.saveAll') end,
    }))
    bar:add_item('File', MenuItem({
        text = 'Save As...', icon = '󰆔', shortcut = 'Ctrl+Shift+S',
        action = function() IDE.actions:execute('file.saveAs') end,
        enabled = has_normal_buf,
    }))
    bar:add_separator('File')
    bar:add_item('File', MenuItem({
        text = 'Rename...', icon = '󰑕',
        action = function() IDE.actions:execute('file.rename') end,
        enabled = has_file,
    }))
    bar:add_item('File', MenuItem({
        text = 'Delete', icon = '󰗨',
        action = function() IDE.actions:execute('file.delete') end,
        enabled = has_file,
    }))
    bar:add_item('File', MenuItem({
        text = 'Copy Path', icon = '󰅍',
        action = function() IDE.actions:execute('file.copyPath') end,
        enabled = has_file,
    }))
    bar:add_separator('File')
    bar:add_item('File', MenuItem({
        text = 'Preferences...', icon = '',
        action = function() IDE.actions:execute('view.options') end,
    }))
    bar:add_item('File', MenuItem({
        text = 'Exit', icon = '󰈆', shortcut = 'Alt+X',
        action = function() IDE.actions:execute('app.quit') end,
    }))
end

function MainMenu:_build_edit_menu()
    local bar = self._menu_bar
    bar:add_item('Edit', MenuItem({
        text = 'Undo', icon = '󰕌', shortcut = 'Ctrl+Z',
        -- Use ctx_buf() not Buffer.current() — float dropdown makes current the scratch buf (#1122)
        action = function() local b = ctx_buf(); if b then b:undo() end end,
        enabled = has_normal_buf,
    }))
    bar:add_item('Edit', MenuItem({
        text = 'Redo', icon = '󰑎', shortcut = 'Ctrl+Y',
        action = function() local b = ctx_buf(); if b then b:redo() end end,
        enabled = has_normal_buf,
    }))
    bar:add_separator('Edit')
    bar:add_item('Edit', MenuItem({
        text = 'Select All', icon = '󰒆', shortcut = 'Ctrl+A',
        action = function() IDE.actions:execute('editor.selectAll') end,
        enabled = has_normal_buf,
    }))
    bar:add_item('Edit', MenuItem({
        text = 'Comment Line', icon = '󰅺', shortcut = 'Ctrl+/',
        action = function() IDE.actions:execute('editor.comment') end,
        enabled = has_normal_buf,
    }))
    bar:add_item('Edit', MenuItem({
        text = 'Move Line Up', icon = '󰜸', shortcut = 'Alt+K',
        action = function() IDE.actions:execute('editor.moveLineUp') end,
        enabled = has_normal_buf,
    }))
    bar:add_item('Edit', MenuItem({
        text = 'Move Line Down', icon = '󰜯', shortcut = 'Alt+J',
        action = function() IDE.actions:execute('editor.moveLineDown') end,
        enabled = has_normal_buf,
    }))
    bar:add_item('Edit', MenuItem({
        text = 'Duplicate Line', icon = '󰆑',
        action = function() IDE.actions:execute('editor.duplicateLine') end,
        enabled = has_normal_buf,
    }))
    bar:add_separator('Edit')
    bar:add_item('Edit', MenuItem({
        text = 'Find and Replace...', icon = '', shortcut = 'Ctrl+H',
        action = function() IDE.actions:execute('editor.findReplace') end,
    }))
    bar:add_item('Edit', MenuItem({
        text = 'Find in Files', icon = '󰱼', shortcut = 'Ctrl+F',
        action = function() IDE.actions:execute('file.grep') end,
    }))

    bar:add_separator('Edit')
    bar:add_item('Edit', MenuItem({
        text = 'Format', icon = '󰉶', shortcut = '=',
        action = function() IDE.actions:execute('editor.format') end,
        enabled = has_normal_buf,
    }))
    bar:add_item('Edit', MenuItem({
        text = 'Rename Symbol...', icon = '󰑕', shortcut = 'F2',
        action = lsp_action('lsp.rename'),
        enabled = has_lsp,
    }))
    bar:add_item('Edit', MenuItem({
        text = 'Quick Fix...', icon = '󰌵', shortcut = 'Alt+Enter',
        action = lsp_action('lsp.codeAction'),
        enabled = has_lsp,
    }))
    bar:add_separator('Edit')
    bar:add_item('Edit', MenuItem({
        text = 'Toggle Spell Check', icon = '󰓆',
        action = function() IDE.config:toggle('spell_checking') end,
    }))
    bar:add_item('Edit', MenuItem({
        text = 'Toggle Word Wrap', icon = '󰖶',
        action = function()
            local w = Window.current()
            w:set_option('wrap', not w:option('wrap'))
        end,
    }))
end

function MainMenu:_build_view_menu()
    local bar = self._menu_bar
    bar:add_item('View', MenuItem({
        text = 'File Explorer', icon = '󰙅', shortcut = 'Ctrl+E',
        action = function() IDE.actions:execute('file.explorer') end,
    }))
    bar:add_item('View', MenuItem({
        text = 'Go to File...', icon = '', shortcut = 'Ctrl+P',
        action = function() IDE.actions:execute('file.open') end,
    }))
    bar:add_item('View', MenuItem({
        text = 'Search in Files...', icon = '󰱼', shortcut = 'Ctrl+F',
        action = function() IDE.actions:execute('file.grep') end,
    }))
    bar:add_separator('View')
    bar:add_item('View', MenuItem({
        text = 'Problems', icon = '',
        action = function() IDE.commands:execute('IDEDiagnostics') end,
    }))
    bar:add_item('View', MenuItem({
        text = 'Output', icon = '',
        action = function() IDE.actions:execute('view.quickfix') end,
    }))
    bar:add_item('View', MenuItem({
        text = 'Open Buffers...', icon = '󰈙', shortcut = 'Ctrl+B',
        action = function() IDE.actions:execute('view.buffers') end,
    }))
    bar:add_item('View', MenuItem({
        text = 'Document Outline', icon = '󰙅', shortcut = 'Leader+O',
        action = function() IDE.actions:execute('view.outline') end,
        enabled = function() return Buffer.current():is_normal() end,
    }))
    bar:add_separator('View')
    bar:add_item('View', MenuItem({
        text = 'Toggle Line Numbers', icon = '󰼭',
        action = function()
            local w = Window.current()
            local num = not w:option('number')
            w:set_option('number', num)
            w:set_option('relativenumber', num)
        end,
    }))
    bar:add_item('View', MenuItem({
        text = 'Toggle Whitespace', icon = '󱁐',
        action = function()
            local w = Window.current()
            w:set_option('list', not w:option('list'))
        end,
    }))
    bar:add_separator('View')
    bar:add_item('View', MenuItem({
        text = 'Notifications', icon = '󰂞',
        action = ide_cmd('IDEDismissNotifications'),
    }))
    bar:add_item('View', MenuItem({
        text = 'Symbols...', icon = '',
        action = function()
            pcall(function() IDE.ui.finder:symbols() end)
        end,
        enabled = has_lsp,
    }))
    bar:add_item('View', MenuItem({
        text = 'References...', icon = '',
        action = lsp_action('lsp.references'),
        enabled = has_lsp,
    }))
    bar:add_item('View', MenuItem({
        text = 'Go to Definition', icon = '', shortcut = 'gd',
        action = lsp_action('lsp.definition'),
        enabled = has_lsp,
    }))
    bar:add_item('View', MenuItem({
        text = 'Go to Implementation', icon = '', shortcut = 'gI',
        action = lsp_action('lsp.implementation'),
        enabled = has_lsp,
    }))
    bar:add_item('View', MenuItem({
        text = 'Go to Declaration', icon = '', shortcut = 'gD',
        action = lsp_action('lsp.declaration'),
        enabled = has_lsp,
    }))
    bar:add_separator('View')
    bar:add_item('View', MenuItem({
        text = 'Options...', icon = '',
        action = function() IDE.config:manage() end,
    }))
end

function MainMenu:_build_build_menu()
    local bar = self._menu_bar
    bar:clear_menu('Build')

    local proj = IDE:project()
    local ptype = proj and proj:type() or nil

    if ptype == 'go' then
        bar:add_item('Build', MenuItem({
            text = 'Run', icon = '',
            action = function() IDE.shell:floating('go run .') end,
        }))
        bar:add_item('Build', MenuItem({
            text = 'Test', icon = '󰙨',
            action = function() IDE.shell:floating('go test ./...') end,
        }))
        bar:add_item('Build', MenuItem({
            text = 'Build', icon = '',
            action = function() IDE.shell:floating('go build ./...') end,
        }))
        bar:add_item('Build', MenuItem({
            text = 'Go Vet', icon = '󰗀',
            action = function() IDE.shell:floating('go vet ./...') end,
        }))
    elseif ptype == 'typescript' or ptype == 'javascript' then
        bar:add_item('Build', MenuItem({
            text = 'npm run dev', icon = '',
            action = function() IDE.shell:floating('npm run dev') end,
        }))
        bar:add_item('Build', MenuItem({
            text = 'npm test', icon = '󰙨',
            action = function() IDE.shell:floating('npm test') end,
        }))
        bar:add_item('Build', MenuItem({
            text = 'npm run build', icon = '',
            action = function() IDE.shell:floating('npm run build') end,
        }))
        bar:add_item('Build', MenuItem({
            text = 'npm run lint', icon = '',
            action = function() IDE.shell:floating('npm run lint') end,
        }))
    elseif ptype == 'python' then
        bar:add_item('Build', MenuItem({
            text = 'Run File', icon = '',
            action = function()
                local buf = Buffer.current()
                if buf:is_valid() and buf:path() then
                    IDE.shell:floating('python3 ' .. buf:path())
                end
            end,
            enabled = has_file,
        }))
        bar:add_item('Build', MenuItem({
            text = 'pytest', icon = '󰙨',
            action = function() IDE.shell:floating('pytest') end,
        }))
        bar:add_item('Build', MenuItem({
            text = 'mypy', icon = '󰗀',
            action = function() IDE.shell:floating('mypy .') end,
        }))
    elseif ptype == 'rust' then
        bar:add_item('Build', MenuItem({
            text = 'Cargo Run', icon = '',
            action = function() IDE.shell:floating('cargo run') end,
        }))
        bar:add_item('Build', MenuItem({
            text = 'Cargo Test', icon = '󰙨',
            action = function() IDE.shell:floating('cargo test') end,
        }))
        bar:add_item('Build', MenuItem({
            text = 'Cargo Build', icon = '',
            action = function() IDE.shell:floating('cargo build') end,
        }))
        bar:add_item('Build', MenuItem({
            text = 'Cargo Check', icon = '󰗀',
            action = function() IDE.shell:floating('cargo check') end,
        }))
    elseif ptype == 'lua' then
        bar:add_item('Build', MenuItem({
            text = 'Run Tests', icon = '󰙨', shortcut = ':IDETest',
            action = ide_cmd('IDETest'),
        }))
        bar:add_item('Build', MenuItem({
            text = 'Health Check', icon = '󰓙',
            action = function() IDE:healthcheck() end,
        }))
    else
        bar:add_item('Build', MenuItem({
            text = 'No build system detected', icon = '󰋗',
            enabled = function() return false end,
        }))
    end

end

function MainMenu:_build_test_menu()
    local bar = self._menu_bar
    bar:clear_menu('Test')

    bar:add_item('Test', MenuItem({
        text = 'Run Nearest Test', icon = '󰙨',
        action = function()
            pcall(function() require('neotest').run.run() end)
        end,
        enabled = function()
            local ok = pcall(require, 'neotest')
            return ok and has_normal_buf()
        end,
    }))
    bar:add_item('Test', MenuItem({
        text = 'Run Current File Tests', icon = '󰙨',
        action = function()
            pcall(function() require('neotest').run.run(Buffer.current():path()) end)
        end,
        enabled = function()
            local ok = pcall(require, 'neotest')
            return ok and has_file()
        end,
    }))
    bar:add_item('Test', MenuItem({
        text = 'Run All Project Tests', icon = '󰙨',
        action = function()
            pcall(function() require('neotest').run.run(IDE.fs:cwd()) end)
        end,
        enabled = function()
            local ok = pcall(require, 'neotest')
            return ok
        end,
    }))
    bar:add_separator('Test')
    bar:add_item('Test', MenuItem({
        text = 'Run IDE Test Suite', icon = '󰙨', shortcut = ':IDETest',
        action = ide_cmd('IDETest'),
    }))
end

function MainMenu:_build_debug_menu()
    local bar = self._menu_bar
    local function dap_fn(method)
        return function()
            local ok, dap = pcall(require, 'dap')
            if ok then dap[method]() end
        end
    end
    local function has_dap()
        local ok = pcall(require, 'dap')
        return ok
    end

    bar:add_item('Debug', MenuItem({
        text = 'Start / Continue', icon = '', shortcut = 'F5',
        action = dap_fn('continue'), enabled = has_dap,
    }))
    bar:add_item('Debug', MenuItem({
        text = 'Stop', icon = '', shortcut = 'Shift+F5',
        action = dap_fn('terminate'), enabled = has_dap,
    }))
    bar:add_item('Debug', MenuItem({
        text = 'Restart', icon = '󰜉',
        action = dap_fn('restart'), enabled = has_dap,
    }))
    bar:add_separator('Debug')
    bar:add_item('Debug', MenuItem({
        text = 'Toggle Breakpoint', icon = '', shortcut = 'F9',
        action = dap_fn('toggle_breakpoint'), enabled = has_dap,
    }))
    bar:add_item('Debug', MenuItem({
        text = 'Step Over', icon = '󰆹', shortcut = 'F10',
        action = dap_fn('step_over'), enabled = has_dap,
    }))
    bar:add_item('Debug', MenuItem({
        text = 'Step Into', icon = '󰆸', shortcut = 'F11',
        action = dap_fn('step_into'), enabled = has_dap,
    }))
    bar:add_item('Debug', MenuItem({
        text = 'Step Out', icon = '󰆺', shortcut = 'Shift+F11',
        action = dap_fn('step_out'), enabled = has_dap,
    }))
    bar:add_separator('Debug')
    bar:add_item('Debug', MenuItem({
        text = 'Toggle DAP UI', icon = '󰃤',
        action = function()
            pcall(function() require('dapui').toggle() end)
        end,
        enabled = function()
            local ok = pcall(require, 'dapui')
            return ok
        end,
    }))
end

function MainMenu:_build_git_menu()
    local bar = self._menu_bar
    bar:add_item('Git', MenuItem({
        text = 'Lazygit', icon = '', shortcut = 'Ctrl+G',
        action = function()
            pcall(function() IDE.commands:execute('Lazygit') end)
        end,
        enabled = function() return IDE.shell:has('lazygit') and IDE.git:is_repo() end,
    }))
    bar:add_separator('Git')
    bar:add_item('Git', MenuItem({
        text = 'Status', icon = '',
        action = ide_cmd('IDEGit'),
        enabled = function() return IDE.git:is_repo() end,
    }))
    bar:add_item('Git', MenuItem({
        text = 'Branches', icon = '',
        action = function()
            pcall(function() IDE.ui.finder:git_branches() end)
        end,
        enabled = function() return IDE.git:is_repo() end,
    }))
    bar:add_item('Git', MenuItem({
        text = 'Commits', icon = '',
        action = function()
            pcall(function() IDE.ui.finder:git_commits() end)
        end,
        enabled = function() return IDE.git:is_repo() end,
    }))
    bar:add_separator('Git')
    bar:add_item('Git', MenuItem({
        text = 'Stage Hunk', icon = '',
        action = function()
            IDE.git:stage_hunk()
        end,
        enabled = function() return has_file() and IDE.git:is_repo() end,
    }))
    bar:add_item('Git', MenuItem({
        text = 'Reset Hunk', icon = '󰜺',
        action = function()
            IDE.git:reset_hunk()
        end,
        enabled = function() return has_file() and IDE.git:is_repo() end,
    }))
    bar:add_item('Git', MenuItem({
        text = 'Blame Line', icon = '',
        action = function()
            IDE.git:blame_line()
        end,
        enabled = function() return has_file() and IDE.git:is_repo() end,
    }))
    bar:add_separator('Git')
    bar:add_item('Git', MenuItem({
        text = 'Diff File', icon = '',
        action = function()
            pcall(function() IDE.git:diff_this() end)
        end,
        enabled = function() return has_file() and IDE.git:is_repo() end,
    }))
    bar:add_item('Git', MenuItem({
        text = 'Next Hunk', icon = '󰮱', shortcut = ']c',
        action = function()
            IDE.git:next_hunk()
        end,
        enabled = function() return has_file() and IDE.git:is_repo() end,
    }))
    bar:add_item('Git', MenuItem({
        text = 'Previous Hunk', icon = '󰮳', shortcut = '[c',
        action = function()
            IDE.git:prev_hunk()
        end,
        enabled = function() return has_file() and IDE.git:is_repo() end,
    }))
end

function MainMenu:_build_window_menu()
    local bar = self._menu_bar
    bar:clear_menu('Window')

    bar:add_item('Window', MenuItem({
        text = 'Next Window', icon = '󰖲', shortcut = 'F6',
        action = function() IDE.actions:execute('window.cycle') end,
        enabled = function() return IDE.windows:count() > 1 end,
    }))
    bar:add_item('Window', MenuItem({
        text = 'Previous Window', icon = '󰖳', shortcut = 'Shift+F6',
        action = function() IDE.actions:execute('window.cycleReverse') end,
        enabled = function() return IDE.windows:count() > 1 end,
    }))
    bar:add_separator('Window')
    bar:add_item('Window', MenuItem({
        text = 'Split Horizontal', icon = '󰇙', shortcut = 'Ctrl+W S',
        action = function() IDE.actions:execute('window.splitH') end,
    }))
    bar:add_item('Window', MenuItem({
        text = 'Split Vertical', icon = '󰇚', shortcut = 'Ctrl+W V',
        action = function() IDE.actions:execute('window.splitV') end,
    }))
    bar:add_separator('Window')
    bar:add_item('Window', MenuItem({
        text = 'Maximize', icon = '󰖯',
        action = function() IDE.actions:execute('window.maximize') end,
        enabled = function() return IDE.windows:count() > 1 end,
    }))
    bar:add_item('Window', MenuItem({
        text = 'Equal Size', icon = '󰇴',
        action = function() IDE.actions:execute('window.equalize') end,
        enabled = function() return IDE.windows:count() > 1 end,
    }))
    bar:add_item('Window', MenuItem({
        text = 'Close Pane', icon = '󰅖', shortcut = 'Ctrl+W Q',
        action = function() IDE.actions:execute('window.splitClose') end,
    }))
    bar:add_item('Window', MenuItem({
        text = 'Close All Others', icon = '󰅗',
        action = function() IDE.actions:execute('window.closeOthers') end,
        enabled = function() return IDE.windows:count() > 1 end,
    }))

    -- Numbered buffer list
    local bufs = IDE.buffers:listed()
    if #bufs > 0 then
        bar:add_separator('Window')
        local cur = Buffer.current()
        local cur_id = cur:is_valid() and cur:id() or -1
        for i, buf in ipairs(bufs) do
            if buf:is_valid() and i <= 9 then
                local name = buf:name() or '[No Name]'
                local check = buf:id() == cur_id and '●' or ' '
                bar:add_item('Window', MenuItem({
                    text = string.format('%s %d  %s', check, i, name),
                    icon = '',
                    action = (function(b)
                        return function()
                            Window.current():set_buffer(b)
                        end
                    end)(buf),
                }))
            end
        end
    end
end

function MainMenu:_build_help_menu()
    local bar = self._menu_bar
    bar:add_item('Help', MenuItem({
        text = 'Command Palette...', icon = '󰘳', shortcut = 'Ctrl+Shift+P',
        action = function() IDE.actions:execute('app.commandPalette') end,
    }))
    bar:add_item('Help', MenuItem({
        text = 'Keymaps', icon = '󰌌',
        action = function()
            pcall(function() IDE.ui.finder:keymaps() end)
        end,
    }))
    bar:add_item('Help', MenuItem({
        text = 'IDE Status', icon = '󰋼',
        action = ide_cmd('IDEStatus'),
    }))
    bar:add_item('Help', MenuItem({
        text = 'LSP Info', icon = '',
        action = ide_cmd('IDELsp'),
    }))
    bar:add_item('Help', MenuItem({
        text = 'Extensions', icon = '',
        action = ide_cmd('IDEExtensions'),
    }))
    bar:add_separator('Help')
    bar:add_item('Help', MenuItem({
        text = 'Startup Profile', icon = '󰔛',
        action = function() IDE.actions:execute('view.profile') end,
    }))
    bar:add_item('Help', MenuItem({
        text = 'Health Check', icon = '󰓙',
        action = function() IDE:healthcheck() end,
    }))
    bar:add_item('Help', MenuItem({
        text = 'Neovim Help', icon = '󰋖',
        action = function() IDE:help() end,
    }))
    bar:add_item('Help', MenuItem({
        text = 'About IDE', icon = '󰋼',
        action = function()
            local ext_count = #IDE:extensions()
            local lsp_count = #IDE.lsp:active()
            local plugin_count = #(require('lazy').plugins())
            local ver = vim.version()
            local ver_str = ver.major .. '.' .. ver.minor .. '.' .. ver.patch

            local dlg = Dialog({
                title = ' About ',
                width = 44,
                height = 14,
                shadow = true,
            })

            -- Logo line
            local logo = {
                '   ╔╦╗╦ ╦╦═╗╔╗ ╔═╗╦  ╦╦╔╦╗',
                '    ║ ║ ║╠╦╝╠╩╗║ ║╚╗╔╝║║║║',
                '    ╩ ╚═╝╩╚═╚═╝╚═╝ ╚╝ ╩╩ ╩',
            }
            for i, line in ipairs(logo) do
                dlg:add_widget({
                    render = function()
                        return line, { { group = 'IDEDesktopLogo', col_start = 0, col_end = #line } }
                    end,
                    focusable = function() return false end,
                }, i, 1)
            end

            -- Info lines
            local info_lines = {
                { 5, '       Built on Neovim ' .. ver_str },
                { 7, string.format('   %d extensions │ %d LSP servers', ext_count, lsp_count) },
                { 8, string.format('   %d plugins    │ %d tests', plugin_count, (function()
                    -- Use IDE.fs instead of raw vim.fn.stdpath/readfile (#1153)
                    local cfg = IDE.fs:config_dir()
                    local n = 0
                    for _, f in ipairs({ '/lua/ide/test.lua', '/lua/ide/test_extended.lua' }) do
                        local path = IDE.fs:join(cfg, f)
                        local ok, content = pcall(IDE.fs.read, IDE.fs, path)
                        if ok and content then
                            for line in content:gmatch('[^\n]+') do
                                if line:find('test%(') then n = n + 1 end
                            end
                        end
                    end
                    return n
                end)()) },
                { 10, '     github.com/pavkam/dotfiles' },
            }
            for _, info in ipairs(info_lines) do
                local r, text = info[1], info[2]
                local hl = r == 10 and 'IDEDesktopHint' or 'IDEDesktopFile'
                dlg:add_widget({
                    render = function()
                        return text, { { group = hl, col_start = 0, col_end = #text } }
                    end,
                    focusable = function() return false end,
                }, r, 1)
            end

            -- OK button centered
            dlg:add_widget(Button({
                label = '&OK',
                style = 'primary',
                action = function() dlg:close() end,
            }), 12, 18)

            dlg:show()
        end,
    }))
end

-- ── Registration ─────────────────────────────────────────────────

function MainMenu:on_register(ctx)
    self:_define_highlights(ctx)

    -- Create the menu bar
    self._menu_bar = MenuBar()
    IDE.menu_bar = self._menu_bar
    self._menu_bar:enable_mouse()

    -- Register top-level menus in order
    self._menu_bar:add_menu('&File')
    self._menu_bar:add_menu('&Edit')
    self._menu_bar:add_menu('&View')
    self._menu_bar:add_menu('&Build')
    self._menu_bar:add_menu('&Test')
    self._menu_bar:add_menu('&Debug')
    self._menu_bar:add_menu('&Git')
    self._menu_bar:add_menu('&Window')
    self._menu_bar:add_menu('&Help')

    -- Populate static menus
    self:_build_file_menu()
    self:_build_edit_menu()
    self:_build_view_menu()
    self:_build_build_menu()
    self:_build_test_menu()
    self:_build_debug_menu()
    self:_build_git_menu()
    self:_build_window_menu()
    self:_build_help_menu()

    -- Take over tabline from the statusline extension
    Dispatch.renderer('menubar', function() return self._menu_bar:render() end)
    IDE.config:set_option('showtabline', 2)
    IDE.config:set_option('tabline', '%!v:lua.IDE_render_menubar()')

    -- Alt+key accelerators are auto-registered by MenuBar:add_menu() from & notation

    -- F10 opens the first menu (classic Borland behavior)
    ctx:keymap('n', '<F10>', function()
        if self._menu_bar:is_open() then
            self._menu_bar:close()
        else
            self._menu_bar:open('File')
        end
    end, { desc = 'Open menu bar' })

    -- Track the last focused normal buffer so enabled() closures see the right context (#1061).
    -- Float dropdown windows change Buffer.current() to their scratch buffer — we cache
    -- the last normal buffer before any float opens.
    ctx:hook('BufEnter', function()
        local buf = Buffer.current()
        if buf:is_valid() and buf:is_normal() then
            _ctx_buf_ref.buf = buf
        end
    end, { desc = 'MainMenu: track context buffer for menu enabled checks' })

    -- Rebuild ALL context-sensitive menus on buffer/LSP changes (#867).
    -- Previously only Build+Window rebuilt; View (LSP nav) and Edit (Rename, CodeAction)
    -- were never refreshed on LspAttach, so they showed stale enabled/disabled state.
    self._rebuild_debounce = Timer.debounce(100, function()
        self:_build_edit_menu()   -- Rename, Code Actions — LSP capability gated
        self:_build_view_menu()   -- Go-to-Definition, References — LSP nav
        self:_build_build_menu()
        self:_build_window_menu()
        pcall(vim.api.nvim_exec_autocmds, 'User',
            { pattern = 'IDEMenuChanged', modeline = false })
    end)
    local rebuild = self._rebuild_debounce

    -- LspAttach fires pre-initialization — capabilities not yet negotiated (#1060).
    -- Also subscribe to IDELspReady (client fully initialized) so LSP-gated menu items
    -- correctly reflect actual capabilities, not just "client is starting".
    ctx:hook({ 'BufEnter', 'LspAttach', 'LspDetach' }, function()
        rebuild()
    end, { desc = 'MainMenu: rebuild context menus on buffer/LSP events' })
    ctx:on('IDELspReady', function() rebuild() end)

    -- IDEMenu command for programmatic access
    ctx:command('IDEMenu', function(opts)
        local args = opts.fargs or {}
        local menu_name = args[1]
        if menu_name then
            self._menu_bar:open(menu_name)
        else
            self._menu_bar:open('File')
        end
    end, { desc = 'Open IDE menu', nargs = '?' })
end

function MainMenu:on_unregister()
    if self._rebuild_debounce then self._rebuild_debounce:cancel() end
    -- Restore the tabline to the statusline extension's tabbar
    if IDE.tabbar then
        Dispatch.renderer('tabbar', function() return IDE.tabbar:render() end)
        IDE.config:set_option('tabline', '%!v:lua.IDE_render_tabbar()')
    end
    IDE.menu_bar = nil
    self._menu_bar = nil
end

--- Expose for ctx:menu() slot usage from other extensions.
---@return MenuBar|nil
function MainMenu:menu_bar()
    return self._menu_bar
end

return MainMenu
