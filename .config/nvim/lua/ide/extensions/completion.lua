-- Completion Extension: native LSP completion with IDE integration.
-- Uses Neovim 0.12's LSP completion via BufferLSP abstraction.
-- Provides buffer word completion, path completion, ghost text preview,
-- smart sorting, comment suppression, and source-aware icons.

local Extension = require 'ide.Extension'
local Timer = require 'ide.Timer'
local Buffer = require 'ide.Buffer'
local Window = require 'ide.Window'

local Completion = Class('Completion', Extension)

function Completion:init()
    Extension.init(self, 'Completion')
    self._ghost_ns = Buffer.create_namespace('ide_completion_ghost')
    self._doc_win = nil  ---@type Window|nil
    self._doc_buf = nil  ---@type Buffer|nil
end

-- ═══════════════════════════════════════════════════════════════════
-- LSP completion kind -> icon mapping (matches icons.lua Symbols)
-- ═══════════════════════════════════════════════════════════════════

local _kind_icons = {
    Text = '', Method = '', Function = '', Constructor = '',
    Field = '', Variable = '', Class = '󰌗', Interface = '',
    Module = '', Property = '', Unit = '', Value = '',
    Enum = '', Keyword = '', Snippet = '', Color = '',
    File = '', Reference = '', Folder = '', EnumMember = '',
    Constant = '', Struct = '', Event = '', Operator = '',
    TypeParameter = '',
}

-- Source labels for non-LSP completions
local _source_icons = {
    buffer = '󰈙',
    path = '',
    snippet = '',
}

-- ═══════════════════════════════════════════════════════════════════
-- Popup menu query helpers (concentrate raw vim.fn calls)
-- ═══════════════════════════════════════════════════════════════════

--- Get the position and dimensions of the completion popup menu.
---@return table # pum_getpos() result (row, col, width, height, etc.)
local function _popup_position()
    return IDE.keys:popup_position()
end

--- Get the window ID of the completion preview popup (documentation).
---@return integer|nil # window ID, or nil if no preview window
local function _preview_window_id()
    return IDE.keys:preview_window_id()
end

-- ═══════════════════════════════════════════════════════════════════
-- Buffer word collection: collects unique words from listed buffers
-- ═══════════════════════════════════════════════════════════════════

--- Collect words from listed buffers (excluding current line).
---@param min_length integer # minimum word length
---@param max_items integer # maximum items to return
---@param prefix string # filter prefix
---@return table[] # complete-items
local function _collect_buffer_words(min_length, max_items, prefix)
    local seen = {}
    local items = {}
    local cur_buf = Buffer.current()
    local current_bufnr = cur_buf and cur_buf:id() or -1
    local cursor = cur_buf and cur_buf:cursor()
    local current_line = cursor and cursor.row or 0

    -- Collect from all listed buffers
    local buffers = IDE.buffers:listed()
    for _, buf in ipairs(buffers) do
        if buf:is_valid() and buf:is_loaded() then
            local lines = buf:lines()
            for lnum, line in ipairs(lines) do
                -- Skip current line in current buffer to avoid self-completion
                if buf:id() ~= current_bufnr or lnum ~= current_line then
                    -- Max line length guard (avoid huge lines)
                    if #line <= 500 then
                        for word in line:gmatch('[%w_]+') do
                            if #word >= min_length and not seen[word] then
                                -- Prefix filter (case-insensitive)
                                if prefix == '' or word:lower():find(prefix:lower(), 1, true) == 1 then
                                    seen[word] = true
                                    items[#items + 1] = {
                                        word = word,
                                        abbr = word,
                                        kind = 'Text',
                                        menu = _source_icons.buffer .. ' buf',
                                        kind_hlgroup = 'LspKindText',
                                        icase = 1,
                                        dup = 0,
                                        user_data = { source = 'buffer' },
                                    }
                                    if #items >= max_items then return items end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return items
end

-- ═══════════════════════════════════════════════════════════════════
-- Path completion: completes file/directory paths
-- ═══════════════════════════════════════════════════════════════════

--- Check if the text before cursor looks like a path.
---@param line_to_cursor string
---@return string|nil # the path prefix to complete, or nil
local function _extract_path_prefix(line_to_cursor)
    -- Match path-like patterns: ./foo, ../foo, /foo, ~/foo, or word/word
    local path = line_to_cursor:match('[%.~/][%w_./-]*$')
        or line_to_cursor:match('[%w_.-]+/[%w_./-]*$')
    return path
end

--- Resolve a path prefix to an absolute directory and partial name.
---@param path_prefix string
---@return string|nil dir, string partial
local function _resolve_path(path_prefix)
    local dir, partial
    if path_prefix:sub(-1) == '/' then
        dir = path_prefix
        partial = ''
    else
        dir = IDE.fs:dirname(path_prefix)
        partial = IDE.fs:basename(path_prefix)
    end

    -- Expand ~ and relative paths
    dir = IDE.fs:normalize(dir)
    if not vim.startswith(dir, '/') then
        local cwd = IDE.fs:cwd()
        dir = IDE.fs:join(cwd, dir)
    end

    return dir, partial
end

--- Collect path completions.
---@param path_prefix string
---@param max_items integer
---@return table[] # complete-items
local function _collect_paths(path_prefix, max_items)
    local dir, partial = _resolve_path(path_prefix)
    if not dir or not IDE.fs:is_directory(dir) then return {} end

    local items = {}
    local entries = IDE.fs:list(dir)
    for _, entry in ipairs(entries) do
        if entry.name:sub(1, 1) ~= '.' or partial:sub(1, 1) == '.' then
            if partial == '' or entry.name:lower():find(partial:lower(), 1, true) == 1 then
                local is_dir = entry.type == 'directory'
                local word = entry.name .. (is_dir and '/' or '')
                items[#items + 1] = {
                    word = word,
                    abbr = word,
                    kind = is_dir and 'Folder' or 'File',
                    menu = _source_icons.path .. ' path',
                    kind_hlgroup = is_dir and 'LspKindFolder' or 'LspKindFile',
                    icase = 1,
                    dup = 0,
                    user_data = { source = 'path' },
                }
                if #items >= max_items then break end
            end
        end
    end
    return items
end

-- ═══════════════════════════════════════════════════════════════════
-- Smart sorting: exact > prefix > fuzzy, with kind priority
-- ═══════════════════════════════════════════════════════════════════

--- Sort completion items with smart ordering.
---@param items table[] # complete-items array
---@param prefix string # current input prefix
---@return table[]
local function _smart_sort(items, prefix)
    if prefix == '' or #items == 0 then return items end
    local lprefix = prefix:lower()
    local plen = #lprefix

    table.sort(items, function(a, b)
        local aw = (a.word or a.abbr or ''):lower()
        local bw = (b.word or b.abbr or ''):lower()

        -- Priority 1: exact match
        local a_exact = aw == lprefix
        local b_exact = bw == lprefix
        if a_exact ~= b_exact then return a_exact end

        -- Priority 2: prefix match (starts with)
        local a_prefix = aw:sub(1, plen) == lprefix
        local b_prefix = bw:sub(1, plen) == lprefix
        if a_prefix ~= b_prefix then return a_prefix end

        -- Priority 3: LSP fuzzy score (if present)
        local a_score = a._fuzzy_score or 0
        local b_score = b._fuzzy_score or 0
        if a_score ~= b_score then return a_score > b_score end

        -- Priority 4: shorter items first
        if #aw ~= #bw then return #aw < #bw end

        -- Fallback: alphabetical
        return aw < bw
    end)

    return items
end

-- ═══════════════════════════════════════════════════════════════════
-- Ghost text: show completion preview as virtual text
-- ═══════════════════════════════════════════════════════════════════

--- Clear ghost text.
---@param self Completion
local function _clear_ghost_text(self)
    local buf = Buffer.current()
    if buf and buf:is_valid() then
        buf:clear_extmarks(self._ghost_ns)
    end
end

--- Show ghost text for the selected completion item.
---@param self Completion
local function _show_ghost_text(self)
    -- Respect the auto_ai toggle (#788) — don't show ghost text when AI is disabled
    if not IDE.config:is_enabled('auto_ai') then
        _clear_ghost_text(self)
        return
    end
    local info = vim.v.event and vim.v.event.completed_item
    if not info or not info.word or info.word == '' then
        _clear_ghost_text(self)
        return
    end

    local buf = Buffer.current()
    if not buf or not buf:is_valid() then return end

    -- Clear previous ghost text
    buf:clear_extmarks(self._ghost_ns)

    local cursor = buf:cursor()
    if not cursor then return end
    local row = cursor.row - 1 -- 0-indexed
    local col = cursor.col - 1 -- 0-indexed byte offset
    local line = buf:line(cursor.row)

    -- Calculate what text would be inserted beyond what's already typed
    local prefix_on_line = line:sub(1, col)
    local word_start = prefix_on_line:match('()[%w_]*$') or (col + 1)
    local already_typed = line:sub(word_start, col)
    local remaining = info.word:sub(#already_typed + 1)

    if remaining == '' then return end

    buf:set_extmark(self._ghost_ns, row, col, {
        virt_text = { { remaining, 'CompletionGhostText' } },
        virt_text_pos = 'inline',
        priority = 1000,
    })
end

-- ═══════════════════════════════════════════════════════════════════
-- Documentation popup: resolve and show LSP documentation
-- ═══════════════════════════════════════════════════════════════════

--- Close the custom documentation popup.
---@param self Completion
local function _close_doc_popup(self)
    if self._doc_win and self._doc_win:is_valid() then
        self._doc_win:close(true)
    end
    self._doc_win = nil
    if self._doc_buf and self._doc_buf:is_valid() then
        self._doc_buf:close(true)
    end
    self._doc_buf = nil
end

--- Show documentation for a non-LSP completion item (buffer/path).
--- LSP items use Neovim's built-in completionItem/resolve + popup.
---@param self Completion
---@param item table # completed_item from vim.v.event
local function _show_source_doc(self, item)
    local source = vim.tbl_get(item, 'user_data', 'source')
    if not source then return end

    local doc_lines = {}
    if source == 'buffer' then
        doc_lines = { 'Source: buffer words', '', 'Word found in open buffers.' }
    elseif source == 'path' then
        local word = item.word or ''
        local kind = item.kind or ''
        if kind == 'Folder' then
            doc_lines = { 'Directory: ' .. word, '', 'Tab to enter directory.' }
        else
            doc_lines = { 'File: ' .. word }
            -- Try to get file size
            local cur_buf = Buffer.current()
            local cur_cursor = cur_buf and cur_buf:cursor()
            local cur_line = cur_buf and cur_cursor and cur_buf:line(cur_cursor.row) or ''
            local dir_prefix = _extract_path_prefix(
                cur_line:sub(1, cur_cursor and (cur_cursor.col - 1) or 0)
            )
            if dir_prefix then
                local dir = _resolve_path(dir_prefix)
                if dir then
                    local full = IDE.fs:join(dir, word)
                    local stat = IDE.fs:stat(full)
                    if stat then
                        local size = stat.size < 1024 and (stat.size .. ' B')
                            or (math.floor(stat.size / 1024) .. ' KB')
                        doc_lines[#doc_lines + 1] = ''
                        doc_lines[#doc_lines + 1] = 'Size: ' .. size
                    end
                end
            end
        end
    end

    -- Always close previous popup first — even on early return (#796)
    _close_doc_popup(self)
    if #doc_lines == 0 then return end

    -- Create scratch buffer for documentation
    self._doc_buf = Buffer.create({ listed = false, scratch = true })
    self._doc_buf:set_lines(0, -1, doc_lines)
    self._doc_buf:set_option('modifiable', false)
    self._doc_buf:set_option('bufhidden', 'wipe')

    -- Position relative to the popup menu
    local pum = _popup_position()
    if not pum or vim.tbl_isempty(pum) then return end

    local width = 40
    local height = math.min(#doc_lines, 10)
    local row = pum.row or 0
    local col = (pum.col or 0) + (pum.width or 0) + 2

    -- Check if we'd go off screen
    if col + width > Window.editor_width() then
        col = (pum.col or 0) - width - 2
        if col < 0 then return end
    end

    local win = Window.open_float(self._doc_buf, {
        relative = 'editor',
        row = row,
        col = col,
        width = width,
        height = height,
        style = 'minimal',
        border = 'rounded',
        focusable = false,
        zindex = 100,
    })
    self._doc_win = win
    win:set_option('winblend', 10)
    win:set_option('winhighlight', 'Normal:NormalFloat,FloatBorder:FloatBorder')
end

-- ═══════════════════════════════════════════════════════════════════
-- Comment suppression: check treesitter context before completing
-- ═══════════════════════════════════════════════════════════════════

--- Check if cursor is inside a comment or string.
--- Result is cached per (bufnr, row, col) to avoid calling treesitter on every
--- TextChangedI keystroke (#790). Cache is keyed on cursor position.
---@return boolean
local _comment_cache = { key = '', result = false }
local function _in_comment_or_string()
    if not IDE.treesitter then return false end
    local ok, pos = pcall(vim.api.nvim_win_get_cursor, 0)
    if not ok then return false end
    local bufnr = vim.api.nvim_get_current_buf()
    -- Include changedtick in cache key to invalidate on buffer mutation (#1003).
    -- Without this, edits that don't move the cursor (e.g., adding '//' at current pos)
    -- would return stale context and suppress completion incorrectly.
    local tick = vim.api.nvim_buf_get_changedtick(bufnr)
    local key = bufnr .. ':' .. tick .. ':' .. pos[1] .. ':' .. pos[2]
    if _comment_cache.key == key then return _comment_cache.result end
    local ctx = IDE.treesitter:context()
    local result = ctx == 'comment' or ctx == 'string'
    _comment_cache = { key = key, result = result }
    return result
end

-- ═══════════════════════════════════════════════════════════════════
-- Manual completefunc for buffer + path sources
-- ═══════════════════════════════════════════════════════════════════

--- completefunc implementation that provides buffer words + path items.
--- This runs as a fallback when the user invokes Ctrl+Space and LSP
--- has no results, or as a secondary source via TextChangedI.
---@param findstart integer
---@param base string
---@return integer|table
local function _completefunc(findstart, base)
    if findstart == 1 then
        -- Find the start of the word
        local buf = Buffer.current()
        local cursor = buf and buf:cursor()
        local col = cursor and (cursor.col - 1) or 0
        local line = buf and buf:line(cursor.row) or ''
        local line_to_cursor = line:sub(1, col)

        -- Check for path prefix first
        local path_prefix = _extract_path_prefix(line_to_cursor)
        if path_prefix then
            return col - #path_prefix
        end

        -- Find word start
        local word_start = line_to_cursor:match('()[%w_]*$')
        return (word_start or col + 1) - 1
    end

    -- findstart == 0: return matches
    local buf = Buffer.current()
    local cursor = buf and buf:cursor()
    local col = cursor and (cursor.col - 1) or 0
    local line = buf and buf:line(cursor.row) or ''
    local line_to_cursor = line:sub(1, col)

    local items = {}

    -- Path completion
    local path_prefix = _extract_path_prefix(line_to_cursor)
    if path_prefix then
        items = _collect_paths(path_prefix, 20)
    end

    -- Buffer word completion
    local buf_items = _collect_buffer_words(3, 10, base)
    for _, item in ipairs(buf_items) do
        items[#items + 1] = item
    end

    return _smart_sort(items, base)
end

-- ═══════════════════════════════════════════════════════════════════
-- Extension lifecycle
-- ═══════════════════════════════════════════════════════════════════

function Completion:on_register(ctx)
    local keys = IDE.keys
    local self_ref = self

    -- Define highlight for ghost text
    ctx:highlight('CompletionGhostText', { link = 'Comment' })

    -- Enable native completion on LSP attach via ctx:hook (extension lifecycle) (#1104).
    -- Was: IDE.lsp:on_attach() which bypassed the extension's autocmd tracking.
    ctx:hook('LspAttach', function(evt)
        local client = vim.lsp.get_client_by_id(evt.data.client_id)
        if not client then return end
        if client:supports_method('textDocument/completion') then
            local buf = Buffer.get(evt.buf)
            if buf and buf:is_valid() then
                vim.lsp.completion.enable(true, client.id, evt.buf, {
                    autotrigger = true,
                    convert = function(item)
                        local kind_name = vim.lsp.protocol.CompletionItemKind[item.kind] or 'Text'
                        local icon = _kind_icons[kind_name] or ''
                        return { kind = icon .. ' ' .. kind_name }
                    end,
                })
            end
        end
    end, { desc = 'Completion: enable on LSP attach' })
    -- Remove the old on_attach reference (hook now handles cleanup via extension lifecycle)
    self._lsp_attach_unsub = nil

    -- ── Comment suppression: suppress completion in comments/strings ──
    ctx:hook('TextChangedI', function()
        if _in_comment_or_string() and keys:popup_visible() then
            -- Dismiss the popup when we detect we're in a comment
            keys:feed(keys:termcodes('<C-e>'), 'n')
        end
    end)

    -- ── Ghost text: show preview on CompleteChanged ──
    ctx:hook('CompleteChanged', function()
        _show_ghost_text(self_ref)

        -- Show documentation popup for non-LSP items
        -- (LSP items use Neovim's built-in completionItem/resolve)
        local item = vim.v.event and vim.v.event.completed_item
        if item and vim.tbl_get(item, 'user_data', 'source') then
            _show_source_doc(self_ref, item)
        else
            _close_doc_popup(self_ref)
        end
    end)

    -- ── Clear ghost text, apply additionalTextEdits, fire IDECompletionAccepted ──
    ctx:hook('CompleteDone', function()
        _clear_ghost_text(self_ref)
        _close_doc_popup(self_ref)
        local item = vim.v.event and vim.v.event.completed_item
        if not item or not item.word or item.word == '' then return end

        -- Apply additionalTextEdits (e.g., auto-import) from LSP (#780).
        -- Note (#997): edit positions may be stale if the user typed between popup appearance
        -- and acceptance. apply_text_edits uses the positions as-is; pcall logs on failure.
        local lsp_item = item.user_data
        if type(lsp_item) == 'table' and lsp_item.additionalTextEdits then
            local clients = vim.lsp.get_clients({ bufnr = vim.api.nvim_get_current_buf() })
            local encoding = clients[1] and clients[1].offset_encoding or 'utf-16'
            local ok, err = pcall(vim.lsp.util.apply_text_edits,
                lsp_item.additionalTextEdits,
                vim.api.nvim_get_current_buf(),
                encoding)
            if not ok then
                IDE.ui:debug('additionalTextEdits failed: ' .. tostring(err))
            end
        end

        -- Fire IDECompletionAccepted with structured source (#801, #1004).
        -- item.menu is the display string (may contain icons/whitespace).
        -- Use user_data.source when available (our completefunc sets 'buffer'/'path'),
        -- fall back to item.menu for LSP completions.
        local ud = item.user_data
        local structured_source = (type(ud) == 'table' and ud.source) or item.menu or ''
        pcall(vim.api.nvim_exec_autocmds, 'User', {
            pattern = 'IDECompletionAccepted',
            data = { word = item.word, kind = item.kind or '', source = structured_source },
            modeline = false,
        })
    end)

    -- ── Clear ghost text on InsertLeave ──
    ctx:hook('InsertLeave', function()
        _clear_ghost_text(self_ref)
        _close_doc_popup(self_ref)
    end)

    -- ── Confirm completion with Enter ──
    ctx:keymap('i', '<CR>', function()
        if keys:popup_visible() then
            return keys:termcodes('<C-y>')
        end
        return keys:termcodes('<CR>')
    end, { desc = 'Confirm completion', expr = true })

    -- ── Toggle/trigger completion with Ctrl+Space ──
    ctx:keymap('i', '<C-Space>', function()
        if keys:popup_visible() then
            return keys:termcodes('<C-e>')
        end

        -- Suppress in comments/strings
        if _in_comment_or_string() then
            return ''
        end

        -- Try LSP completion first
        local buf = Buffer.current()
        if buf:is_normal() and buf:lsp():is_attached() then
            buf:lsp():trigger_completion()
            return ''
        end

        -- Fallback: trigger buffer + path completion via completefunc
        buf:set_option('completefunc', 'v:lua.IDE_completefunc')
        return keys:termcodes('<C-x><C-u>')
    end, { desc = 'Trigger completion', expr = true })

    -- Register global completefunc
    _G.IDE_completefunc = _completefunc

    -- ── Navigate completion with Tab/S-Tab — Tab also accepts ghost text (#785) ──
    ctx:keymap('i', '<Tab>', function()
        if keys:popup_visible() then
            return keys:termcodes('<C-n>')
        end
        -- Accept AI ghost text if it's visible (supermaven suggestion)
        if IDE.config:is_enabled('auto_ai') then
            local ok, api = pcall(require, 'supermaven-nvim.completion_preview')
            if ok and api then
                -- Check if there's an active ghost text suggestion (#1107 — use Buffer abstraction)
                local buf = Buffer.current()
                if buf and buf:is_valid() then
                    local marks = buf:get_extmarks(self._ghost_ns, 0, -1, { details = true })
                    if #marks > 0 then
                        -- Accept the suggestion by calling supermaven's accept
                        pcall(api.on_accept_suggestion)
                        return keys:termcodes('')  -- consume the Tab
                    end
                end
            end
        end
        return keys:termcodes('<Tab>')
    end, { desc = 'Next completion / Accept AI suggestion', expr = true })

    ctx:keymap('i', '<S-Tab>', function()
        if keys:popup_visible() then
            return keys:termcodes('<C-p>')
        end
        return keys:termcodes('<S-Tab>')
    end, { desc = 'Previous completion', expr = true })

    -- ── Scroll docs in popup with C-b/C-f ──
    ctx:keymap('i', '<C-b>', function()
        if keys:popup_visible() then
            local winid = _preview_window_id()
            if winid and winid > 0 then
                local pwin = Window.get(winid)
                if pwin and pwin:is_valid() then
                    pwin:exec_normal('4k')
                end
            end
            return ''
        end
        return keys:termcodes('<C-b>')
    end, { desc = 'Scroll docs up', expr = true })

    ctx:keymap('i', '<C-f>', function()
        if keys:popup_visible() then
            local winid = _preview_window_id()
            if winid and winid > 0 then
                local pwin = Window.get(winid)
                if pwin and pwin:is_valid() then
                    pwin:exec_normal('4j')
                end
            end
            return ''
        end
        return keys:termcodes('<C-f>')
    end, { desc = 'Scroll docs down', expr = true })

    -- ── Buffer + path completion trigger on TextChangedI ──
    -- When LSP popup is NOT visible and user types a path separator,
    -- trigger path completion automatically.
    ctx:hook('TextChangedI', function()
        -- Don't interfere with active LSP completion
        if keys:popup_visible() then return end

        -- Suppress in comments/strings
        if _in_comment_or_string() then return end

        local buf = Buffer.current()
        local cursor = buf and buf:cursor()
        local col = cursor and (cursor.col - 1) or 0
        local line = buf and buf:line(cursor.row) or ''
        local line_to_cursor = line:sub(1, col)

        -- Auto-trigger path completion when typing after / — debounced (#792)
        -- Timer.defer (single tick) could queue multiple <C-x><C-u> on rapid input.
        -- Use a cancellable delay so only the last trigger fires.
        if line_to_cursor:match('[/]$') then
            local path_prefix = _extract_path_prefix(line_to_cursor)
            if path_prefix then
                buf:set_option('completefunc', 'v:lua.IDE_completefunc')
                if self._path_trigger_timer then
                    self._path_trigger_timer:stop()
                end
                self._path_trigger_timer = Timer.delay(80, function()
                    self._path_trigger_timer = nil
                    if IDE.keys:current_mode() == 'i' and not keys:popup_visible() then
                        keys:feed(keys:termcodes('<C-x><C-u>'), 'n')
                    end
                end)
            end
        end
    end)

    -- ── Register action ──
    ctx:action('editor.completion', 'Trigger completion', function(action_ctx)
        if _in_comment_or_string() then return end
        if action_ctx.buf:is_normal() then
            action_ctx.buf:lsp():trigger_completion()
        end
    end)

    ctx:action('editor.completion.buffer', 'Trigger buffer completion', function()
        Buffer.current():set_option('completefunc', 'v:lua.IDE_completefunc')
        keys:feed(keys:termcodes('<C-x><C-u>'), 'n')
    end)
end

function Completion:on_unregister()
    -- Stop any pending path-trigger timer so it doesn't fire after extension tears down (#1124)
    if self._path_trigger_timer then
        self._path_trigger_timer:stop()
        self._path_trigger_timer = nil
    end
    if self._lsp_attach_unsub then
        self._lsp_attach_unsub()
        self._lsp_attach_unsub = nil
    end
    _clear_ghost_text(self)
    _close_doc_popup(self)
    _G.IDE_completefunc = nil
end

---@return string
function Completion:__tostring()
    return 'Completion()'
end

return Completion
