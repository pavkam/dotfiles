-- MenuDropdown: floating dropdown for a menu bar entry.
-- Shows items with icons, text, right-aligned shortcuts, separators.
-- Supports keyboard navigation, mouse hover, and submenu cascading.
-- Uses React-like hooks for selection state and lifecycle management.

local Buffer = require 'ide.Buffer'
local Window = require 'ide.Window'
local Position = require 'ide.Position'
local Text = require 'ide.Text'
local Shadow = require 'ide.toolkit.Shadow'
local Mouse = require 'ide.Mouse'
local Timer = require 'ide.Timer'
local hooks = require 'ide.toolkit.hooks'
local CC = require 'ide.toolkit.component'

local MenuDropdown = Class('MenuDropdown')

---@param opts { items: table[], col: integer, on_close: fun(), on_navigate: fun(dir: integer), menu_bar: table|nil }
function MenuDropdown:init(opts)
    self._items = opts.items or {}
    self._col = opts.col or 0
    self._on_close = opts.on_close
    self._on_navigate = opts.on_navigate
    self._menu_bar = opts.menu_bar
    self._buf = nil  ---@type Buffer|nil
    self._win = nil  ---@type Window|nil
    self._mounted = false
    self._sub_dropdown = nil ---@type MenuDropdown|nil
    self._shadow = nil ---@type Shadow|nil
    self._menu_component = nil
end

--- Function component for the dropdown menu.
--- Manages selection state, keyboard/mouse bindings, and auto-close via hooks.
local function MenuView(props)
    local items_data = props.items_data
    local action_map = props.action_map
    local count = props.count
    local on_close = props.on_close
    local on_navigate = props.on_navigate
    local initial_selected = props.initial_selected
    local bufnr = props.bufnr
    local winid = props.winid
    local buf_obj = props.buf_obj
    local win_obj = props.win_obj

    -- Reactive selection state
    local selected, setSelected = hooks.useState(initial_selected)

    -- Expose state for external access (close needs to read selected)
    props._state = {
        selected = selected,
        setSelected = setSelected,
    }

    -- Cursor sync effect: move cursor when selection changes
    hooks.useEffect(function()
        if selected > 0 and win_obj and win_obj:is_valid() then
            win_obj:set_cursor(Position(selected, 1))
        end
    end, { selected })

    -- Navigation helpers (stable callbacks)
    local move_next = hooks.useCallback(function()
        setSelected(function(cur)
            local next = cur
            for _ = 1, count do
                next = next % count + 1
                if action_map[next] and action_map[next]:is_enabled() then return next end
            end
            return cur
        end)
    end, { count, action_map })

    local move_prev = hooks.useCallback(function()
        setSelected(function(cur)
            local prev = cur
            for _ = 1, count do
                prev = prev - 1
                if prev < 1 then prev = count end
                if action_map[prev] and action_map[prev]:is_enabled() then return prev end
            end
            return cur
        end)
    end, { count, action_map })

    local submit = hooks.useCallback(function()
        -- Read current selected from the hook state via closure
        -- We need the latest value, so we access props._state
        local cur = props._state and props._state.selected or 0
        local item = action_map[cur]
        if item and item:is_enabled() then
            if item.submenu then return end
            local action = item.action
            if on_close then on_close() end
            if action then Timer.defer(action) end
        end
    end, { action_map, on_close })

    -- Keyboard bindings via useEffect (cleanup removes them on unmount)
    hooks.useEffect(function()
        if not buf_obj or not buf_obj:is_valid() then return end

        local function map(key, fn) buf_obj:bind_key('n', key, fn) end

        map('j', move_next)
        map('<Down>', move_next)
        map('<Tab>', move_next)
        map('k', move_prev)
        map('<Up>', move_prev)
        map('<S-Tab>', move_prev)
        map('<CR>', submit)
        map('<Space>', submit)
        map('<Esc>', function() if on_close then on_close() end end)
        map('q', function() if on_close then on_close() end end)

        -- h/l navigate to adjacent menus
        map('h', function() if on_navigate then on_navigate(-1) end end)
        map('l', function() if on_navigate then on_navigate(1) end end)
        map('<Left>', function() if on_navigate then on_navigate(-1) end end)
        map('<Right>', function() if on_navigate then on_navigate(1) end end)

        -- Mouse: hover highlights in dropdown, auto-switch on menu bar hover
        map('<MouseMove>', function()
            local mpos = Mouse.get_position()
            if not mpos then return end
            if mpos.winid == winid and mpos.line > 0 then
                if action_map[mpos.line] and action_map[mpos.line]:is_enabled() then
                    setSelected(mpos.line)
                end
            elseif mpos.screenrow == 1 and IDE and IDE.menu_bar then
                local bar = IDE.menu_bar
                local col = mpos.screencol - 1
                local pos = 0
                for _, menu in ipairs(bar._menus) do
                    local display = menu.name:gsub('&', '')
                    local w = Text:display_width(display) + 4
                    if col >= pos and col < pos + w then
                        if bar._active ~= menu.name then
                            bar:open(menu.name)
                        end
                        return
                    end
                    pos = pos + w
                end
            end
        end)
        map('<LeftMouse>', function()
            local mpos = Mouse.get_position()
            if mpos and mpos.winid == winid and mpos.line > 0 then
                if action_map[mpos.line] and action_map[mpos.line]:is_enabled() then
                    setSelected(mpos.line)
                    submit()
                end
            elseif mpos and mpos.screenrow == 1 and IDE and IDE.menu_bar then
                if on_close then on_close() end
                Timer.defer(function()
                    local key = IDE.keys:termcodes('<LeftMouse>')
                    IDE.keys:feed(key, 'ni')
                end)
            else
                if on_close then on_close() end
            end
        end)

        -- No explicit cleanup needed: buffer keymaps are wiped with the buffer
    end, { bufnr })

    -- Auto-close on WinLeave via useEffect with cleanup
    hooks.useEffect(function()
        if not bufnr or not Buffer.is_valid(bufnr) then return end
        local autocmd_id = vim.api.nvim_create_autocmd({ 'WinLeave' }, {
            buffer = bufnr,
            once = true,
            callback = function()
                Timer.defer(function()
                    if win_obj and win_obj:is_valid() then
                        local cur = Window.current():id()
                        if cur ~= winid then
                            if on_close then on_close() end
                        end
                    end
                end)
            end,
        })
        return function()
            pcall(vim.api.nvim_del_autocmd, autocmd_id)
        end
    end, { bufnr, winid })

    -- Build VNode tree
    local children = {}
    for _, d in ipairs(items_data) do
        if d.separator then
            children[#children + 1] = { type = 'separator', hl = 'IDEMenuSeparator' }
        else
            children[#children + 1] = {
                type = 'row',
                children = {
                    { type = 'text', text = ' ' .. (d.icon or ''), hl = d.icon_hl },
                    { type = 'text', text = d.text, hl = d.text_hl },
                },
            }
        end
    end
    return children
end

function MenuDropdown:show()
    if self._mounted then return end

    -- Clean up stale resources from a prior partial close
    if self._shadow then self._shadow:close(); self._shadow = nil end

    -- Filter to visible items
    local visible_items = {}
    for _, item in ipairs(self._items) do
        if item:is_visible() then
            visible_items[#visible_items + 1] = item
        end
    end
    if #visible_items == 0 then return end

    -- Compute max width
    local max_text = 0
    local max_shortcut = 0
    local has_any_icon = false
    for _, item in ipairs(visible_items) do
        if not item.separator then
            if item.icon then has_any_icon = true end
            local icon_w = item.icon and (Text:display_width(item.icon) + 1) or 2
            local text_w = Text:display_width(item.text)
            if icon_w + text_w > max_text then max_text = icon_w + text_w end
            if item.shortcut then
                local sw = Text:display_width(item.shortcut)
                if sw > max_shortcut then max_shortcut = sw end
            end
        end
    end

    local gap = max_shortcut > 0 and 3 or 0
    local width = math.max(max_text + gap + max_shortcut + 2, 14)
    local height = #visible_items
    if height == 0 then return end

    -- Build action map and items data for the component
    local action_map = {}
    local items_data = {}
    for i, item in ipairs(visible_items) do
        if item.separator then
            items_data[i] = { separator = true }
            action_map[i] = nil
        else
            local hl = item:is_enabled() and 'IDEMenuItemNormal' or 'IDEMenuItemDisabled'
            local icon_text = ''
            if has_any_icon then
                icon_text = item.icon and (item.icon .. ' ') or '   '
            end
            items_data[i] = {
                icon = icon_text,
                icon_hl = item:is_enabled() and 'IDEMenuIcon' or hl,
                text = item.text,
                text_hl = hl,
                shortcut = item.shortcut,
                shortcut_hl = item:is_enabled() and 'IDEMenuShortcut' or hl,
            }
            action_map[i] = item
        end
    end

    -- Find initial selection (first enabled item)
    local initial_selected = 0
    for i = 1, height do
        if action_map[i] and action_map[i]:is_enabled() then
            initial_selected = i
            break
        end
    end

    -- Position: just below the tabline (row=1), at the menu's column
    local ew = Window.editor_width()
    local col = self._col
    if col + width + 2 > ew then
        col = math.max(0, ew - width - 2)
    end

    -- Shadow (rendered behind the dropdown)
    self._shadow = Shadow.for_float(1, col, width + 2, height + 2, 249)

    self._buf = Buffer.create({ listed = false, scratch = true })
    self._buf:set_option('bufhidden', 'wipe')
    self._buf:set_option('filetype', 'ide-menu-dropdown')

    local float_config = {
        relative = 'editor',
        row = 1,
        col = col,
        width = width,
        height = height,
        border = { '┌', '─', '┐', '│', '┘', '─', '└', '│' },
        style = 'minimal',
        zindex = 250,
        enter = true,
    }

    self._win = Window.open_float(self._buf, float_config)
    self._mounted = true

    self._win:set_option('cursorline', true)
    self._win:set_option('winfixbuf', true)
    self._win:set_option('cursorlineopt', 'line')
    self._win:set_option('winhl',
        'Normal:IDEMenuDropdownNormal,FloatBorder:IDEMenuDropdownBorder,CursorLine:IDEMenuItemSelected')
    self._win:set_option('winblend', 0)

    -- Hide cursor in dropdown menus
    IDE.ui:hide_cursor('IDEMenuItemSelected')

    -- The close callback for the component to invoke
    local dropdown = self
    local function close_dropdown()
        dropdown:close()
    end

    -- Mount the function component with all state managed by hooks
    self._menu_component = CC.mount(MenuView, {
        items_data = items_data,
        action_map = action_map,
        count = height,
        on_close = close_dropdown,
        on_navigate = self._on_navigate,
        initial_selected = initial_selected,
        bufnr = self._buf:id(),
        winid = self._win:id(),
        buf_obj = self._buf,
        win_obj = self._win,
        _state = {},
    }, self._buf, self._win)
end

function MenuDropdown:close()
    if not self._mounted then return end
    self._mounted = false  -- guard against reentrancy from callbacks

    -- Restore cursor
    IDE.ui:restore_cursor()
    if self._menu_component then
        CC.unmount(self._menu_component)
        self._menu_component = nil
    end
    if self._sub_dropdown then
        self._sub_dropdown:close()
        self._sub_dropdown = nil
    end
    if self._shadow then
        self._shadow:close()
        self._shadow = nil
    end
    if self._win and self._win:is_valid() then
        self._win:close(true)
    end
    if self._buf and self._buf:is_valid() then
        self._buf:close(true)
    end
    self._win = nil
    self._buf = nil
    if self._on_close then
        Timer.defer(self._on_close)
    end
end

---@return boolean
function MenuDropdown:is_visible()
    return self._mounted and self._win ~= nil and self._win:is_valid()
end

---@return string
function MenuDropdown:__tostring()
    return string.format('MenuDropdown(%s)',
        self._mounted and 'open' or 'closed')
end

return MenuDropdown
