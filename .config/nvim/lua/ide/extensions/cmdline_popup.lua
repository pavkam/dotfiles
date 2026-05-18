-- CmdlinePopup Extension: TurboVision-style floating command line.
-- Replaces the bottom-of-screen cmdline with a centered floating popup
-- inspired by noice.nvim. Shows wildmenu completions inline.
-- Uses vim.ui_attach() with ext_cmdline + ext_popupmenu.

local Extension = require 'ide.Extension'
local Buffer = require 'ide.Buffer'
local Window = require 'ide.Window'
local Timer = require 'ide.Timer'
local Shadow = require 'ide.toolkit.Shadow'

local CmdlinePopup = Class('CmdlinePopup', Extension)

function CmdlinePopup:init()
    Extension.init(self, 'CmdlinePopup')
    self._ns = nil
    self._buf = nil
    self._win = nil
    self._cursor_ns = nil
    self._shadow = nil
    self._pum_items = nil
    self._pum_selected = -1
    self._pum_scroll = 0
    self._last_state = nil
end

-- ── Prompt icons ────────────────────────────────────────────────

local PROMPT_ICONS = {
    [':'] = { icon = ' ', hl = 'IDECmdlinePromptCmd' },
    ['/'] = { icon = ' ', hl = 'IDECmdlinePromptSearch' },
    ['?'] = { icon = ' ', hl = 'IDECmdlinePromptSearch' },
    ['='] = { icon = ' ', hl = 'IDECmdlinePromptExpr' },
}

local WIDTH_FRACTION = 0.75
local VERTICAL_OFFSET = 0.28
local MAX_PUM_VISIBLE = 12
local TV_BORDER = {
    { '╔', 'IDECmdlineBorder' }, { '═', 'IDECmdlineBorder' },
    { '╗', 'IDECmdlineBorder' }, { '║', 'IDECmdlineBorder' },
    { '╝', 'IDECmdlineBorder' }, { '═', 'IDECmdlineBorder' },
    { '╚', 'IDECmdlineBorder' }, { '║', 'IDECmdlineBorder' },
}

-- ── Float lifecycle ─────────────────────────────────────────────

function CmdlinePopup:_ensure_buf()
    if self._buf and self._buf:is_valid() then return end
    self._buf = Buffer.create({ listed = false, scratch = true })
    self._buf:set_option('bufhidden', 'hide')
    self._buf:set_option('buftype', 'nofile')
end

function CmdlinePopup:_open_float(height)
    self:_ensure_buf()
    local ew = Window.editor_width()
    local eh = Window.editor_height()
    local w = math.max(40, math.floor(ew * WIDTH_FRACTION))
    local col = math.floor((ew - w) / 2)
    local row = math.floor(eh * VERTICAL_OFFSET)
    local h = height or 1

    local config = {
        relative = 'editor',
        row = row,
        col = col,
        width = w,
        height = h,
        border = TV_BORDER,
        style = 'minimal',
        zindex = 500,
        focusable = false,
    }

    if self._win and self._win:is_valid() then
        self._win:update_config(config)
    else
        self._win = Window.open_float(self._buf, config)
        self._win:set_option('number', false)
        self._win:set_option('relativenumber', false)
        self._win:set_option('signcolumn', 'no')
        self._win:set_option('wrap', false)
        self._win:set_option('cursorline', false)
        self._win:set_option('winhighlight',
            'Normal:IDECmdlineNormal,FloatBorder:IDECmdlineBorder')
    end

    -- Manage shadow
    if self._shadow then self._shadow:close() end
    self._shadow = Shadow.for_float(row, col, w + 2, h + 2, 499)
end

function CmdlinePopup:_close_float()
    if self._win and self._win:is_valid() then
        self._win:close(true)
    end
    self._win = nil
    if self._shadow then
        self._shadow:close()
        self._shadow = nil
    end
    self._pum_items = nil
    self._pum_selected = -1
    self._pum_scroll = 0
    self._last_state = nil
    IDE.ui:redraw()
end

-- ── Prefix length helper ───────────────────────────────────────

local function calc_prefix_len(firstc, prompt)
    local prompt_info = PROMPT_ICONS[firstc]
    if prompt and prompt ~= '' then
        return #prompt + 1
    elseif prompt_info then
        return #prompt_info.icon + 1
    elseif firstc ~= '' then
        return #firstc + 1
    end
    return 0
end

-- ── Rendering ───────────────────────────────────────────────────

function CmdlinePopup:_build_line(firstc, prompt, content, indent)
    local parts = {}
    local hls = {}
    local col = 0

    local prompt_info = PROMPT_ICONS[firstc]
    local prefix
    if prompt and prompt ~= '' then
        prefix = prompt .. ' '
    elseif prompt_info then
        prefix = prompt_info.icon .. ' '
    elseif firstc ~= '' then
        prefix = firstc .. ' '
    else
        prefix = ''
    end

    if prefix ~= '' then
        parts[#parts + 1] = prefix
        local hl_group = (prompt_info and prompt_info.hl) or 'IDECmdlinePromptCmd'
        hls[#hls + 1] = { hl = hl_group, col_start = col, col_end = col + #prefix }
        col = col + #prefix
    end

    if indent and indent > 0 then
        local spaces = string.rep(' ', indent)
        parts[#parts + 1] = spaces
        col = col + #spaces
    end

    for _, chunk in ipairs(content) do
        local text = chunk[2] or ''
        if text ~= '' then
            parts[#parts + 1] = text
            hls[#hls + 1] = { hl = 'IDECmdlineText', col_start = col, col_end = col + #text }
            col = col + #text
        end
    end

    return table.concat(parts), hls
end

function CmdlinePopup:_render(content, pos, firstc, prompt, indent)
    self._last_state = { content = content, pos = pos, firstc = firstc, prompt = prompt, indent = indent }

    local line, hls = self:_build_line(firstc, prompt, content, indent)
    local prefix_len = calc_prefix_len(firstc, prompt)
    local indent_len = (indent and indent > 0) and indent or 0

    -- Calculate float dimensions
    local ew = Window.editor_width()
    local float_w = math.max(40, math.floor(ew * WIDTH_FRACTION))

    -- Build all buffer lines
    local lines = {}
    local all_hls = {}

    -- Line 1: cmdline text (padded to fill width)
    local padded = ' ' .. line .. string.rep(' ', math.max(0, float_w - vim.api.nvim_strwidth(line) - 2)) .. ' '
    lines[1] = padded

    -- Cmdline text highlights (offset by 1 for leading space)
    for _, h in ipairs(hls) do
        all_hls[#all_hls + 1] = { row = 0, col_start = h.col_start + 1, col_end = h.col_end + 1, hl = h.hl }
    end

    -- Cursor highlight
    local cursor_col = prefix_len + indent_len + pos + 1
    all_hls[#all_hls + 1] = { row = 0, col_start = cursor_col, col_end = cursor_col + 1, hl = 'IDECmdlineCursor', cursor = true }

    -- Completions
    local total_height = 1
    if self._pum_items and #self._pum_items > 0 then
        local items = self._pum_items
        local visible = math.min(#items, MAX_PUM_VISIBLE)
        self:_ensure_scroll_visible(self._pum_selected, #items)
        local scroll = self._pum_scroll

        -- Separator line
        lines[#lines + 1] = ' ' .. string.rep('─', float_w - 2) .. ' '
        all_hls[#all_hls + 1] = { row = 1, col_start = 0, col_end = #lines[2], hl = 'IDECmdlineSeparator' }

        -- Completion items
        for i = 0, visible - 1 do
            local idx = scroll + i
            if idx >= #items then break end
            local item = items[idx + 1]
            local word = type(item) == 'table' and (item[1] or '') or tostring(item)
            local kind = type(item) == 'table' and (item[2] or '') or ''
            local selected = (idx == self._pum_selected)
            local marker = selected and ' ▸ ' or '   '
            local kind_str = kind ~= '' and ('  ' .. kind) or ''
            local text_w = vim.api.nvim_strwidth(marker .. word .. kind_str)
            local pad = math.max(0, float_w - text_w - 1)
            local item_line = marker .. word .. string.rep(' ', pad) .. kind_str .. ' '
            -- Trim/pad to exact width
            if vim.api.nvim_strwidth(item_line) > float_w then
                item_line = string.sub(item_line, 1, float_w)
            elseif vim.api.nvim_strwidth(item_line) < float_w then
                item_line = item_line .. string.rep(' ', float_w - vim.api.nvim_strwidth(item_line))
            end
            local row_idx = #lines
            lines[#lines + 1] = item_line
            local hl_group = selected and 'IDECmdlineCompSelected' or 'IDECmdlineCompNormal'
            all_hls[#all_hls + 1] = { row = row_idx, col_start = 0, col_end = #item_line, hl = hl_group }
        end

        total_height = 1 + 1 + visible
    end

    -- Open/resize float
    self:_open_float(total_height)
    if not self._buf or not self._buf:is_valid() then return end

    -- Write buffer
    self._buf:set_option('modifiable', true)
    self._buf:set_lines(0, -1, lines)
    self._buf:set_option('modifiable', false)

    -- Apply highlights
    self._buf:clear_extmarks(self._cursor_ns)
    for _, h in ipairs(all_hls) do
        if h.row < #lines then
            local line_text = lines[h.row + 1] or ''
            local end_col = math.min(h.col_end, #line_text)
            local start_col = math.min(h.col_start, #line_text)
            if start_col < end_col then
                self._buf:set_extmark(self._cursor_ns, h.row, start_col, {
                    end_col = end_col,
                    hl_group = h.hl,
                })
            end
        end
    end

    -- cmdline runs inside a blocking event loop; we own the flush here.
    -- The orchestrator cannot drive this because cmdline_popup is not a Canvas component.
    IDE.ui:redraw()
end

function CmdlinePopup:_update_cursor(pos, firstc, prompt, indent)
    if not self._buf or not self._buf:is_valid() then return end
    if not self._win or not self._win:is_valid() then return end

    local prefix_len = calc_prefix_len(firstc, prompt)
    local indent_len = (indent and indent > 0) and indent or 0
    local cursor_col = prefix_len + indent_len + pos + 1
    local line_text = (self._buf:lines(0, 1) or {})[1] or ''

    local marks = self._buf:get_extmarks(self._cursor_ns, 0, -1, { details = true })
    for _, mark in ipairs(marks) do
        local details = mark[4]
        if details and details.hl_group == 'IDECmdlineCursor' then
            self._buf:del_extmark(self._cursor_ns, mark[1])
        end
    end

    if cursor_col >= 0 and cursor_col < #line_text then
        self._buf:set_extmark(self._cursor_ns, 0, cursor_col, {
            end_col = cursor_col + 1,
            hl_group = 'IDECmdlineCursor',
        })
    end
    IDE.ui:redraw()
end

-- ── Completion scroll ──────────────────────────────────────────

function CmdlinePopup:_ensure_scroll_visible(selected, total)
    if selected < 0 then return end
    if selected < self._pum_scroll then
        self._pum_scroll = selected
    elseif selected >= self._pum_scroll + MAX_PUM_VISIBLE then
        self._pum_scroll = selected - MAX_PUM_VISIBLE + 1
    end
end

-- ── Extension lifecycle ─────────────────────────────────────────

function CmdlinePopup:on_register(ctx)
    self._ns = Buffer.create_namespace('ide_cmdline_popup')
    self._cursor_ns = Buffer.create_namespace('ide_cmdline_cursor')

    local state = {}
    local self_ref = self

    -- Default highlights (overridden by turbovision_theme)
    ctx:highlight('IDECmdlineNormal',       { bg = '#1e2030', fg = '#c0caf5' })
    ctx:highlight('IDECmdlineBorder',       { bg = '#1e2030', fg = '#3b4261' })
    ctx:highlight('IDECmdlineText',         { fg = '#c0caf5' })
    ctx:highlight('IDECmdlinePromptCmd',    { fg = '#ff9e64', bold = true })
    ctx:highlight('IDECmdlinePromptSearch', { fg = '#7dcfff', bold = true })
    ctx:highlight('IDECmdlinePromptExpr',   { fg = '#bb9af7', bold = true })
    ctx:highlight('IDECmdlineCursor',       { bg = '#c0caf5', fg = '#1e2030' })
    ctx:highlight('IDECmdlineSeparator',    { fg = '#3b4261' })
    ctx:highlight('IDECmdlineCompNormal',   { bg = '#1e2030', fg = '#c0caf5' })
    ctx:highlight('IDECmdlineCompSelected', { bg = '#3b4261', fg = '#c0caf5', bold = true })

    vim.ui_attach(self._ns, { ext_cmdline = true, ext_popupmenu = true }, function(event, ...)
        if event == 'cmdline_show' then
            local content, pos, firstc, prompt, indent, level = ...
            state[level] = {
                firstc = firstc,
                prompt = prompt or '',
                indent = indent or 0,
                content = content,
            }
            Timer.defer(function()
                if self_ref._enabled ~= false then
                    self_ref:_render(content, pos, firstc, prompt or '', indent or 0)
                end
            end)
            return true

        elseif event == 'cmdline_pos' then
            local pos, level = ...
            local s = state[level]
            if s then
                Timer.defer(function()
                    if self_ref._enabled ~= false then
                        self_ref:_update_cursor(pos, s.firstc, s.prompt, s.indent)
                    end
                end)
            end
            return true

        elseif event == 'cmdline_hide' then
            local level = ...
            state[level] = nil
            Timer.defer(function()
                self_ref:_close_float()
            end)
            return true

        elseif event == 'cmdline_special_char' then
            return true

        elseif event == 'popupmenu_show' then
            local items, selected, _, _, grid = ...
            if grid == -1 then
                Timer.defer(function()
                    if self_ref._enabled ~= false then
                        self_ref._pum_items = items
                        self_ref._pum_selected = selected
                        self_ref._pum_scroll = 0
                        if self_ref._last_state then
                            local s = self_ref._last_state
                            self_ref:_render(s.content, s.pos, s.firstc, s.prompt, s.indent)
                        end
                    end
                end)
                return true
            end
            return false

        elseif event == 'popupmenu_select' then
            local selected = select(1, ...)
            Timer.defer(function()
                if self_ref._enabled ~= false and self_ref._pum_items then
                    self_ref._pum_selected = selected
                    if self_ref._last_state then
                        local s = self_ref._last_state
                        self_ref:_render(s.content, s.pos, s.firstc, s.prompt, s.indent)
                    end
                end
            end)
            if self_ref._pum_items then return true end
            return false

        elseif event == 'popupmenu_hide' then
            Timer.defer(function()
                self_ref._pum_items = nil
                self_ref._pum_selected = -1
                self_ref._pum_scroll = 0
                if self_ref._last_state then
                    local s = self_ref._last_state
                    self_ref:_render(s.content, s.pos, s.firstc, s.prompt, s.indent)
                end
            end)
            if self_ref._pum_items then return true end
            return false

        elseif event == 'cmdline_block_show' or event == 'cmdline_block_append' or event == 'cmdline_block_hide' then
            return false
        end
    end)
end

function CmdlinePopup:on_unregister()
    if self._ns then
        vim.ui_detach(self._ns)
    end
    self:_close_float()
    if self._buf and self._buf:is_valid() then
        self._buf:close(true)
    end
    self._buf = nil
    self._ns = nil
    self._cursor_ns = nil
end

return CmdlinePopup
