-- Dialog: TurboVision-style modal dialog with double-line borders,
-- title bar, shadow effect, and child widget layout.
-- All child widgets support &hotkey notation for keyboard accelerators.
-- Uses React-like hooks for internal state management (focus, rendering).

local Buffer = require 'ide.Buffer'
local Window = require 'ide.Window'
local Shadow = require 'ide.toolkit.Shadow'
local Mouse = require 'ide.Mouse'
local Timer = require 'ide.Timer'
local hooks = require 'ide.toolkit.hooks'
local C = require 'ide.toolkit.component'

local Dialog = Class('Dialog')

---@class DialogOpts
---@field title string
---@field width? integer
---@field height? integer
---@field on_close? fun()
---@field shadow? boolean

---@param opts DialogOpts
function Dialog:init(opts)
    self._title = opts.title or 'Dialog'
    self._width = opts.width or 40
    self._height = opts.height or 10
    self._on_close = opts.on_close
    self._use_shadow = opts.shadow ~= false
    self._buf = nil ---@type Buffer|nil
    self._win = nil ---@type Window|nil
    self._shadow = nil ---@type Shadow|nil
    self._mounted = false
    self._widgets = {} ---@type table[]
    self._hotkeys = {} ---@type table<string, function>
    self._focusable = {} ---@type table[]
    self._component = nil ---@type ComponentInstance|nil
end

--- Add a widget to the dialog at a specific row.
---@param widget table # Widget instance (Checkbox, RadioGroup, Button, etc.)
---@param row integer # 1-indexed row within dialog content area
---@param col? integer # 1-indexed column (default 1)
function Dialog:add_widget(widget, row, col)
    self._widgets[#self._widgets + 1] = {
        widget = widget,
        row = row,
        col = col or 1,
    }
    if widget.focusable and widget:focusable() then
        self._focusable[#self._focusable + 1] = widget
    end
end

--- Parse &hotkey from label text.
---@param text string
---@return string, string|nil # display text, hotkey char
local function parse_hotkey(text)
    local pos = text:find('&')
    if not pos then return text, nil end
    local display = text:sub(1, pos - 1) .. text:sub(pos + 1)
    local hotkey = text:sub(pos + 1, pos + 1):lower()
    return display, hotkey
end

--- Register a hotkey action.
---@param key string # single lowercase letter
---@param action function
function Dialog:register_hotkey(key, action)
    self._hotkeys[key:lower()] = action
end

function Dialog:show()
    if self._mounted then return end

    -- Clean up stale resources from a prior partial close
    if self._shadow then self._shadow:close(); self._shadow = nil end

    local ew = Window.editor_width()
    local eh = Window.editor_height()

    local width = math.min(self._width, ew - 4)
    local height = math.min(self._height, eh - 4)
    local row = math.floor((eh - height) / 2)
    local col = math.floor((ew - width) / 2)

    -- Shadow (rendered behind the dialog)
    if self._use_shadow then
        self._shadow = Shadow.for_float(row, col, width + 2, height + 2, 199)
    end

    -- Main dialog window
    self._buf = Buffer.create({ listed = false, scratch = true })
    self._buf:set_option('bufhidden', 'wipe')
    self._buf:set_option('filetype', 'ide-dialog')

    -- Double-line box-drawing border with title
    local title_display = parse_hotkey(self._title)
    local border = {
        { '╔', 'IDEDialogBorder' },
        { '═', 'IDEDialogBorder' },
        { '╗', 'IDEDialogBorder' },
        { '║', 'IDEDialogBorder' },
        { '╝', 'IDEDialogBorder' },
        { '═', 'IDEDialogBorder' },
        { '╚', 'IDEDialogBorder' },
        { '║', 'IDEDialogBorder' },
    }

    self._win = Window.open_float(self._buf, {
        relative = 'editor',
        row = row,
        col = col,
        width = width,
        height = height,
        border = border,
        title = {
            { ' ' .. title_display .. ' ', 'IDEDialogTitle' },
        },
        title_pos = 'center',
        style = 'minimal',
        zindex = 200,
        enter = true,
    })
    self._mounted = true

    self._win:set_option('cursorline', false)
    self._win:set_option('wrap', false)
    self._win:set_option('winhl', 'Normal:IDEDialogNormal,FloatBorder:IDEDialogBorder')
    self._win:set_option('winblend', 0)

    local ok, err = pcall(function()
        self:_mount_component()
        self:_bind_keys()
        self:_register_hotkeys()
    end)
    if not ok then
        pcall(function() self:close() end)
        Timer.defer(function()
            if _G.IDE and _G.IDE.ui then
                _G.IDE.ui:error('Dialog error')
            else
                vim.notify('[IDE] Dialog error: ' .. tostring(err), vim.log.levels.ERROR)
            end
        end)
    end
end

--- Convert widget render output (text + highlights) to VNode children.
---@param text string
---@param highlights table[]|nil
---@return table[] # array of text VNodes
local function widget_to_vnodes(text, highlights)
    if not highlights or #highlights == 0 then
        return { { type = 'text', text = text } }
    end
    -- Sort highlights by col_start
    local sorted = {}
    for _, hl in ipairs(highlights) do sorted[#sorted + 1] = hl end
    table.sort(sorted, function(a, b) return a.col_start < b.col_start end)

    -- Split text into spans at highlight boundaries
    local children = {}
    local pos = 0
    for _, hl in ipairs(sorted) do
        if hl.col_start > pos then
            children[#children + 1] = { type = 'text', text = text:sub(pos + 1, hl.col_start) }
        end
        children[#children + 1] = {
            type = 'text',
            text = text:sub(hl.col_start + 1, hl.col_end),
            hl = hl.group,
        }
        pos = math.max(pos, hl.col_end)
    end
    if pos < #text then
        children[#children + 1] = { type = 'text', text = text:sub(pos + 1) }
    end
    return children
end

--- Function component for dialog content.
--- Manages focus_index, widget focus/blur state, and WinLeave cleanup via hooks.
local function DialogView(props)
    local widgets = props.widgets or {}
    local focusable = props.focusable or {}
    local height = props.height or 10
    local dlg_ref = props.dlg_ref

    -- Focus index as reactive state
    local focus_index, setFocusIndex = hooks.useState(#focusable > 0 and 1 or 0)

    -- Track previous focus for blur on focus change
    local prev_focus_ref = hooks.useRef(0)

    -- WinLeave auto-close via effect with cleanup.
    -- Only close if the new window is a regular (non-float) window within the IDE,
    -- NOT when the user switches to another tmux pane (FocusLost).
    hooks.useEffect(function()
        if not dlg_ref or not dlg_ref.current then return end
        local dlg = dlg_ref.current
        if not dlg._buf or not dlg._buf:is_valid() then return end
        local bufnr = dlg._buf:id()
        local id = vim.api.nvim_create_autocmd('WinLeave', {
            buffer = bufnr,
            once = true,
            callback = function()
                Timer.defer(function()
                    if not dlg._mounted then return end
                    -- Check if focus went to another real window (not focus loss)
                    local new_win = vim.api.nvim_get_current_win()
                    local ok, cfg = pcall(vim.api.nvim_win_get_config, new_win)
                    if ok and (not cfg.relative or cfg.relative == '') then
                        -- Focus went to a regular window — user clicked outside
                        dlg:close()
                    else
                        -- Focus went to another float or was external — keep dialog open
                        -- Re-register the autocmd for next WinLeave
                        if dlg._mounted and dlg._buf and dlg._buf:is_valid() then
                            vim.api.nvim_create_autocmd('WinLeave', {
                                buffer = dlg._buf:id(),
                                once = true,
                                callback = function()
                                    Timer.defer(function()
                                        if dlg._mounted then dlg:close() end
                                    end)
                                end,
                            })
                        end
                    end
                end)
            end,
        })
        return function()
            pcall(vim.api.nvim_del_autocmd, id)
        end
    end, {})

    -- Initial focus on first mount
    hooks.useEffect(function()
        if #focusable > 0 and focus_index >= 1 and focus_index <= #focusable then
            focusable[focus_index]:on_focus()
            prev_focus_ref.current = focus_index
        end
    end, {})

    -- Handle focus changes: blur old, focus new
    if prev_focus_ref.current ~= focus_index and prev_focus_ref.current > 0 then
        local old = focusable[prev_focus_ref.current]
        if old and old.on_blur then old:on_blur() end
        if focus_index > 0 and focus_index <= #focusable then
            focusable[focus_index]:on_focus()
        end
        prev_focus_ref.current = focus_index
    end

    -- Expose state for external keybind handlers
    props._state = {
        focus_index = focus_index,
        setFocusIndex = setFocusIndex,
        focusable = focusable,
    }

    -- Build VNode tree
    local children = {}

    -- Pre-fill empty rows
    for _ = 1, height do
        children[#children + 1] = { type = 'text', text = '' }
    end

    -- Overlay widget rows
    for _, entry in ipairs(widgets) do
        local row = entry.row
        if row >= 1 and row <= height then
            local text, highlights = entry.widget:render()
            if text then
                local indent = (entry.col or 1) - 1
                local vnodes = widget_to_vnodes(text, highlights)
                children[row] = {
                    type = 'row',
                    children = vim.list_extend(
                        { { type = 'text', text = string.rep(' ', indent) } },
                        vnodes
                    ),
                }
            end
        end
    end

    return children
end

--- Mount the function component and set initial focus.
function Dialog:_mount_component()
    if not self._buf or not self._buf:is_valid() then return end

    -- Ref to self so the component can call close() via effect cleanup
    local dlg_ref = { current = self }

    self._component = C.mount(DialogView, {
        widgets = self._widgets,
        focusable = self._focusable,
        height = self._height,
        dlg_ref = dlg_ref,
        _state = {},
    }, self._buf, self._win)
end

--- Helper to access the reactive state from the function component.
---@return table
function Dialog:_state()
    return self._component and self._component.ctx.props._state or {}
end

--- Re-render the dialog content by updating the component props.
function Dialog:_render_content()
    if not self._component then return end
    if not self._buf or not self._buf:is_valid() then return end

    C.update(self._component, {
        widgets = self._widgets,
        focusable = self._focusable,
        height = self._height,
        dlg_ref = self._component.ctx.props.dlg_ref,
        _state = {},
    })
end

function Dialog:_bind_keys()
    local dlg = self

    local function map(key, fn)
        self._buf:bind_key('n', key, fn)
    end

    map('<Esc>', function() dlg:close() end)
    map('q', function() dlg:close() end)

    -- Tab cycles focus between widgets
    map('<Tab>', function() dlg:_cycle_focus(1) end)
    map('<S-Tab>', function() dlg:_cycle_focus(-1) end)

    -- Enter/Space activate the focused widget
    map('<CR>', function()
        local s = dlg:_state()
        local fi = s.focus_index or 0
        if fi > 0 and s.focusable and s.focusable[fi] then
            s.focusable[fi]:on_activate()
            dlg:_render_content()
        end
    end)
    map('<Space>', function()
        local s = dlg:_state()
        local fi = s.focus_index or 0
        if fi > 0 and s.focusable and s.focusable[fi] then
            s.focusable[fi]:on_activate()
            dlg:_render_content()
        end
    end)

    -- j/k navigate within focused ListBox/RadioGroup
    map('j', function()
        local s = dlg:_state()
        local fi = s.focus_index or 0
        local w = s.focusable and s.focusable[fi]
        if w and w.move then w:move(1); dlg:_render_content()
        elseif w and w.navigate then w:navigate(1); dlg:_render_content()
        end
    end)
    map('k', function()
        local s = dlg:_state()
        local fi = s.focus_index or 0
        local w = s.focusable and s.focusable[fi]
        if w and w.move then w:move(-1); dlg:_render_content()
        elseif w and w.navigate then w:navigate(-1); dlg:_render_content()
        end
    end)

    -- Mouse click: detect which widget was clicked by row
    map('<LeftMouse>', function()
        local mpos = Mouse.get_position()
        if not mpos or not dlg._win or not dlg._win:is_valid() then return end
        if mpos.winid ~= dlg._win:id() then
            dlg:close()
            return
        end
        local row = mpos.line
        for _, entry in ipairs(dlg._widgets) do
            if entry.row == row then
                local w = entry.widget
                if w.on_activate then
                    w:on_activate()
                    dlg:_render_content()
                end
                if w.focusable and w:focusable() then
                    -- Update focus to clicked widget via hook state
                    local s = dlg:_state()
                    if s.focusable and s.setFocusIndex then
                        for fi, fw in ipairs(s.focusable) do
                            if fw == w then
                                s.setFocusIndex(fi)
                                dlg:_render_content()
                                break
                            end
                        end
                    end
                end
                return
            end
        end
    end)
end

function Dialog:_register_hotkeys()
    if not self._buf or not self._buf:is_valid() then return end
    local dlg = self

    -- Scan widgets for & hotkeys
    for _, entry in ipairs(self._widgets) do
        local w = entry.widget
        if w.label then
            local _, hotkey = parse_hotkey(w:label())
            if hotkey then
                self._hotkeys[hotkey] = function()
                    if w.on_activate then
                        w:on_activate()
                        dlg:_render_content()
                    end
                    if w.on_focus then w:on_focus() end
                end
            end
        end
    end

    -- Register all hotkeys as buffer-local keymaps
    for key, action in pairs(self._hotkeys) do
        self._buf:bind_key('n', key, action)
        self._buf:bind_key('n', string.upper(key), action)
    end
end

function Dialog:_cycle_focus(dir)
    local s = self:_state()
    local focusable = s.focusable or self._focusable
    if #focusable == 0 then return end

    local fi = s.focus_index or 0

    -- Move
    local new_fi = fi + dir
    if new_fi > #focusable then new_fi = 1 end
    if new_fi < 1 then new_fi = #focusable end

    -- Update via hook state setter (triggers blur/focus in component)
    if s.setFocusIndex then
        s.setFocusIndex(new_fi)
    end
end

function Dialog:close()
    if not self._mounted then return end
    self._mounted = false  -- guard against reentrancy from callbacks

    if self._component then
        C.unmount(self._component)
        self._component = nil
    end

    if self._win and self._win:is_valid() then
        self._win:close(true)
    end
    if self._buf and self._buf:is_valid() then
        self._buf:close(true)
    end
    if self._shadow then
        self._shadow:close()
        self._shadow = nil
    end

    self._win = nil
    self._buf = nil

    if self._on_close then
        Timer.defer(self._on_close)
    end
end

function Dialog:is_visible()
    return self._mounted and self._win ~= nil and self._win:is_valid()
end

function Dialog:buffer()
    return self._buf
end

function Dialog:window()
    return self._win
end

function Dialog:__tostring()
    return string.format('Dialog(%s, %dx%d, %s)',
        self._title, self._width, self._height,
        self._mounted and 'open' or 'closed')
end

return Dialog
