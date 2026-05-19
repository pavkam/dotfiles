-- IDE: The master singleton that provides access to all neovim abstractions.
-- Every vim concept is wrapped in an object. Plugins are internalized as
-- features of these objects, not standalone components.
--
-- Usage:
--   local ide = require('ide')  -- returns the singleton
--
--   -- Buffers
--   ide.buffers:current():format()
--   ide.buffers:current():on('save', function() print('saved!') end)
--
--   -- Windows
--   ide.windows:current():split('vertical')
--
--   -- LSP
--   ide.lsp:add('gopls', { settings = { gopls = { gofumpt = true } } })
--   ide.lsp:get('gopls'):on('attach', function(client, buf) ... end)
--
--   -- Project
--   ide.project:root()
--   ide.project:type() -- 'go', 'python', 'typescript', etc.
--
--   -- Keys
--   ide.keys:map('n', '<leader>f', ':Telescope find_files<cr>', { desc = 'Find files' })
--
--   -- File system
--   ide.fs:exists('/path/to/file')
--
--   -- Shell
--   ide.shell:run('git', {'status'}, nil, function(r) print(r.stdout) end)

local EventEmitter = require 'ide.EventEmitter'
local BufferList = require 'ide.BufferList'
local WindowList = require 'ide.WindowList'
local FileSystem = require 'ide.FileSystem'
local Shell = require 'ide.Shell'
local LspManager = require 'ide.LspManager'
local Project = require 'ide.Project'
local KeyManager = require 'ide.KeyManager'
local UI = require 'ide.UI'
local ConfigManager = require 'ide.ConfigManager'
local ThemeManager = require 'ide.ThemeManager'
local SessionManager = require 'ide.SessionManager'
local DebugManager = require 'ide.DebugManager'
local Treesitter = require 'ide.Treesitter'
local Git = require 'ide.Git'
local QuickFix = require 'ide.QuickFix'
local Marks = require 'ide.Marks'
local Command = require 'ide.Command'
local Timer = require 'ide.Timer'
local Mouse = require 'ide.Mouse'
local Text = require 'ide.Text'
local ActionRegistry = require 'ide.ActionRegistry'
local IconDB = require 'ide.IconDB'
local FormatterRunner = require 'ide.FormatterRunner'
local LinterRunner = require 'ide.LinterRunner'
local ProgressTracker = require 'ide.ProgressTracker'

---@class IDE
---@field buffers BufferList
---@field windows WindowList
---@field fs FileSystem
---@field shell Shell
---@field lsp LspManager
---@field keys KeyManager
---@field ui UI
---@field config ConfigManager
---@field theme ThemeManager
---@field session SessionManager
---@field debug DebugManager
---@field treesitter Treesitter
---@field git Git
---@field quickfix QuickFix
---@field marks Marks
---@field formatter FormatterRunner
---@field linter LinterRunner
---@field progress ProgressTracker
---@field mouse Mouse
---@field commands { add: fun(self, name: string, fn: function, opts?: table): Command, remove: fun(self, name: string), list: fun(self): string[] }
---@field statusbar StatusBar|nil
---@field tabbar TabBar|nil
---@field winbar WinBar|nil
---@field menu_bar MenuBar|nil
---@field on fun(self, event: string, fn: function) EventEmitter mixin
---@field off fun(self, event: string, fn: function) EventEmitter mixin
---@field emit fun(self, event: string, ...: any) EventEmitter mixin
local IDE = Class 'IDE'
Class.include(IDE, EventEmitter)

function IDE:init()
    local function safe_init(name, constructor)
        local ok, result = pcall(constructor)
        if not ok then
            -- Bootstrap error reporting: vim.schedule defers until UI is ready
            vim.schedule(function()
                vim.api.nvim_echo(
                    { { string.format('IDE: %s failed: %s', name, tostring(result)), 'ErrorMsg' } },
                    true,
                    {}
                )
            end)
            return nil
        end
        return result
    end

    self.buffers = safe_init('BufferList', BufferList)
    self.windows = safe_init('WindowList', WindowList)
    self.fs = safe_init('FileSystem', FileSystem)
    self.shell = safe_init('Shell', Shell)
    self.lsp = safe_init('LspManager', LspManager)
    self.keys = safe_init('KeyManager', KeyManager)
    self.ui = safe_init('UI', UI)
    self.config = safe_init('ConfigManager', ConfigManager)
    self.theme = safe_init('ThemeManager', ThemeManager)
    self.session = safe_init('SessionManager', SessionManager)
    self.debug = safe_init('DebugManager', DebugManager)
    self.treesitter = safe_init('Treesitter', Treesitter)
    self.git = safe_init('Git', function()
        return Git(self.shell)
    end)
    self.quickfix = safe_init('QuickFix', QuickFix)
    self.marks = safe_init('Marks', Marks)
    self.formatter = safe_init('FormatterRunner', FormatterRunner)
    self.linter = safe_init('LinterRunner', LinterRunner)
    self.progress = safe_init('ProgressTracker', ProgressTracker)
    self.commands = self:_create_command_registry()
    self.mouse = safe_init('Mouse', Mouse)
    self.text = safe_init('Text', Text)
    self.actions = safe_init('ActionRegistry', ActionRegistry)
    self.icons = safe_init('IconDB', IconDB)

    -- Extension registry
    self._extensions = {} ---@type table<string, Extension>

    -- Bars
    self.statusbar = nil ---@type StatusBar|nil
    self.tabbar = nil ---@type TabBar|nil
    self.winbar = nil ---@type WinBar|nil
    self.menu_bar = nil ---@type MenuBar|nil

    -- Project detection (lazy — detected on first access or buffer open)
    self._project = nil

    -- Set global before wiring events (subsystems reference _G.IDE)
    _G.IDE = self

    -- Register formatter and linter tool definitions
    local tool_defs = require 'ide.tools'
    tool_defs.register_formatters(self.formatter)
    tool_defs.register_linters(self.linter)

    self:_wire_events()
    self.mouse:_wire_events()

    -- Bootstrap phase: vim.schedule defers extension loading until after
    -- core subsystems are fully wired to avoid dependency race conditions
    vim.schedule(function()
        self:_register_core_actions()
        self:_register_extensions()
        self.config:load()
        self.keys:enable_auto_hints()
        self:emit 'ready'
    end)
end

--- Safely require and register an extension.
---@param mod string
function IDE:_safe_register(mod)
    local function report_error(msg)
        -- Bootstrap error reporting: vim.schedule defers until UI is ready
        vim.schedule(function()
            if self.ui then
                self.ui:error(msg)
            else
                vim.notify(msg, vim.log.levels.ERROR)
            end
        end)
    end

    local ok, ext_or_err = pcall(require, mod)
    if not ok then
        report_error(string.format('Extension "%s" failed to require: %s', mod, tostring(ext_or_err)))
        return
    end
    local ok2, inst_or_err = pcall(ext_or_err)
    if not ok2 then
        report_error(string.format('Extension "%s" failed to instantiate: %s', mod, tostring(inst_or_err)))
        return
    end
    self:register_extension(inst_or_err)
end

--- Register all built-in extensions.
function IDE:_register_extensions()
    self:_safe_register 'ide.extensions.message_filter'
    self:_safe_register 'ide.extensions.cmdline_popup'
    self:_safe_register 'ide.extensions.notifications'
    self:_safe_register 'ide.extensions.statusline'
    self:_safe_register 'ide.extensions.status_column'
    self:_safe_register 'ide.extensions.main_menu'
    self:_safe_register 'ide.extensions.autotag'
    self:_safe_register 'ide.extensions.icon_picker'
    self:_safe_register 'ide.extensions.markdown_preview'
    self:_safe_register 'ide.extensions.ts_comments'
    self:_safe_register 'ide.extensions.ts_error_translator'
    self:_safe_register 'ide.extensions.indent_guides'
    self:_safe_register 'ide.extensions.jump'
    self:_safe_register 'ide.extensions.folding'
    self:_safe_register 'ide.extensions.git_signs'
    self:_safe_register 'ide.extensions.context_menus'
    self:_safe_register 'ide.extensions.panels'
    self:_safe_register 'ide.extensions.diagnostics_panel'
    self:_safe_register 'ide.extensions.buffer_picker'
    self:_safe_register 'ide.extensions.test_runner'
    self:_safe_register 'ide.extensions.feature_toggles'
    self:_safe_register 'ide.extensions.ui_select'
    self:_safe_register 'ide.extensions.file_operations'
    self:_safe_register 'ide.extensions.editor_defaults'
    self:_safe_register 'ide.extensions.buffer_keymaps'
    self:_safe_register 'ide.extensions.editing_keymaps'
    self:_safe_register 'ide.extensions.cursor_effects'
    self:_safe_register 'ide.extensions.file_safety'
    self:_safe_register 'ide.extensions.search_keymaps'
    self:_safe_register 'ide.extensions.snippets'
    self:_safe_register 'ide.extensions.debug_keymaps'
    self:_safe_register 'ide.extensions.notes'
    self:_safe_register 'ide.extensions.spelling'
    self:_safe_register 'ide.extensions.mark_signs'
    self:_safe_register 'ide.extensions.file_palette'
    self:_safe_register 'ide.extensions.tmux_integration'
    self:_safe_register 'ide.extensions.kitty_integration'
    self:_safe_register 'ide.extensions.session_persistence'
    self:_safe_register 'ide.extensions.quickfix_keymaps'
    self:_safe_register 'ide.extensions.lsp_keymaps'
    self:_safe_register 'ide.extensions.lazygit'
    self:_safe_register 'ide.extensions.shell_commands'
    self:_safe_register 'ide.extensions.command_palette'
    self:_safe_register 'ide.extensions.format_on_save'
    self:_safe_register 'ide.extensions.lint_on_change'
    self:_safe_register 'ide.extensions.treesitter_textobjects'
    self:_safe_register 'ide.extensions.completion'
    self:_safe_register 'ide.extensions.find_replace'
    self:_safe_register 'ide.extensions.terminal'
    self:_safe_register 'ide.extensions.outline'
    self:_safe_register 'ide.extensions.desktop'
    self:_safe_register 'ide.extensions.window_chrome'
    self:_safe_register 'ide.extensions.turbovision_theme'
end

--- Register an extension with the IDE.
---@param ext Extension
---@return IDE
function IDE:register_extension(ext)
    if self._extensions[ext:name()] then
        self:unregister_extension(ext:name())
    end
    self._extensions[ext:name()] = ext
    local start = vim.uv.hrtime()
    local ok, err = pcall(function()
        ext:_enable()
    end)
    local elapsed = (vim.uv.hrtime() - start) / 1e6
    ext._load_time_ms = elapsed
    if not ok then
        ext._error = tostring(err)
        -- Bootstrap error reporting: vim.schedule defers until UI is ready
        vim.schedule(function()
            IDE.ui:error(string.format('Extension "%s" failed to load: %s', ext:name(), tostring(err)))
        end)
    end
    self:emit('extension.register', ext)
    return self
end

--- Unregister an extension.
---@param name string
---@return IDE
function IDE:unregister_extension(name)
    local ext = self._extensions[name]
    if ext then
        ext:_disable()
        self._extensions[name] = nil
        self:emit('extension.unregister', name)
    end
    return self
end

--- Get a registered extension.
---@param name string
---@return Extension|nil
function IDE:extension(name)
    return self._extensions[name]
end

--- List all registered extensions.
---@return Extension[]
function IDE:extensions()
    local result = {}
    for _, ext in pairs(self._extensions) do
        result[#result + 1] = ext
    end
    return result
end

--- Register context action providers from each subsystem.
--- Each provider is decoupled — it only contributes items when its
--- conditions are met (LSP attached, diagnostics present, git hunk, etc.)
-- Context providers moved to extensions: git_signs.lua, context_menus.lua

--- The current project (detected from the current buffer).
---@return Project|nil
function IDE:project()
    if not self._project then
        self._project = Project.detect()
    end
    return self._project
end

--- Create the command registry instance.
---@return table
function IDE:_create_command_registry()
    local registry = {}
    registry._commands = {} ---@type table<string, Command>

    function registry:add(name, fn, opts)
        local cmd = Command.create(name, fn, opts)
        self._commands[name] = cmd
        return cmd
    end

    function registry:remove(name)
        local cmd = self._commands[name]
        if cmd then
            cmd:delete()
            self._commands[name] = nil
        end
    end

    function registry:execute(name, opts)
        local cmd = self._commands[name]
        if cmd and cmd._action then
            cmd._action(opts or {})
        else
            vim.cmd { cmd = name, args = opts and opts.args or {} }
        end
    end

    function registry:list()
        return vim.tbl_keys(self._commands)
    end

    return registry
end

--- Wire all autocommand-based events.
function IDE:_wire_events()
    if self.buffers then
        self.buffers:_wire_events()
    end
    if self.windows then
        self.windows:_wire_events()
    end
    if self.lsp then
        self.lsp:_configure_diagnostics()  -- sign priority and display (#1039)
        self.lsp:_wire_events()
    end
    if self.theme then
        self.theme:_wire_events()
    end

    -- Bubble buffer events to IDE level
    self.buffers:on('open', function(buf)
        self:emit('buffer.open', buf)
        -- Re-detect project when opening files from different roots
        self._project = nil
    end)
    self.buffers:on('close', function(buf)
        self:emit('buffer.close', buf)
    end)
    self.buffers:on('change', function(buf)
        self:emit('buffer.change', buf)
    end)

    -- Bubble window events
    self.windows:on('enter', function(win)
        self:emit('window.enter', win)
    end)
    self.windows:on('close', function(win)
        self:emit('window.close', win)
    end)

    -- Bubble LSP events
    self.lsp:on('attach', function(client, bufnr)
        self:emit('lsp.attach', client, bufnr)
    end)
    self.lsp:on('detach', function(client, bufnr)
        self:emit('lsp.detach', client, bufnr)
    end)

    -- Fire IDEWorkspaceChanged when the working directory changes.
    -- Also invalidate Git:root() and Git:branch() caches (#957, #960).
    vim.api.nvim_create_autocmd('DirChanged', {
        callback = function()
            if self.git then
                self.git:invalidate_root_cache()
                self.git:invalidate_branch_cache()
            end
            pcall(vim.api.nvim_exec_autocmds, 'User',
                { pattern = 'IDEWorkspaceChanged', data = { dir = vim.fn.getcwd() }, modeline = false })
        end,
    })

    -- Invalidate branch cache on IDEGitChanged (e.g. git checkout via lazygit) (#1154).
    -- DirChanged only fires on explicit :cd — checkout/commit don't trigger it.
    vim.api.nvim_create_autocmd('User', {
        pattern = 'IDEGitChanged',
        callback = function()
            if self.git then self.git:invalidate_branch_cache() end
        end,
    })

    -- Fire IDELayoutChanged when the terminal is resized (#832).
    vim.api.nvim_create_autocmd('VimResized', {
        callback = function()
            pcall(vim.api.nvim_exec_autocmds, 'User',
                { pattern = 'IDELayoutChanged', modeline = false })
        end,
    })

    -- Fire IDEDiagnosticsChanged whenever any buffer's diagnostics update (#845).
    -- This covers LSP diagnostics, linters, and any other vim.diagnostic source.
    vim.api.nvim_create_autocmd('DiagnosticChanged', {
        callback = function(ev)
            pcall(vim.api.nvim_exec_autocmds, 'User', {
                pattern = 'IDEDiagnosticsChanged',
                data = { buf = ev.buf },
                modeline = false,
            })
        end,
    })
end

-- ── IDE-level commands ─────────────────────────────────────────
-- High-level actions that extensions call instead of raw vim.cmd.

function IDE:save_all()
    local ok, err = pcall(vim.cmd, 'wall')
    if not ok then
        self.ui:error('Save all failed: ' .. tostring(err):gsub('Vim:', ''))
    end
end

function IDE:quit(force)
    if force then
        vim.cmd('qall!')
        return
    end
    local modified = {}
    for buf in self.buffers:iter() do
        if buf:is_valid() and buf:is_normal() and buf:is_modified() then
            modified[#modified + 1] = vim.fn.fnamemodify(buf:name() or 'Untitled', ':t')
        end
    end
    if #modified == 0 then
        vim.cmd('qall')
        return
    end
    local MessageBox = require 'ide.toolkit.MessageBox'
    MessageBox.confirm(
        'Unsaved changes in: ' .. table.concat(modified, ', ') .. '\nQuit without saving?',
        function(result)
            if result then vim.cmd('qall!') end
        end
    )
end

function IDE:help(topic)
    local ok, err = pcall(vim.cmd, 'help' .. (topic and (' ' .. topic) or ''))
    if not ok then
        self.ui:error('Help failed: ' .. tostring(err))
        return
    end
    -- The help window is a split — close it and show the buffer in our frame
    local Buffer = require 'ide.Buffer'
    local Window = require 'ide.Window'
    if self._window_chrome and self._window_chrome:has_frame() then
        local help_buf = Buffer.current()
        if help_buf and help_buf:option 'buftype' == 'help' then
            local help_win = Window.current()
            local frame_win = self._window_chrome:frame():window_id()
            if help_win and help_win:id() ~= frame_win then
                self._window_chrome:frame():set_buffer(help_buf)
                local frame = Window.get(frame_win)
                if frame then
                    frame:focus()
                end
                pcall(function()
                    help_win:close(true)
                end)
            end
        end
    end
end

function IDE:healthcheck()
    local ok, err = pcall(vim.cmd, 'checkhealth')
    if not ok then
        self.ui:error('Health check failed: ' .. tostring(err))
        return
    end
    local Buffer = require 'ide.Buffer'
    local Window = require 'ide.Window'
    if self._window_chrome and self._window_chrome:has_frame() then
        local buf = Buffer.current()
        local win = Window.current()
        local frame_win = self._window_chrome:frame():window_id()
        if win and win:id() ~= frame_win then
            self._window_chrome:frame():set_buffer(buf)
            local frame = Window.get(frame_win)
            if frame then
                frame:focus()
            end
            pcall(function()
                win:close(true)
            end)
        end
    end
end

--- Register core IDE actions in the action registry.
--- All buffer/window actions receive ctx { buf: Buffer, win: Window }.
function IDE:_register_core_actions()
    self.actions:register('editor.save', {
        desc = 'Save buffer',
        fn = function(ctx)
            if ctx.buf:is_valid() then
                ctx.buf:save()
            end
        end,
    })
    self.actions:register('editor.saveAll', {
        desc = 'Save all buffers',
        fn = function()
            self:save_all()
        end,
    })
    self.actions:register('editor.undo', {
        desc = 'Undo',
        fn = function(ctx)
            ctx.buf:undo()
        end,
    })
    self.actions:register('editor.redo', {
        desc = 'Redo',
        fn = function(ctx)
            ctx.buf:redo()
        end,
    })
    self.actions:register('editor.format', {
        desc = 'Format buffer',
        fn = function(ctx)
            if ctx.buf:is_valid() then
                ctx.buf:format()
            end
        end,
    })

    self.actions:register('file.open', {
        desc = 'Open file',
        fn = function()
            self.ui.finder:files()
        end,
    })
    self.actions:register('file.explorer', {
        desc = 'File explorer',
        fn = function()
            self.ui.tree:toggle()
        end,
    })
    self.actions:register('file.grep', {
        desc = 'Search in files',
        fn = function()
            self.ui.finder:grep()
        end,
    })
    self.actions:register('file.recent', {
        desc = 'Recent files',
        fn = function()
            self.ui.finder:recent()
        end,
    })

    self.actions:register('view.options', {
        desc = 'Options',
        fn = function()
            self.config:manage()
        end,
    })
    self.actions:register('view.buffers', {
        desc = 'Open buffers',
        fn = function()
            self.ui.finder:buffers()
        end,
    })
    self.actions:register('view.marks', {
        desc = 'View marks',
        fn = function()
            local marks = self.marks:list()
            if #marks == 0 then self.ui:info('No marks set'); return end
            local SelectPicker = require 'ide.toolkit.SelectPicker'
            SelectPicker({
                title = ' Marks',
                width = 0.5,
                height = math.min(#marks + 3, 25),
                items = vim.tbl_map(function(m)
                    local pos_str = m.pos.row > 0
                        and string.format('  line %d', m.pos.row)
                        or '  (not set)'
                    local file_str = m.file and (' ' .. self.fs:basename(m.file)) or ''
                    return {
                        text = '"' .. m.mark .. pos_str .. file_str,
                        value = m,
                    }
                end, marks),
                on_select = function(item)
                    self.marks:jump(item.value.mark)
                end,
            }):show()
        end,
    })
    self.actions:register('view.registers', {
        desc = 'View registers',
        fn = function()
            local regs = self.keys:registers()
            if #regs == 0 then self.ui:info('No registers with content'); return end
            local SelectPicker = require 'ide.toolkit.SelectPicker'
            SelectPicker({
                title = ' Registers',
                width = 0.5,
                height = math.min(#regs + 3, 25),
                items = vim.tbl_map(function(r)
                    local preview = r.value:gsub('\n', '↵'):sub(1, 60)
                    return { text = '"' .. r.name .. '  ' .. preview, value = r }
                end, regs),
                on_select = function(item)
                    vim.fn.setreg('"', item.value.value, item.value.regtype)
                    self.ui:info('Pasted register "' .. item.value.name .. '"')
                end,
            }):show()
        end,
    })
    self.actions:register('view.diagnostics', {
        desc = 'Diagnostics',
        fn = function()
            self.ui.finder:diagnostics()
        end,
    })
    self.actions:register('view.symbols', {
        desc = 'Document symbols',
        fn = function()
            self.ui.finder:symbols()
        end,
    })

    self.actions:register('editor.close', {
        desc = 'Close buffer',
        fn = function(ctx)
            -- confirm_delete() shows a dialog if buffer is modified (#829)
            if ctx.buf:is_valid() then
                ctx.buf:confirm_delete()
            end
        end,
    })

    self.actions:register('file.new', {
        desc = 'New file',
        fn = function(ctx)
            local Buffer = require 'ide.Buffer'
            local buf = Buffer.create { listed = true }
            local win = ctx and ctx.win
            if win and buf then
                win:set_buffer(buf)
            end
        end,
    })

    self.actions:register('view.references', {
        desc = 'References',
        fn = function()
            pcall(function()
                self.ui.finder:references()
            end)
        end,
    })
    self.actions:register('view.keymaps', {
        desc = 'Keymaps',
        fn = function()
            pcall(function()
                self.ui.finder:keymaps()
            end)
        end,
    })

    self.actions:register('lsp.hover', {
        desc = 'Hover documentation',
        fn = function(ctx)
            ctx.buf:lsp():hover()
        end,
    })
    self.actions:register('lsp.definition', {
        desc = 'Go to definition',
        fn = function()
            self.ui.finder:definitions({ reuse_win = true })
        end,
    })
    self.actions:register('lsp.references', {
        desc = 'Find references',
        fn = function()
            self.ui.finder:references()
        end,
    })
    self.actions:register('lsp.implementation', {
        desc = 'Go to implementation',
        fn = function()
            self.ui.finder:implementations()
        end,
    })
    self.actions:register('lsp.typeDefinition', {
        desc = 'Go to type definition',
        fn = function()
            self.ui.finder:type_definitions()
        end,
    })
    self.actions:register('lsp.declaration', {
        desc = 'Go to declaration',
        fn = function()
            self.ui.finder:declarations()
        end,
    })
    self.actions:register('lsp.peekDefinition', {
        desc = 'Peek definition (float preview)',
        fn = function()
            self.ui.finder:peek_definition()
        end,
    })
    self.actions:register('lsp.rename', {
        desc = 'Rename symbol',
        fn = function(ctx)
            ctx.buf:lsp():rename()
        end,
    })
    self.actions:register('lsp.codeAction', {
        desc = 'Code action',
        fn = function(ctx)
            ctx.buf:lsp():code_action()
        end,
    })

    self.actions:register('git.lazygit', {
        desc = 'Open LazyGit',
        fn = function()
            -- Route through Lazygit extension so theme sync and git signs refresh run (#1133).
            local ext = self:extension('Lazygit')
            if ext then
                pcall(function() ext:run() end)
            else
                -- Fallback if extension is not registered
                pcall(function() self.shell:floating('lazygit', { title = 'LazyGit' }) end)
            end
        end,
    })

    self.actions:register('debug.continue', {
        desc = 'Debug: Continue',
        fn = function()
            self.debug:continue()
        end,
    })
    self.actions:register('debug.toggleBreakpoint', {
        desc = 'Debug: Toggle breakpoint',
        fn = function()
            self.debug:toggle_breakpoint()
        end,
    })
    self.actions:register('debug.stepOver', {
        desc = 'Debug: Step over',
        fn = function()
            self.debug:step_over()
        end,
    })
    self.actions:register('debug.stepInto', {
        desc = 'Debug: Step into',
        fn = function()
            self.debug:step_into()
        end,
    })

    self.actions:register('editor.selectAll', {
        desc = 'Select all',
        fn = function(ctx)
            if ctx.buf:is_normal() then
                ctx.buf:select_all()
            end
        end,
    })
    self.actions:register('editor.comment', {
        desc = 'Toggle comment',
        fn = function(ctx)
            if ctx.buf:is_normal() then
                ctx.buf:toggle_comment()
            end
        end,
    })
    self.actions:register('editor.moveLineUp', {
        desc = 'Move line up',
        fn = function(ctx)
            if ctx.buf:is_normal() then
                ctx.buf:move_line_up()
            end
        end,
    })
    self.actions:register('editor.moveLineDown', {
        desc = 'Move line down',
        fn = function(ctx)
            if ctx.buf:is_normal() then
                ctx.buf:move_line_down()
            end
        end,
    })
    self.actions:register('editor.duplicateLine', {
        desc = 'Duplicate line',
        fn = function(ctx)
            if ctx.buf:is_normal() then
                ctx.buf:duplicate_line()
            end
        end,
    })

    self.actions:register('file.save', {
        desc = 'Save',
        fn = function(ctx)
            if ctx.buf:is_valid() then
                ctx.buf:save()
            end
        end,
    })
    self.actions:register('file.saveAs', {
        desc = 'Save As...',
        fn = function(ctx)
            if not ctx.buf:is_valid() then
                return
            end
            self.ui:input('Save as:', function(path)
                if path and path ~= '' then
                    vim.cmd('saveas ' .. self.fs:escape(path))
                    self.ui:info('Saved as ' .. path)
                end
            end, { default = ctx.buf:path() or '' })
        end,
    })
    self.actions:register('file.rename', {
        desc = 'Rename file',
        fn = function()
            self.commands:execute 'Rename'
        end,
    })
    self.actions:register('file.delete', {
        desc = 'Delete file',
        fn = function()
            self.commands:execute 'Delete'
        end,
    })
    self.actions:register('file.copyPath', {
        desc = 'Copy file path',
        fn = function(ctx)
            if ctx.buf:is_valid() and ctx.buf:path() then
                self.text:to_clipboard(ctx.buf:path())
                self.ui:info 'Path copied'
            end
        end,
    })

    self.actions:register('view.quickfix', {
        desc = 'Quick Fix list',
        fn = function()
            self.commands:execute 'IDEQuickFix'
        end,
    })
    self.actions:register('view.ideStatus', {
        desc = 'IDE Status',
        fn = function()
            self.commands:execute 'IDEStatus'
        end,
    })
    self.actions:register('view.extensions', {
        desc = 'Extensions',
        fn = function()
            self.commands:execute 'IDEExtensions'
        end,
    })

    self.actions:register('lsp.format', {
        desc = 'Format document',
        fn = function(ctx)
            if ctx.buf:is_normal() then
                ctx.buf:format()
            end
        end,
    })
    self.actions:register('lsp.signatureHelp', {
        desc = 'Signature help',
        fn = function(ctx)
            if ctx.buf:is_normal() then
                ctx.buf:lsp():signature_help()
            end
        end,
    })

    self.actions:register('debug.stop', {
        desc = 'Debug: Stop',
        fn = function()
            self.debug:stop()
        end,
    })
    self.actions:register('debug.stepOut', {
        desc = 'Debug: Step out',
        fn = function()
            self.debug:step_out()
        end,
    })
    self.actions:register('debug.conditionalBreakpoint', {
        desc = 'Debug: Conditional breakpoint',
        fn = function()
            self.ui:input('Condition: ', function(cond)
                if cond and cond ~= '' then
                    self.debug:conditional_breakpoint(cond)
                end
            end)
        end,
    })
    self.actions:register('debug.toggleUI', {
        desc = 'Debug: Toggle UI',
        fn = function()
            self.debug:toggle_ui()
        end,
    })
    self.actions:register('debug.runToCursor', {
        desc = 'Debug: Run to cursor',
        fn = function()
            self.debug:run_to_cursor()
        end,
    })
    self.actions:register('debug.gotoLine', {
        desc = 'Debug: Go to line',
        fn = function()
            self.debug:goto_line()
        end,
    })
    self.actions:register('debug.frameDown', {
        desc = 'Debug: Stack frame down',
        fn = function()
            self.debug:frame_down()
        end,
    })
    self.actions:register('debug.frameUp', {
        desc = 'Debug: Stack frame up',
        fn = function()
            self.debug:frame_up()
        end,
    })
    self.actions:register('debug.runLast', {
        desc = 'Debug: Run last',
        fn = function()
            self.debug:run_last()
        end,
    })
    self.actions:register('debug.pause', {
        desc = 'Debug: Pause',
        fn = function()
            self.debug:pause()
        end,
    })
    self.actions:register('debug.toggleRepl', {
        desc = 'Debug: Toggle REPL',
        fn = function()
            self.debug:toggle_repl()
        end,
    })
    self.actions:register('debug.terminate', {
        desc = 'Debug: Terminate',
        fn = function()
            self.debug:terminate()
        end,
    })
    self.actions:register('debug.inspectSymbol', {
        desc = 'Debug: Inspect symbol',
        fn = function()
            self.debug:inspect_symbol()
        end,
    })
    self.actions:register('debug.eval', {
        desc = 'Debug: Evaluate expression',
        fn = function()
            self.debug:eval()
        end,
    })

    self.actions:register('window.cycle', {
        desc = 'Next window',
        fn = function()
            require('ide.Window').cycle()
        end,
    })
    self.actions:register('window.cycleReverse', {
        desc = 'Previous window',
        fn = function()
            require('ide.Window').cycle_reverse()
        end,
    })
    self.actions:register('window.splitH', {
        desc = 'Split horizontal',
        fn = function()
            if self._window_chrome then
                self._window_chrome:split_horizontal()
            end
        end,
    })
    self.actions:register('window.splitV', {
        desc = 'Split vertical',
        fn = function()
            if self._window_chrome then
                self._window_chrome:split_vertical()
            end
        end,
    })
    self.actions:register('window.equalize', {
        desc = 'Equalize windows',
        fn = function()
            require('ide.Window').equalize()
        end,
    })
    self.actions:register('window.closeOthers', {
        desc = 'Close other windows',
        fn = function()
            require('ide.Window').close_others()
        end,
    })

    self.actions:register('app.quit', {
        desc = 'Quit',
        fn = function()
            self:quit()
        end,
    })
    self.actions:register('app.help', {
        desc = 'Help',
        fn = function()
            self:help()
        end,
    })
    self.actions:register('app.healthcheck', {
        desc = 'Health check',
        fn = function()
            self:healthcheck()
        end,
    })
    self.actions:register('app.keyHints', {
        desc = 'Key hints',
        fn = function()
            self.keys:show_hints('<leader>', 'n')
        end,
    })
    self.actions:register('app.menu', {
        desc = 'Open menu',
        fn = function()
            if self.menu_bar then
                self.menu_bar:open '&File'
            end
        end,
    })
    self.actions:register('app.cleanFloats', {
        desc = 'Close orphaned floating windows',
        fn = function()
            local Window = require 'ide.Window'
            local closed = Window.close_orphaned_floats()
            if closed > 0 then
                self.ui:info(string.format('Closed %d orphaned float(s)', closed))
            else
                self.ui:info 'No orphaned floats found'
            end
        end,
    })

    -- Register IDECleanFloats command
    self.commands:add('IDECleanFloats', function()
        self.actions:execute 'app.cleanFloats'
    end, { desc = 'Close orphaned floating windows' })
end

-- Re-export classes for direct use
IDE.Buffer = require 'ide.Buffer'
IDE.Window = require 'ide.Window'
IDE.Position = require 'ide.Position'
IDE.LspServer = require 'ide.LspServer'
IDE.Project = Project
IDE.EventEmitter = EventEmitter
IDE.Highlight = require 'ide.Highlight'
IDE.Extension = require 'ide.Extension'
IDE.Command = Command
IDE.Timer = Timer
IDE.DiagnosticSet = require 'ide.DiagnosticSet'
IDE.FormatterRunner = FormatterRunner
IDE.LinterRunner = LinterRunner
IDE.ProgressTracker = ProgressTracker
IDE.toolkit = require 'ide.toolkit'

---@return string
function IDE:__tostring()
    local proj = self._project
    return string.format(
        'IDE(buffers=%d, windows=%d, lsp=%s, project=%s)',
        self.buffers:count(),
        self.windows:count(),
        tostring(self.lsp),
        proj and proj:name() or '?'
    )
end

-- Singleton
return IDE()
