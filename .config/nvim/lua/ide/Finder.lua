-- Finder: fuzzy search abstraction.
-- All methods use owned TurboVision-style pickers (FilePicker, GrepPicker, SelectPicker).
-- No telescope dependency.

local Finder = Class('Finder')

function Finder:init()
    self._peek_win = nil     ---@type Window|nil
    self._peek_buf = nil     ---@type Buffer|nil
    self._peek_autocmd = nil ---@type integer|nil  -- autocmd ID for auto-close
end

--- LSP symbol kind icons — defined here so Finder:symbols() can reference them (#876).
local _symbol_icons = {
    File = '', Module = '', Namespace = '󰦮', Package = '',
    Class = '󰌗', Method = '', Property = '', Field = '',
    Constructor = '', Enum = '', Interface = '', Function = '󰊕',
    Variable = '󰆧', Constant = '', String = '', Number = '', Boolean = '',
    Array = '', Object = '', Key = '', Null = '',
    EnumMember = '', Struct = '󰌗', Event = '', Operator = '',
    TypeParameter = '',
}

--- Get the position encoding for a buffer, preferring the client handling a specific method.
--- Fixes #784: always picking clients[1] gives wrong encoding for multi-client buffers.
---@param bufnr? integer # defaults to current buffer
---@param method? string # LSP method to prefer (picks client that supports it)
---@return string
local function lsp_encoding(bufnr, method)
    bufnr = bufnr or vim.api.nvim_get_current_buf()
    local clients = vim.lsp.get_clients({ bufnr = bufnr })
    if method then
        for _, c in ipairs(clients) do
            if c.supports_method and c:supports_method(method) then
                return c.offset_encoding or 'utf-16'
            end
        end
    end
    return clients[1] and clients[1].offset_encoding or 'utf-16'
end

--- Find files in the workspace.
---@param opts { cwd?: string, hidden?: boolean }|nil
function Finder:files(opts)
    opts = opts or {}
    local FilePicker = require 'ide.toolkit.FilePicker'
    FilePicker({
        title = 'Open File',
        cwd = opts.cwd,
        hidden = opts.hidden,
    }):show()
end

--- Grep across the workspace.
---@param opts { cwd?: string, search?: string }|nil
function Finder:grep(opts)
    opts = opts or {}
    local GrepPicker = require 'ide.toolkit.GrepPicker'
    GrepPicker({
        title = 'Search in Files',
        cwd = opts.cwd,
        search = opts.search,
    }):show()
end

--- Search LSP document symbols.
---@param opts { symbols?: string[] }|nil
function Finder:symbols(opts)
    opts = opts or {}
    local buf = require('ide.Buffer').current()
    if not buf:is_valid() then return end
    local origin_win = require('ide.Window').current()  -- capture before async (#994)

    local params = { textDocument = vim.lsp.util.make_text_document_params(buf:id()) }
    vim.lsp.buf_request(buf:id(), 'textDocument/documentSymbol', params, function(err, result)
        if err or not result then return end
        local items = {}
        local function flatten(symbols, prefix)
            for _, s in ipairs(symbols) do
                local name = (prefix ~= '' and prefix .. '.' or '') .. s.name
                local kind = vim.lsp.protocol.SymbolKind[s.kind] or 'Unknown'
                local icon = _symbol_icons[kind] or '󰀫'
                items[#items + 1] = {
                    text = name,
                    icon = icon,
                    hint = kind,
                    value = { lnum = s.range.start.line + 1, col = s.range.start.character + 1 },
                }
                if s.children then flatten(s.children, name) end
            end
        end
        flatten(result, '')

        require('ide.Timer').defer(function()
            local Window = require 'ide.Window'
            local Position = require 'ide.Position'
            local SelectPicker = require 'ide.toolkit.SelectPicker'
            SelectPicker({
                title = '  Document Symbols',
                items = items,
                width = 0.5,
                height = math.min(#items + 3, 25),
                on_select = function(item)
                    -- Use origin window captured before picker; picker window is current otherwise (#994).
                    local win = (origin_win and origin_win:is_valid()) and origin_win or Window.current()
                    if win then
                        win:set_cursor(Position(item.value.lnum, item.value.col))
                        win:center_cursor()
                    end
                end,
            }):show()
        end)
    end)
end

--- LSP symbol kind icons.
--- Search LSP workspace symbols.
---@param opts { query?: string }|nil
function Finder:workspace_symbols(opts)
    opts = opts or {}
    local bufnr = vim.api.nvim_get_current_buf()
    local origin_win = require('ide.Window').current()  -- capture before async (#1161)
    vim.lsp.buf_request(bufnr, 'workspace/symbol', { query = opts.query or '' }, function(err, result)
        if err or not result then return end
        local items = {}
        for _, s in ipairs(result) do
            local kind = vim.lsp.protocol.SymbolKind[s.kind] or 'Unknown'
            local loc = s.location
            local path = vim.uri_to_fname(loc.uri)
            local rel = vim.fn.fnamemodify(path, ':~:.')
            local icon = _symbol_icons[kind] or '󰀫'
            items[#items + 1] = {
                text = s.name,
                icon = icon,
                hint = kind .. '  ' .. rel,
                value = { path = path, lnum = loc.range.start.line + 1, col = loc.range.start.character + 1 },
            }
        end

        require('ide.Timer').defer(function()
            local Buffer = require 'ide.Buffer'
            local Window = require 'ide.Window'
            local Position = require 'ide.Position'
            local SelectPicker = require 'ide.toolkit.SelectPicker'
            SelectPicker({
                title = '  Workspace Symbols',
                items = items,
                width = 0.6,
                height = math.min(#items + 3, 25),
                on_select = function(item)
                    Buffer.open(item.value.path)
                    -- Use origin window captured before request (#1161).
                    local win = (origin_win and origin_win:is_valid()) and origin_win or Window.current()
                    if win then
                        win:set_cursor(Position(item.value.lnum, item.value.col))
                        win:center_cursor()
                    end
                end,
            }):show()
        end)
    end)
end

--- Browse open buffers.
function Finder:buffers()
    local Buffer = require 'ide.Buffer'
    local bufs = IDE.buffers:listed()
    local cur_id = Buffer.current():id()
    local items = {}
    for _, buf in ipairs(bufs) do
        if buf:is_valid() then
            local name = buf:name() or '[No Name]'
            local modified = buf:is_modified() and ' ●' or ''
            local is_current = buf:id() == cur_id
            -- File icon
            local icon = ''
            if IDE.icons and IDE.icons:is_loaded() and name ~= '[No Name]' then
                local fname = IDE.fs:basename(name)
                local ext = IDE.fs:extension(name)
                local ic = IDE.icons:for_file(fname, ext)
                if ic then icon = ic:char() end
            end
            items[#items + 1] = {
                text = (is_current and '● ' or '  ') .. name .. modified,
                icon = icon,
                hint = buf:filetype(),
                value = buf,
            }
        end
    end

    local SelectPicker = require 'ide.toolkit.SelectPicker'
    SelectPicker({
        title = '  Buffers',
        items = items,
        on_select = function(item)
            require('ide.Window').current():set_buffer(item.value)
        end,
    }):show()
end

--- Search recent files.
function Finder:recent()
    local Buffer = require 'ide.Buffer'
    local oldfiles = vim.v.oldfiles or {}
    local items = {}
    for _, path in ipairs(oldfiles) do
        if vim.fn.filereadable(path) == 1 then
            local rel = vim.fn.fnamemodify(path, ':~:.')
            local icon = ''
            if IDE.icons and IDE.icons:is_loaded() then
                local fname = IDE.fs:basename(path)
                local ext = IDE.fs:extension(path)
                local ic = IDE.icons:for_file(fname, ext)
                if ic then icon = ic:char() end
            end
            local dir = vim.fn.fnamemodify(rel, ':h')
            items[#items + 1] = {
                text = rel,
                icon = icon,
                hint = dir ~= '.' and dir or '',
                value = path,
            }
            if #items >= 50 then break end
        end
    end

    local SelectPicker = require 'ide.toolkit.SelectPicker'
    SelectPicker({
        title = '  Recent Files',
        items = items,
        width = 0.5,
        height = math.min(#items + 3, 25),
        on_select = function(item)
            Buffer.open(item.value)
        end,
    }):show()
end

--- Normalize a Location or LocationLink to a Location (#874).
--- Some LSP servers return LocationLink (targetUri, targetRange) instead of Location (uri, range).
--- Defined before first use to avoid forward-reference fragility (#1078).
local function normalize_location(loc)
    if loc and loc.targetUri then
        return { uri = loc.targetUri, range = loc.targetSelectionRange or loc.targetRange }
    end
    return loc
end

--- Jump to an LSP Location using IDE Buffer/Window abstractions (#863).
--- Replaces raw vim.lsp.util.jump_to_location() throughout Finder.
--- Defined before first use to avoid forward-reference fragility (#1078).
--- Guards: verifies path exists before Buffer.open() (#989).
---@param loc table # normalized Location { uri, range }
---@param reuse_win? boolean # reuse current window (default false = new split if needed)
---@param target_win? Window # window captured at request time; avoids stale Window.current() (#1064)
local function jump_to_location(loc, reuse_win, target_win)
    if not loc or not loc.uri or not loc.range then return end
    local path = vim.uri_to_fname(loc.uri)
    if not path or path == '' then return end
    local Buffer = require 'ide.Buffer'
    local Window = require 'ide.Window'
    local Position = require 'ide.Position'
    local row = loc.range.start.line + 1
    local col = loc.range.start.character + 1
    local buf = Buffer.open(path)
    if not buf then return end
    -- Use the window captured at request time; fall back to current if not supplied.
    -- Window.current() at callback time is wrong when the user switches splits before
    -- the LSP response arrives (#1064).
    local win = (target_win and target_win:is_valid()) and target_win or Window.current()
    if not reuse_win and win:buffer():path() ~= path then
        win:set_buffer(buf)
    end
    win:set_cursor(Position(row, col))
    win:center_cursor()
end

--- Search LSP references.
function Finder:references()
    local bufnr = vim.api.nvim_get_current_buf()
    local origin_win = require('ide.Window').current()  -- capture before async (#1064, #1069)
    local params = vim.lsp.util.make_position_params(vim.api.nvim_get_current_win(), lsp_encoding(bufnr))
    params.context = { includeDeclaration = true }
    vim.lsp.buf_request(bufnr, 'textDocument/references', params, function(err, result)
        if err or not result or #result == 0 then
            IDE.ui:info('No references found')
            return
        end
        require('ide.Timer').defer(function()
            self:_show_locations('References', result, origin_win)
        end)
    end)
end

--- Show definition in a floating preview window without navigating (#875).
--- The cursor stays where it is; a float opens showing the definition location.
--- Double-invoke guard: closes any existing peek float before creating a new one (#1065).
function Finder:peek_definition()
    local bufnr = vim.api.nvim_get_current_buf()
    -- Close any previously open peek float so double-press doesn't leak orphans (#1065).
    self:_close_peek()
    local params = vim.lsp.util.make_position_params(vim.api.nvim_get_current_win(), lsp_encoding(bufnr))
    vim.lsp.buf_request(bufnr, 'textDocument/definition', params, function(err, result)
        if err or not result then return end
        if vim.islist(result) and #result == 0 then
            IDE.ui:info('No definition found')
            return
        end
        -- Normalize single LocationLink or Location
        local loc = vim.islist(result) and result[1] or result
        loc = normalize_location(loc)
        if not loc then IDE.ui:info('No definition found'); return end

        require('ide.Timer').defer(function()
            -- Close any peek that arrived while this LSP response was in-flight (#1065).
            self:_close_peek()
            local uri = loc.uri
            local range = loc.range
            if not uri or not range then return end
            -- Open the target file as a preview (no buffer switch)
            local target_path = vim.uri_to_fname(uri)
            local ok, lines = pcall(vim.fn.readfile, target_path)
            if not ok then
                IDE.ui:warn('Cannot preview: ' .. target_path)
                return
            end
            -- Show ±5 lines around definition for context
            local def_line = range.start.line  -- 0-based
            local from = math.max(0, def_line - 2)
            local to = math.min(#lines - 1, def_line + 10)
            local preview_lines = {}
            for i = from, to do
                preview_lines[#preview_lines + 1] = lines[i + 1] or ''
            end
            -- Open float at a reasonable position
            local ew = require('ide.Window').editor_width()
            local w = math.min(100, math.floor(ew * 0.7))
            local h = math.min(#preview_lines + 2, 18)
            local buf = require('ide.Buffer').create({ listed = false, scratch = true })
            buf:set_lines(0, -1, preview_lines)
            vim.bo[buf:id()].filetype = vim.fn.fnamemodify(target_path, ':e')
            vim.bo[buf:id()].modifiable = false
            local win = require('ide.Window').open_float(buf, {
                relative = 'cursor',
                row = 1,
                col = 0,
                width = w,
                height = h,
                border = { '┌', '─', '┐', '│', '┘', '─', '└', '│' },
                title = { { ' ' .. vim.fn.fnamemodify(target_path, ':t') .. ':' .. (def_line + 1) .. ' ', 'IDEDialogTitle' } },
                title_pos = 'left',
                style = 'minimal',
            })
            win:set_option('winhl', 'Normal:IDEDialogNormal,FloatBorder:IDEDialogBorder')
            -- Highlight the definition line
            local hl_line = def_line - from
            if hl_line >= 0 and hl_line < h then
                vim.api.nvim_buf_add_highlight(buf:id(), -1, 'Visual', hl_line, 0, -1)
            end
            -- Track for future close on double-press (#1065).
            self._peek_win = win
            self._peek_buf = buf
            -- Auto-close on cursor move; store autocmd ID so we can cancel on double-press.
            self._peek_autocmd = vim.api.nvim_create_autocmd(
                { 'CursorMoved', 'CursorMovedI', 'InsertEnter' }, {
                    once = true,
                    callback = function()
                        self:_close_peek()
                    end,
                })
        end)
    end)
end

--- Close any open peek_definition float and clean up its autocmd (#1065).
function Finder:_close_peek()
    if self._peek_autocmd then
        pcall(vim.api.nvim_del_autocmd, self._peek_autocmd)
        self._peek_autocmd = nil
    end
    if self._peek_win and self._peek_win:is_valid() then
        self._peek_win:close(true)
    end
    if self._peek_buf and self._peek_buf:is_valid() then
        self._peek_buf:close(true)
    end
    self._peek_win = nil
    self._peek_buf = nil
end

--- Search LSP definitions.
---@param opts { reuse_win?: boolean }|nil
function Finder:definitions(opts)
    local bufnr = vim.api.nvim_get_current_buf()
    local origin_win = require('ide.Window').current()  -- capture before async (#1064)
    local params = vim.lsp.util.make_position_params(vim.api.nvim_get_current_win(), lsp_encoding(bufnr))
    vim.lsp.buf_request(bufnr, 'textDocument/definition', params, function(err, result)
        if err or not result then return end
        -- Guard: empty array means no definition found (#787)
        if vim.islist(result) and #result == 0 then
            IDE.ui:info('No definition found')
            return
        end
        local Timer = require('ide.Timer')
        local reuse = opts and opts.reuse_win
        if vim.islist(result) and #result == 1 then
            Timer.defer(function()
                jump_to_location(normalize_location(result[1]), reuse, origin_win)
            end)
        elseif vim.islist(result) and #result > 1 then
            Timer.defer(function() self:_show_locations('Definitions', result, origin_win) end)
        else
            Timer.defer(function()
                jump_to_location(normalize_location(result), reuse, origin_win)
            end)
        end
    end)
end

--- Search LSP implementations.
function Finder:implementations()
    local bufnr = vim.api.nvim_get_current_buf()
    local origin_win = require('ide.Window').current()  -- capture before async (#1064)
    local params = vim.lsp.util.make_position_params(vim.api.nvim_get_current_win(), lsp_encoding(bufnr))
    vim.lsp.buf_request(bufnr, 'textDocument/implementation', params, function(err, result)
        if err or not result then return end
        local Timer = require('ide.Timer')
        if vim.islist(result) and #result == 1 then
            Timer.defer(function() jump_to_location(normalize_location(result[1]), true, origin_win) end)
        elseif vim.islist(result) then
            Timer.defer(function() self:_show_locations('Implementations', result, origin_win) end)
        else
            Timer.defer(function() jump_to_location(normalize_location(result), true, origin_win) end)
        end
    end)
end

--- Search LSP type definitions.
function Finder:type_definitions()
    local bufnr = vim.api.nvim_get_current_buf()
    local origin_win = require('ide.Window').current()  -- capture before async (#1064)
    local params = vim.lsp.util.make_position_params(vim.api.nvim_get_current_win(), lsp_encoding(bufnr))
    vim.lsp.buf_request(bufnr, 'textDocument/typeDefinition', params, function(err, result)
        if err or not result then return end
        local Timer = require('ide.Timer')
        if vim.islist(result) and #result == 1 then
            Timer.defer(function() jump_to_location(normalize_location(result[1]), true, origin_win) end)
        elseif vim.islist(result) then
            Timer.defer(function() self:_show_locations('Type Definitions', result, origin_win) end)
        else
            Timer.defer(function() jump_to_location(normalize_location(result), true, origin_win) end)
        end
    end)
end

--- Go to LSP declarations.
function Finder:declarations()
    local bufnr = vim.api.nvim_get_current_buf()
    local origin_win = require('ide.Window').current()  -- capture before async (#1064)
    local params = vim.lsp.util.make_position_params(vim.api.nvim_get_current_win(), lsp_encoding(bufnr))
    vim.lsp.buf_request(bufnr, 'textDocument/declaration', params, function(err, result)
        if err or not result then return end
        if vim.islist(result) and #result == 0 then
            IDE.ui:info('No declaration found')
            return
        end
        local Timer = require('ide.Timer')
        if vim.islist(result) and #result == 1 then
            Timer.defer(function()
                jump_to_location(normalize_location(result[1]), true, origin_win)
            end)
        elseif vim.islist(result) then
            Timer.defer(function() self:_show_locations('Declarations', result, origin_win) end)
        else
            Timer.defer(function()
                jump_to_location(normalize_location(result), true, origin_win)
            end)
        end
    end)
end

--- Search diagnostics.
---@param opts { bufnr?: integer }|nil
function Finder:diagnostics(opts)
    opts = opts or {}
    local Buffer = require 'ide.Buffer'
    local Window = require 'ide.Window'
    local Position = require 'ide.Position'
    local origin_win = Window.current()  -- capture before picker opens (#1157)
    local diags = vim.diagnostic.get(opts.bufnr)
    local items = {}
    local sev_names = { 'Error', 'Warn', 'Info', 'Hint' }
    local sev_icons = { ' ', ' ', ' ', '󰌵 ' }
    for _, d in ipairs(diags) do
        local buf = Buffer.get(d.bufnr)
        local fname = buf and buf:name() and vim.fn.fnamemodify(buf:name(), ':t') or '?'
        items[#items + 1] = {
            text = string.format('%s:%d: %s', fname, d.lnum + 1, d.message:gsub('\n', ' ')),
            icon = sev_icons[d.severity] or ' ',
            hint = sev_names[d.severity] or '?',
            value = { bufnr = d.bufnr, lnum = d.lnum + 1, col = d.col + 1 },
        }
    end

    local SelectPicker = require 'ide.toolkit.SelectPicker'
    SelectPicker({
        title = '  Diagnostics',
        items = items,
        width = 0.6,
        height = math.min(#items + 3, 25),
        on_select = function(item)
            local buf = Buffer.get(item.value.bufnr)
            if buf and buf:is_valid() then
                -- Use origin window captured before picker opened (#1157).
                local win = (origin_win and origin_win:is_valid()) and origin_win or Window.current()
                win:set_buffer(buf)
                win:set_cursor(Position(item.value.lnum, item.value.col))
                win:center_cursor()
            end
        end,
    }):show()
end

--- Search keymaps.
function Finder:keymaps()
    local items = {}
    local seen = {}

    for _, mode in ipairs({ 'n', 'v', 'i' }) do
        local maps = IDE.keys:get_all(mode)
        for _, m in ipairs(maps) do
            if m.desc and m.desc ~= '' then
                local key = mode .. ':' .. m.lhs
                if not seen[key] then
                    seen[key] = true
                    local mode_label = ({ n = 'N', v = 'V', i = 'I' })[mode] or mode
                    local formatted = m.lhs
                        :gsub('<leader>', 'SPC ')
                        :gsub('<C%-', 'Ctrl+'):gsub('<S%-', 'Shift+')
                        :gsub('<M%-', 'Alt+'):gsub('<CR>', 'Enter')
                        :gsub('<F(%d+)>', 'F%1')
                        :gsub('>', '')
                    items[#items + 1] = {
                        text = m.desc,
                        icon = mode_label,
                        hint = formatted,
                        value = m,
                    }
                end
            end
        end
    end
    table.sort(items, function(a, b) return a.text < b.text end)

    local SelectPicker = require 'ide.toolkit.SelectPicker'
    SelectPicker({
        title = '  Keymaps',
        items = items,
        width = 0.6,
        height = math.min(#items + 3, 25),
        on_select = function(item)
            IDE.keys:feed(IDE.keys:termcodes(item.value.lhs), 'n')
        end,
    }):show()
end

--- Search help tags.
function Finder:help(query)
    local tags_files = vim.api.nvim_get_runtime_file('doc/tags', true)
    local items = {}
    for _, file in ipairs(tags_files) do
        for line in io.lines(file) do
            local tag = line:match('^(%S+)')
            if tag then
                items[#items + 1] = { text = tag, value = tag }
            end
        end
    end

    local SelectPicker = require 'ide.toolkit.SelectPicker'
    SelectPicker({
        title = 'Help',
        items = items,
        on_select = function(item)
            vim.cmd('help ' .. item.value)
        end,
    }):show()
end

--- Search git branches.
function Finder:git_branches()
    IDE.shell:run('git', { 'branch', '-a', '--format=%(refname:short)' }, {}, function(result)
        if result.code ~= 0 then return end
        local items = {}
        for _, b in ipairs(vim.split(vim.trim(result.stdout), '\n')) do
            if b ~= '' then items[#items + 1] = { text = b, value = b } end
        end

        local SelectPicker = require 'ide.toolkit.SelectPicker'
        SelectPicker({
            title = 'Git Branches',
            items = items,
            on_select = function(item)
                IDE.shell:run('git', { 'checkout', item.value }, {}, function()
                    vim.cmd('checktime')
                end)
            end,
        }):show()
    end)
end

--- Search git commits.
function Finder:git_commits()
    IDE.shell:run('git', { 'log', '--oneline', '-50' }, {}, function(result)
        if result.code ~= 0 then return end
        local items = {}
        for _, line in ipairs(vim.split(vim.trim(result.stdout), '\n')) do
            local hash, msg = line:match('^(%S+)%s+(.*)$')
            if hash then items[#items + 1] = { text = hash .. '  ' .. msg, value = hash } end
        end

        local SelectPicker = require 'ide.toolkit.SelectPicker'
        SelectPicker({
            title = 'Git Commits',
            items = items,
            on_select = function(item)
                vim.cmd('Git show ' .. item.value)
            end,
        }):show()
    end)
end

--- Generic picker using vim.ui.select.
---@generic T
---@param items T[]
---@param opts { prompt?: string, format_item?: fun(item: T): string }
---@param on_choice fun(item: T|nil, idx: integer|nil)
function Finder:select(items, opts, on_choice)
    local formatted = {}
    for i, item in ipairs(items) do
        local text = opts.format_item and opts.format_item(item) or tostring(item)
        formatted[#formatted + 1] = { text = text, value = item, _index = i }
    end

    local SelectPicker = require 'ide.toolkit.SelectPicker'
    SelectPicker({
        title = opts.prompt or 'Select',
        items = formatted,
        on_select = function(sel)
            on_choice(sel.value, sel._index)
        end,
    }):show()
end

--- Prompt for input.
---@param opts { prompt?: string, default?: string }
---@param on_confirm fun(input: string|nil)
function Finder:input(opts, on_confirm)
    vim.ui.input(opts, on_confirm)
end

--- Show LSP locations in a SelectPicker.
---@param title string
---@param locations table[]
---@param target_win? Window # editor window to navigate in after selection (#1069)
function Finder:_show_locations(title, locations, target_win)
    local Buffer = require 'ide.Buffer'
    local Window = require 'ide.Window'
    local Position = require 'ide.Position'
    local items = {}
    for _, loc in ipairs(locations) do
        local uri = loc.uri or loc.targetUri
        local range = loc.range or loc.targetSelectionRange
        if uri and range then
            local path = vim.uri_to_fname(uri)
            local rel = vim.fn.fnamemodify(path, ':~:.')
            local lnum = range.start.line + 1
            local icon = ''
            if IDE.icons and IDE.icons:is_loaded() then
                local fname = IDE.fs:basename(path)
                local ext = IDE.fs:extension(path)
                local ic = IDE.icons:for_file(fname, ext)
                if ic then icon = ic:char() end
            end
            items[#items + 1] = {
                text = string.format('%s:%d', rel, lnum),
                icon = icon,
                value = { path = path, lnum = lnum, col = range.start.character + 1 },
            }
        end
    end

    local SelectPicker = require 'ide.toolkit.SelectPicker'
    SelectPicker({
        title = title,
        items = items,
        on_select = function(item)
            Buffer.open(item.value.path)
            -- Use the window captured before the picker opened (#1069).
            -- Window.current() here would be the picker window, not the editor.
            local win = (target_win and target_win:is_valid()) and target_win or Window.current()
            if win then
                win:set_cursor(Position(item.value.lnum, item.value.col))
                win:center_cursor()
            end
        end,
    }):show()
end

---@return string
function Finder:__tostring() return 'Finder()' end

return Finder
