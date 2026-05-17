-- CmdlinePopup Extension: floating command line popup.
-- Replaces the default bottom-of-screen cmdline with a floating popup
-- near the top-center of the editor, similar to noice.nvim's cmdline UI.
-- Uses vim.ui_attach() with ext_cmdline to intercept cmdline rendering.

local Extension = require 'ide.Extension'
local Buffer = require 'ide.Buffer'
local Window = require 'ide.Window'
local Timer = require 'ide.Timer'

local CmdlinePopup = Class('CmdlinePopup', Extension)

function CmdlinePopup:init()
    Extension.init(self, 'CmdlinePopup')
    self._ns = nil
    self._buf = nil
    self._win = nil
    self._cursor_ns = nil
end

-- ── Prompt icons ────────────────────────────────────────────────

local PROMPT_ICONS = {
    [':'] = { icon = ' ', hl = 'IDECmdlinePromptCmd' },
    ['/'] = { icon = ' ', hl = 'IDECmdlinePromptSearch' },
    ['?'] = { icon = ' ', hl = 'IDECmdlinePromptSearch' },
    ['='] = { icon = ' ', hl = 'IDECmdlinePromptExpr' },
}

local POPUP_WIDTH = 60
local POPUP_ROW = 2 -- rows from top of editor

-- ── Float lifecycle ─────────────────────────────────────────────

function CmdlinePopup:_ensure_buf()
    if self._buf and self._buf:is_valid() then return end
    self._buf = Buffer.create({ listed = false, scratch = true })
    self._buf:set_option('bufhidden', 'hide')
    self._buf:set_option('buftype', 'nofile')
end

function CmdlinePopup:_open_float(width)
    self:_ensure_buf()
    local ew = Window.editor_width()
    local w = math.min(width, ew - 4)
    local col = math.floor((ew - w) / 2)

    local config = {
        relative = 'editor',
        row = POPUP_ROW,
        col = col,
        width = w,
        height = 1,
        border = 'rounded',
        style = 'minimal',
        zindex = 500, -- must be above FramedWindow (50) and all panels
        focusable = false,
    }

    if self._win and self._win:is_valid() then
        -- Update existing window position/size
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
end

function CmdlinePopup:_close_float()
    if self._win and self._win:is_valid() then
        self._win:close(true)
    end
    self._win = nil
end

-- ── Rendering ───────────────────────────────────────────────────

--- Build the display line from cmdline content chunks.
---@param firstc string  -- ':' '/' '?' '=' or ''
---@param prompt string  -- input() prompt text
---@param content table  -- list of [attrs, text] chunks
---@param indent number  -- indentation spaces
---@return string line, table[] highlights  -- [{hl, col_start, col_end}]
function CmdlinePopup:_build_line(firstc, prompt, content, indent)
    local parts = {}
    local hls = {}
    local col = 0

    -- Prompt icon or firstc character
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

    -- Indentation
    if indent and indent > 0 then
        local spaces = string.rep(' ', indent)
        parts[#parts + 1] = spaces
        col = col + #spaces
    end

    -- Content chunks
    for _, chunk in ipairs(content) do
        local text = chunk[2] or ''
        if text ~= '' then
            parts[#parts + 1] = text
            -- chunk[1] is attrs dict (highlight attributes from Neovim)
            -- We render content with default cmdline text highlight
            hls[#hls + 1] = { hl = 'IDECmdlineText', col_start = col, col_end = col + #text }
            col = col + #text
        end
    end

    return table.concat(parts), hls
end

--- Render the cmdline content into the floating window.
---@param content table
---@param pos number     -- cursor position in cmdline text
---@param firstc string
---@param prompt string
---@param indent number
function CmdlinePopup:_render(content, pos, firstc, prompt, indent)
    local line, hls = self:_build_line(firstc, prompt, content, indent)

    -- Calculate prefix length for cursor positioning
    local prompt_info = PROMPT_ICONS[firstc]
    local prefix_len
    if prompt and prompt ~= '' then
        prefix_len = #prompt + 1
    elseif prompt_info then
        prefix_len = #prompt_info.icon + 1
    elseif firstc ~= '' then
        prefix_len = #firstc + 1
    else
        prefix_len = 0
    end

    local indent_len = (indent and indent > 0) and indent or 0

    -- Size the float to fit content (with padding)
    local display_width = math.max(POPUP_WIDTH, vim.api.nvim_strwidth(line) + 4)
    self:_open_float(display_width)

    if not self._buf or not self._buf:is_valid() then return end

    -- Write the line
    self._buf:set_option('modifiable', true)
    self._buf:set_lines(0, -1, { ' ' .. line .. ' ' })
    self._buf:set_option('modifiable', false)

    -- Apply highlights (offset by 1 for leading space padding)
    self._buf:clear_extmarks(self._cursor_ns)
    for _, h in ipairs(hls) do
        self._buf:set_extmark(self._cursor_ns, 0, h.col_start + 1, {
            end_col = h.col_end + 1,
            hl_group = h.hl,
        })
    end

    -- Show cursor position as a highlight
    local cursor_col = prefix_len + indent_len + pos + 1 -- +1 for leading space
    local line_text = (self._buf:lines(0, 1) or {})[1] or ''
    if cursor_col >= 0 and cursor_col < #line_text then
        self._buf:set_extmark(self._cursor_ns, 0, cursor_col, {
            end_col = cursor_col + 1,
            hl_group = 'IDECmdlineCursor',
        })
    end
end

--- Update only cursor position (called on cmdline_pos events).
---@param pos number
---@param firstc string
---@param prompt string
---@param indent number
function CmdlinePopup:_update_cursor(pos, firstc, prompt, indent)
    if not self._buf or not self._buf:is_valid() then return end
    if not self._win or not self._win:is_valid() then return end

    local prompt_info = PROMPT_ICONS[firstc]
    local prefix_len
    if prompt and prompt ~= '' then
        prefix_len = #prompt + 1
    elseif prompt_info then
        prefix_len = #prompt_info.icon + 1
    elseif firstc ~= '' then
        prefix_len = #firstc + 1
    else
        prefix_len = 0
    end

    local indent_len = (indent and indent > 0) and indent or 0
    local cursor_col = prefix_len + indent_len + pos + 1

    -- Clear old cursor extmarks and add new one
    local line_text = (self._buf:lines(0, 1) or {})[1] or ''

    -- Remove only cursor marks (re-add all)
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
end

-- ── Extension lifecycle ─────────────────────────────────────────

function CmdlinePopup:on_register(ctx)
    self._ns = Buffer.create_namespace('ide_cmdline_popup')
    self._cursor_ns = Buffer.create_namespace('ide_cmdline_cursor')

    -- Track current cmdline state per level for cursor updates
    local state = {} -- level -> { firstc, prompt, indent, content }

    -- Define highlight groups matching TurboVision palette
    ctx:highlight('IDECmdlineNormal',       { bg = '#1e2030', fg = '#c0caf5' })
    ctx:highlight('IDECmdlineBorder',       { fg = '#3b4261', bg = '#1e2030' })
    ctx:highlight('IDECmdlineText',         { fg = '#c0caf5' })
    ctx:highlight('IDECmdlinePromptCmd',    { fg = '#ff9e64', bold = true })
    ctx:highlight('IDECmdlinePromptSearch', { fg = '#7dcfff', bold = true })
    ctx:highlight('IDECmdlinePromptExpr',   { fg = '#bb9af7', bold = true })
    ctx:highlight('IDECmdlineCursor',       { bg = '#c0caf5', fg = '#1e2030' })

    local self_ref = self

    vim.ui_attach(self._ns, { ext_cmdline = true }, function(event, ...)
        if event == 'cmdline_show' then
            local content, pos, firstc, prompt, indent, level = ...
            state[level] = {
                firstc = firstc,
                prompt = prompt or '',
                indent = indent or 0,
                content = content,
            }
            -- Must schedule: ui_attach callback runs in api-fast context
            vim.schedule(function()
                if self_ref._enabled ~= false then
                    self_ref:_render(content, pos, firstc, prompt or '', indent or 0)
                    vim.cmd('redraw')
                end
            end)
            return true

        elseif event == 'cmdline_pos' then
            local pos, level = ...
            local s = state[level]
            if s then
                vim.schedule(function()
                    if self_ref._enabled ~= false then
                        self_ref:_update_cursor(pos, s.firstc, s.prompt, s.indent)
                        vim.cmd('redraw')
                    end
                end)
            end
            return true

        elseif event == 'cmdline_hide' then
            local level = ...
            state[level] = nil
            vim.schedule(function()
                self_ref:_close_float()
            end)
            return true

        elseif event == 'cmdline_special_char' then
            return true

        elseif event == 'cmdline_block_show' then
            return false

        elseif event == 'cmdline_block_append' then
            return false

        elseif event == 'cmdline_block_hide' then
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
