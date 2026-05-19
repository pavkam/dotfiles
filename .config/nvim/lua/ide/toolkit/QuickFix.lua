-- QuickFix: beautiful floating quickfix replacement.
-- Replaces the built-in quickfix window with a rich floating panel
-- that shows diagnostics, search results, etc. with syntax highlighting.

local Panel = require 'ide.toolkit.Panel'
local Buffer = require 'ide.Buffer'
local Window = require 'ide.Window'
local Position = require 'ide.Position'
local Text = require 'ide.Text'
local Timer = require 'ide.Timer'

-- Concentrated raw-call helpers for APIs without IDE abstractions yet.
local function _get_qflist() return vim.fn.getqflist() end
local function _set_qflist(items, action, what) vim.fn.setqflist(items, action, what) end
local function _get_diagnostics(bufnr) return vim.diagnostic.get(bufnr) end
local function _input(opts) return vim.fn.input(opts) end
local function _match_filetype(opts) return vim.filetype.match(opts) end
local function _strwidth(s) return Text:display_width(s) end
local function _set_current_buf(bufnr) Window.current():set_buffer(Buffer.get(bufnr)) end

local QuickFixUI = Class('QuickFixUI', Panel)

function QuickFixUI:init(opts)
    opts = opts or {}
    Panel.init(self, {
        title = opts.title or ' Quick Fix',
        width = opts.width or 0.7,
        height = opts.height or 0.4,
        enter = true,
    })
    self._items = {}
    self._all_items = {}  -- unfiltered list (for filter restore)
    self._selected = 1
    self._on_jump = opts.on_jump
    self._preview_win = nil  ---@type Window|nil
    self._preview_buf = nil  ---@type Buffer|nil
    self._selections = {}    -- set of selected indices (1-based)
    self._filter_pattern = nil  ---@type string|nil
end

--- Load items from vim's quickfix list.
---@return QuickFixUI
function QuickFixUI:from_qflist()
    self._source = 'qflist'  -- track source so _delete_selected doesn't write to qflist from diagnostics (#848)
    local qf = _get_qflist()
    self._items = {}
    for _, item in ipairs(qf) do
        local fname = ''
        if item.bufnr and item.bufnr > 0 then
            local buf = Buffer.get(item.bufnr)
            if buf then
                local path = buf:path()
                fname = path and IDE.fs:display(path) or ''
            end
        end
        self._items[#self._items + 1] = {
            filename = fname,
            lnum = item.lnum,
            col = item.col,
            text = vim.trim(item.text or ''),
            type = item.type or '',
            bufnr = item.bufnr,
            severity = item.type == 'E' and 'Error'
                or item.type == 'W' and 'Warn'
                or 'Info',
        }
    end
    self._all_items = vim.deepcopy(self._items)
    self._filter_pattern = nil
    self._selections = {}
    return self
end

--- Load items from diagnostics.
---@param bufnr integer|nil # nil for all buffers
---@return QuickFixUI
function QuickFixUI:from_diagnostics(bufnr)
    self._source = 'diagnostics'  -- guard: _delete_selected must not write qflist (#848)
    local diags = _get_diagnostics(bufnr)
    self._items = {}
    local sev_names = { 'Error', 'Warn', 'Info', 'Hint' }
    for _, d in ipairs(diags) do
        local fname = ''
        if d.bufnr then
            local buf = Buffer.get(d.bufnr)
            if buf then
                local path = buf:path()
                fname = path and IDE.fs:display(path) or ''
            end
        end
        self._items[#self._items + 1] = {
            filename = fname,
            lnum = d.lnum + 1,
            col = d.col + 1,
            text = d.message,
            severity = sev_names[d.severity] or 'Info',
            bufnr = d.bufnr,
        }
    end
    self._all_items = vim.deepcopy(self._items)
    self._filter_pattern = nil
    self._selections = {}
    return self
end

--- Sync the window cursor to the currently selected item.
function QuickFixUI:_sync_cursor()
    local win = self:window()
    if win and win:is_valid() then
        pcall(function() win:set_cursor(Position(self._selected, 1)) end)
    end
end

function QuickFixUI:_on_mount()
    self:_render()

    -- Navigation
    self:map('n', 'j', function()
        self._selected = math.min(self._selected + 1, #self._items)
        self:_sync_cursor()
        self:_preview()
    end)
    self:map('n', 'k', function()
        self._selected = math.max(self._selected - 1, 1)
        self:_sync_cursor()
        self:_preview()
    end)

    -- Jump to item — synchronous after hide(), no Timer.defer needed (#1047).
    -- hide() restores focus to the previous window synchronously; Window.current()
    -- in _jump() then sees the correct target window.
    self:map('n', '<CR>', function()
        local item = self._items[self._selected]
        if item then
            self:hide()
            self:_jump(item)
        end
    end)

    -- Open in split
    self:map('n', 's', function()
        local item = self._items[self._selected]
        if item then
            self:hide()
            Window.current():split('horizontal')
            self:_jump(item)
        end
    end)

    -- Open in vsplit
    self:map('n', 'v', function()
        local item = self._items[self._selected]
        if item then
            self:hide()
            Window.current():split('vertical')
            self:_jump(item)
        end
    end)

    -- Filter by pattern
    self:map('n', '/', function()
        self:_prompt_filter()
    end)

    -- Clear filter
    self:map('n', '<C-u>', function()
        self:_apply_filter(nil)
    end)

    -- History navigation
    self:map('n', '<', function()
        self:_history_older()
    end)
    self:map('n', '>', function()
        self:_history_newer()
    end)

    -- Multi-select
    self:map('n', '<Tab>', function()
        self:_toggle_selection()
    end)

    -- Batch delete selected (or current)
    self:map('n', 'dd', function()
        self:_delete_selected()
    end)

    -- Show initial preview
    if #self._items > 0 then
        self:_preview()
    end
end

function QuickFixUI:_jump(item)
    if item.bufnr then
        local buf = Buffer.get(item.bufnr)
        if buf then
            _set_current_buf(buf:id())
        elseif item.filename and item.filename ~= '' then
            Buffer.open(item.filename)
        end
    elseif item.filename and item.filename ~= '' then
        Buffer.open(item.filename)
    end
    if item.lnum and item.lnum > 0 then
        local win = Window.current()
        pcall(function() win:set_cursor(Position(item.lnum, item.col or 1)) end)
        win:center_cursor()
    end
    if self._on_jump then self._on_jump(item) end
end

--- Close the preview floating window if open.
function QuickFixUI:_close_preview()
    if self._preview_win and self._preview_win:is_valid() then
        self._preview_win:close(true)
    end
    if self._preview_buf and self._preview_buf:is_valid() then
        self._preview_buf:close(true)
    end
    self._preview_win = nil
    self._preview_buf = nil
end

--- Show a preview of the file at the selected quickfix item's location.
function QuickFixUI:_preview()
    self:_close_preview()

    local item = self._items[self._selected]
    if not item then return end

    -- Resolve the file path via Buffer abstraction
    local filepath = nil
    if item.bufnr and item.bufnr > 0 then
        local buf = Buffer.get(item.bufnr)
        if buf then filepath = buf:path() end
    end
    if not filepath and item.filename and item.filename ~= '' then
        filepath = IDE.fs:absolute(item.filename)
    end
    if not filepath or filepath == '' then return end

    -- Read file lines: prefer loaded buffer, fall back to filesystem
    local lines = {}
    if item.bufnr and item.bufnr > 0 then
        local buf = Buffer.get(item.bufnr)
        if buf and buf:is_loaded() then
            lines = buf:lines()
        end
    end
    if #lines == 0 then
        local read_lines = IDE.fs:read_lines(filepath)
        if read_lines then lines = read_lines end
    end
    if #lines == 0 then return end

    -- Determine preview window position (to the right of the quickfix panel)
    local qf_win = self:window()
    if not qf_win then return end
    local qf_config = qf_win:config()
    local qf_w = qf_config.width or 60
    local qf_h = qf_config.height or 20
    local qf_row = qf_config.row
    local qf_col = qf_config.col

    -- Resolve row/col (may be table with val field in newer Neovim)
    local row_val = type(qf_row) == 'table' and (qf_row[false] or qf_row.val or 0) or (qf_row or 0)
    local col_val = type(qf_col) == 'table' and (qf_col[false] or qf_col.val or 0) or (qf_col or 0)

    local ew = Window.editor_width()
    local preview_w = math.min(60, ew - qf_w - col_val - 4)
    if preview_w < 20 then return end  -- not enough space for preview

    local preview_h = math.min(qf_h, 20)

    -- Create preview buffer
    self._preview_buf = Buffer.create({ listed = false, scratch = true })
    self._preview_buf:set_option('modifiable', true)
    self._preview_buf:set_lines(0, -1, lines)
    self._preview_buf:set_option('modifiable', false)
    self._preview_buf:set_option('bufhidden', 'wipe')

    -- Set filetype for syntax highlighting
    local ext = IDE.fs:extension(filepath)
    if ext ~= '' then
        local ft = _match_filetype({ filename = filepath, buf = self._preview_buf:id() })
        if ft then
            self._preview_buf:set_option('filetype', ft)
        end
    end

    -- Open preview float to the right of the quickfix panel
    self._preview_win = Window.open_float(self._preview_buf, {
        relative = 'editor',
        row = row_val,
        col = col_val + qf_w + 2,
        width = preview_w,
        height = preview_h,
        border = 'rounded',
        style = 'minimal',
        zindex = (self._zindex or 50) + 1,
        enter = false,
    })

    self._preview_win:set_option('winblend', self._winblend or 0)
    self._preview_win:set_option('cursorline', true)
    self._preview_win:set_option('number', true)
    self._preview_win:set_option('relativenumber', false)
    self._preview_win:set_option('signcolumn', 'no')
    self._preview_win:set_option('wrap', false)
    self._preview_win:set_option('winfixbuf', true)
    self._preview_win:set_option('winhighlight',
        'NormalFloat:IDEPanelNormal,FloatBorder:IDEPanelBorder,CursorLine:Visual')

    -- Scroll to the matching line
    local target_line = item.lnum or 1
    if target_line > 0 and target_line <= #lines then
        self._preview_win:set_cursor(Position(target_line, item.col or 1))
        self._preview_win:center_cursor()
    end

    -- Update title with filename
    local short_name = IDE.fs:basename(filepath)
    self._preview_win:update_config({
        relative = 'editor',
        row = row_val,
        col = col_val + qf_w + 2,
        width = preview_w,
        height = preview_h,
        title = ' ' .. short_name .. ' ',
        title_pos = 'center',
    })
end

--- Function component for quickfix item list rendering.
local function QuickFixView(props)
    local items = props.items or {}
    local selections = props.selections or {}
    local filter_pattern = props.filter_pattern
    local width = props.width or 80

    local sev_hl = {
        Error = 'DiagnosticError', Warn = 'DiagnosticWarn',
        Info = 'DiagnosticInfo', Hint = 'DiagnosticHint',
    }
    local sev_icon = {
        Error = ' ', Warn = ' ', Info = ' ', Hint = '󰌵 ',
    }

    local children = {}

    if #items == 0 then
        local msg = filter_pattern
            and ('No items matching: ' .. filter_pattern)
            or 'No items'
        children[#children + 1] = { type = 'text', text = '  ' .. msg, hl = 'Comment' }
        return children
    end

    for i, item in ipairs(items) do
        local hl = sev_hl[item.severity] or 'Normal'
        local parts = {}

        -- Selection marker
        if selections[i] then
            parts[#parts + 1] = '▌ '
        end

        -- Severity icon + filename + location + message
        local icon = sev_icon[item.severity] or '  '
        local fname = item.filename or ''
        if #fname > 40 then fname = '…' .. fname:sub(-39) end
        local loc = ''
        if item.lnum and item.lnum > 0 then
            loc = ':' .. item.lnum
            if item.col and item.col > 0 then loc = loc .. ':' .. item.col end
        end
        local text = (item.text or ''):gsub('\n', ' ')
        local prefix = table.concat(parts) .. icon .. fname .. loc .. '  │ '
        local max_text = width - _strwidth(prefix)
        if #text > max_text then text = text:sub(1, math.max(0, max_text - 1)) .. '…' end

        children[#children + 1] = {
            type = 'row',
            children = {
                { type = 'text', text = table.concat(parts), hl = selections[i] and 'WarningMsg' or nil },
                { type = 'text', text = icon, hl = hl },
                { type = 'text', text = fname, hl = 'Directory' },
                { type = 'text', text = loc, hl = 'LineNr' },
                { type = 'text', text = '  │ ', hl = 'Comment' },
                { type = 'text', text = text, hl = hl },
            },
        }
    end

    return children
end

function QuickFixUI:_render()
    local buf = self:buffer()
    if not buf or not buf:is_valid() then return end
    local C = require 'ide.toolkit.component'

    if self._qf_component then
        C.update(self._qf_component, {
            items = self._items,
            selections = self._selections,
            filter_pattern = self._filter_pattern,
            width = self._current_width or 80,
        })
    else
        self._qf_component = C.mount(QuickFixView, {
            items = self._items,
            selections = self._selections,
            filter_pattern = self._filter_pattern,
            width = self._current_width or 80,
        }, buf, self._win)
    end

    -- Update title with filter and selection info
    self:_update_title()
end

--- Update the panel title to reflect filter and selection state.
function QuickFixUI:_update_title()
    local win = self:window()
    if not win or not win:is_valid() then return end

    local parts = { ' Quick Fix' }
    local count = #self._items
    local total = #self._all_items

    if self._filter_pattern then
        parts[#parts + 1] = string.format(' [filter: %s — %d/%d]', self._filter_pattern, count, total)
    else
        parts[#parts + 1] = string.format(' [%d]', count)
    end

    local sel_count = vim.tbl_count(self._selections)
    if sel_count > 0 then
        parts[#parts + 1] = string.format(' (%d selected)', sel_count)
    end

    local title = table.concat(parts)
    pcall(function()
        local config = win:config()
        config.title = ' ' .. title .. ' '
        config.title_pos = 'center'
        win:update_config(config)
    end)
end

--- Override hide to also close the preview pane and reset state.
function QuickFixUI:hide()
    self:_close_preview()
    if self._qf_component then
        local C = require 'ide.toolkit.component'
        C.unmount(self._qf_component)
        self._qf_component = nil
    end
    self._selections = {}
    self._filter_pattern = nil
    Panel.hide(self)
end

--- Apply a text filter to the items list.
---@param pattern string|nil # nil to clear filter
function QuickFixUI:_apply_filter(pattern)
    self._filter_pattern = pattern
    self._selections = {}
    if not pattern or pattern == '' then
        self._items = vim.deepcopy(self._all_items)
        self._filter_pattern = nil
    else
        local pat = pattern:lower()
        self._items = {}
        for _, item in ipairs(self._all_items) do
            local haystack = ((item.filename or '') .. ' ' .. (item.text or '')):lower()
            if haystack:find(pat, 1, true) then
                self._items[#self._items + 1] = item
            end
        end
    end
    self._selected = math.min(self._selected, math.max(#self._items, 1))
    self:_render()
    if #self._items > 0 then
        self:_sync_cursor()
        self:_preview()
    else
        self:_close_preview()
    end
end

--- Prompt for a filter pattern.
function QuickFixUI:_prompt_filter()
    -- Temporarily restore cursor so input prompt works.
    -- Timer.defer is required here to exit the keymap callback context before
    -- vim.fn.input() blocks — otherwise the event loop stalls (#1053).
    -- Capture current_pattern at call time (not inside the deferred closure) so
    -- the default value is stable even if state changes before the prompt opens.
    local current_pattern = self._filter_pattern or ''
    IDE.ui:force_restore_cursor()
    Timer.defer(function()
        -- Guard: panel may have been closed between keymap press and deferred execution
        if not self:is_visible() then return end
        local ok, pattern = pcall(_input, {
            prompt = 'Filter: ',
            default = current_pattern,
        })
        -- Re-hide cursor
        if not self._show_cursor then
            IDE.ui:hide_cursor()
        end
        if ok and pattern ~= nil and self:is_visible() then
            self:_apply_filter(pattern)
        end
    end)
end

--- Toggle selection on the current item.
function QuickFixUI:_toggle_selection()
    if #self._items == 0 then return end
    if self._selections[self._selected] then
        self._selections[self._selected] = nil
    else
        self._selections[self._selected] = true
    end
    self:_render()
    -- Move down after toggling
    if self._selected < #self._items then
        self._selected = self._selected + 1
        self:_sync_cursor()
        self:_preview()
    end
end

--- Delete selected items (or current item if none selected) from the quickfix list.
function QuickFixUI:_delete_selected()
    if #self._items == 0 then return end

    local to_delete = {}
    if vim.tbl_count(self._selections) > 0 then
        for idx, _ in pairs(self._selections) do
            to_delete[idx] = true
        end
    else
        to_delete[self._selected] = true
    end

    -- Build new items list (both _items and _all_items)
    local new_items = {}
    local deleted_items = {}
    for i, item in ipairs(self._items) do
        if to_delete[i] then
            deleted_items[item] = true
        else
            new_items[#new_items + 1] = item
        end
    end

    -- Also remove from _all_items
    local new_all = {}
    for _, item in ipairs(self._all_items) do
        if not deleted_items[item] then
            new_all[#new_all + 1] = item
        end
    end

    self._items = new_items
    self._all_items = new_all
    self._selections = {}
    self._selected = math.min(self._selected, math.max(#self._items, 1))

    -- Update the underlying vim quickfix list ONLY when loaded from qflist (#848).
    -- When loaded from diagnostics, writing to qflist would corrupt unrelated entries.
    if self._source == 'qflist' then
        local qf_items = {}
        for _, item in ipairs(self._all_items) do
            qf_items[#qf_items + 1] = {
                bufnr = item.bufnr,
                lnum = item.lnum,
                col = item.col,
                text = item.text,
                type = item.type or '',
            }
        end
        _set_qflist({}, 'r', { items = qf_items })
    end

    if #self._items == 0 then
        self:hide()
        return
    end

    self:_render()
    self:_sync_cursor()
    self:_preview()
end

--- Navigate to an older quickfix list.
function QuickFixUI:_history_older()
    if IDE.quickfix:older() then
        self:from_qflist()
        self._selections = {}
        self._filter_pattern = nil
        self._selected = 1
        self:_render()
        self:_sync_cursor()
        self:_preview()
    end
end

--- Navigate to a newer quickfix list.
function QuickFixUI:_history_newer()
    if IDE.quickfix:newer() then
        self:from_qflist()
        self._selections = {}
        self._filter_pattern = nil
        self._selected = 1
        self:_render()
        self:_sync_cursor()
        self:_preview()
    end
end

--- Show count in title.
---@return string
function QuickFixUI:__tostring()
    return string.format('QuickFixUI(%d items, %s)',
        #self._items,
        self:is_visible() and 'visible' or 'hidden')
end

return QuickFixUI
