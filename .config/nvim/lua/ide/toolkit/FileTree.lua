-- FileTree: TurboVision-style file explorer panel.
-- Shows a directory tree with expand/collapse, icons, git status.
-- Uses Panel base class and a FileTreeView function component with hooks.

local Panel = require 'ide.toolkit.Panel'
local Timer = require 'ide.Timer'
local hooks = require 'ide.toolkit.hooks'
local C = require 'ide.toolkit.component'
local Mouse = require 'ide.Mouse'

local FileTree = Class('FileTree', Panel)

---@class FileTreeOpts
---@field cwd? string
---@field width? integer
---@field on_select? fun(path: string)

-- Always-ignored entries (not toggleable).
local IGNORED = { ['.git'] = true, ['node_modules'] = true, ['__pycache__'] = true, ['.DS_Store'] = true, ['.claude'] = true, ['v:null'] = true }

--- Scan a directory and return sorted entries (dirs first, then files).
---@param dir string
---@param show_hidden boolean
---@return { name: string, path: string, is_dir: boolean }[]
local function scan_dir(dir, show_hidden)
    local entries = {}
    local handle = vim.uv.fs_scandir(dir)
    if not handle then return entries end

    while true do
        local name, typ = vim.uv.fs_scandir_next(handle)
        if not name then break end
        if not IGNORED[name] then
            -- Hide dotfiles unless show_hidden is on
            if show_hidden or name:sub(1, 1) ~= '.' then
                local path = dir .. '/' .. name
                local is_dir = typ == 'directory'
                local is_link = typ == 'link'
                if is_link then
                    -- fs_stat follows the link (target type) — correct for dir detection.
                    -- Broken symlinks: fs_stat returns nil, so is_dir stays false (#1086).
                    -- We also track is_link so the icon layer can show a symlink icon.
                    local stat = vim.uv.fs_stat(path)
                    is_dir = stat and stat.type == 'directory' or false
                end
                entries[#entries + 1] = {
                    name = name, path = path, is_dir = is_dir, is_link = is_link,
                }
            end
        end
    end

    table.sort(entries, function(a, b)
        if a.is_dir ~= b.is_dir then return a.is_dir end
        return a.name < b.name
    end)
    return entries
end

--- Build the flat visible tree from expanded state.
---@param cwd string
---@param expanded table<string, boolean>
---@param show_hidden boolean
---@return FileTreeNode[]
local function build_tree(cwd, expanded, show_hidden)
    local tree = {}

    local function walk(dir, depth)
        local entries = scan_dir(dir, show_hidden)
        for _, entry in ipairs(entries) do
            local icon, icon_hl = '', 'IDEMenuIcon'
            if entry.is_dir then
                icon = expanded[entry.path] and '' or ''
                icon_hl = 'Directory'
            elseif IDE and IDE.icons and IDE.icons:is_loaded() then
                local fname = IDE.fs:basename(entry.path)
                local ext = IDE.fs:extension(entry.path)
                local ic = IDE.icons:for_file(fname, ext)
                if ic then icon = ic:char() end
            end

            tree[#tree + 1] = {
                name = entry.name,
                path = entry.path,
                is_dir = entry.is_dir,
                depth = depth,
                icon = icon,
                icon_hl = icon_hl,
            }

            if entry.is_dir and expanded[entry.path] then
                walk(entry.path, depth + 1)
            end
        end
    end

    walk(cwd, 0)
    return tree
end

---@class FileTreeNode
---@field name string
---@field path string
---@field is_dir boolean
---@field depth integer
---@field icon? string
---@field icon_hl? string

-- ── FileTreeView function component ──────────────────────────────

--- Renders the tree content declaratively using VNodes.
--- All visual state (selected, scroll) lives in hooks; tree data comes via props.
local function FileTreeView(props)
    local tree = props.tree or {}
    local width = props.width or 35
    local height = props.height or 20

    local selected, setSelected = hooks.useState(props.initial_selected or 1)
    local scroll, setScroll = hooks.useState(0)

    -- Expose state accessors to the OOP wrapper via props
    props._state = {
        selected = selected, setSelected = setSelected,
        scroll = scroll, setScroll = setScroll,
        tree = tree,
    }

    -- Clamp selection
    local sel = math.max(1, math.min(selected, #tree))
    if sel ~= selected then setSelected(sel) end

    -- Auto-scroll to keep selection visible
    local sc = scroll
    if sel <= sc then sc = sel - 1 end
    if sel > sc + height then sc = sel - height end
    if sc < 0 then sc = 0 end
    if sc ~= scroll then setScroll(sc) end

    -- Build VNode tree
    local children = {}

    if #tree == 0 then
        children[#children + 1] = { type = 'text', text = '(empty)', indent = 2, hl = 'Comment' }
    else
        for row = 1, height do
            local idx = row + sc
            if idx > #tree then break end
            local node = tree[idx]

            local indent = string.rep('  ', node.depth)
            local connector = ''
            if node.depth > 0 then
                connector = '├─'
            end
            local icon_part = node.icon ~= '' and (node.icon .. ' ') or '  '
            local suffix = node.is_dir and '/' or ''
            local text = indent .. connector .. icon_part .. node.name .. suffix

            -- Pad or truncate to display width — use IDE.text, not # byte length (#817)
            local dw = IDE.text:display_width(text)
            if dw < width then text = text .. string.rep(' ', width - dw) end
            if dw > width then
                -- Truncate conservatively at byte level then recheck
                text = text:sub(1, width)
                while IDE.text:display_width(text) > width do
                    text = text:sub(1, #text - 1)
                end
            end

            if idx == sel then
                children[#children + 1] = {
                    type = 'row', hl = 'IDEDialogListSelected',
                    children = {
                        { type = 'text', text = text, hl = 'IDEDialogListSelected' },
                    },
                }
            elseif node.is_dir then
                children[#children + 1] = { type = 'text', text = text, hl = 'Directory' }
            else
                children[#children + 1] = { type = 'text', text = text, hl = 'IDEDialogNormal' }
            end
        end
    end

    return children
end

-- ── FileTree OOP wrapper ─────────────────────────────────────────

---@param opts? FileTreeOpts
function FileTree:init(opts)
    opts = opts or {}
    -- Use IDE.fs:cwd() instead of raw vim.fn.getcwd() (#1114)
    self._cwd = opts.cwd or (IDE and IDE.fs:cwd()) or vim.fn.getcwd()
    self._on_select = opts.on_select
    self._expanded = {} -- path -> true for expanded dirs
    self._expanded[self._cwd] = true
    self._show_hidden = false
    self._clipboard = nil -- { path: string, op: 'copy'|'cut' }
    self._tree = {}      -- flat list of visible nodes
    self._component_instance = nil

    local Window = require('ide.Window')
    local ew = Window.editor_width()
    local eh = Window.editor_height()
    local panel_width = opts.width or math.min(60, math.floor(ew * 0.5))
    local panel_height = math.min(eh - 5, math.floor(eh * 0.8))
    local center_col = math.floor((ew - panel_width) / 2)
    local center_row = math.floor((eh - panel_height) / 2)

    Panel.init(self, {
        title = ' File Explorer ',
        width = panel_width,
        height = panel_height,
        border = { '╔', '═', '╗', '║', '╝', '═', '╚', '║' },
        position = { row = center_row, col = center_col },
        zindex = 200,
        enter = true,
        auto_dismiss = true,
        dismiss_keys = { 'q', '<Esc>' },
    })
end

function FileTree:show()
    -- Build the initial tree before mounting
    self._tree = build_tree(self._cwd, self._expanded, self._show_hidden)
    Panel.show(self)
    -- Update footer after panel is visible
    self:_update_footer()
    return self
end

function FileTree:_on_mount()
    local ft = self
    local buf = self:buffer()
    local win_obj = self._win

    -- Set filetype for identification
    if buf and buf:is_valid() then
        buf:set_option('filetype', 'ide-filetree')
    end

    -- Override Panel window highlights and title to use Dialog style (matches original FileTree)
    if win_obj and win_obj:is_valid() then
        win_obj:set_option('winhighlight',
            'NormalFloat:IDEDialogNormal,FloatBorder:IDEDialogBorder,FloatTitle:IDEDialogTitle'
            .. ',CursorLine:IDEDialogNormal,Cursor:IDEPanelHiddenCursor')
        pcall(function()
            win_obj:update_config({
                title = {
                    { ' File Explorer ', 'IDEDialogTitle' },
                },
                title_pos = 'center',
            })
        end)
    end

    -- Mount the function component for rendering
    self._component_instance = C.mount(FileTreeView, {
        tree = self._tree,
        width = self._current_width or 35,
        height = self._current_height or 20,
        initial_selected = 1,
        _state = {},
    }, buf, win_obj)

    -- Helper to access reactive state from the function component
    local function state()
        return self._component_instance and self._component_instance.ctx.props._state or {}
    end

    -- ── Navigation keymaps ──

    local function move(delta)
        local s = state()
        if s.setSelected and s.tree then
            local count = #s.tree
            if count == 0 then return end
            local cur = s.selected or 1
            local new = cur + delta
            if new < 1 then new = count end
            if new > count then new = 1 end
            s.setSelected(new)
        end
    end

    self:map('n', 'j', function() move(1) end)
    self:map('n', '<Down>', function() move(1) end)
    self:map('n', 'k', function() move(-1) end)
    self:map('n', '<Up>', function() move(-1) end)

    -- Expand/collapse
    self:map('n', 'l', function() ft:_expand() end)
    self:map('n', '<Right>', function() ft:_expand() end)
    self:map('n', 'h', function() ft:_collapse() end)
    self:map('n', '<Left>', function() ft:_collapse() end)

    -- Open file / toggle directory
    self:map('n', '<CR>', function() ft:_activate() end)
    self:map('n', 'o', function() ft:_activate() end)

    -- Mouse click: select node, double-click activates
    local last_click_time = 0
    self:map('n', '<LeftMouse>', function()
        local mpos = Mouse.get_position()
        if not mpos then return end
        local win = ft:winid()
        if win and mpos.winid == win then
            local s = state()
            local idx = mpos.line + (s.scroll or 0)
            if idx >= 1 and s.tree and idx <= #s.tree then
                s.setSelected(idx)
                -- Double-click detection
                local now = vim.uv.now()
                if now - last_click_time < 300 then
                    ft:_activate()
                end
                last_click_time = now
            end
        else
            ft:hide()
        end
    end)

    -- Refresh
    self:map('n', 'R', function() ft:_refresh() end)

    -- Toggle hidden files
    self:map('n', 'H', function() ft:_toggle_hidden() end)

    -- Create file or directory (trailing / = directory)
    self:map('n', 'a', function() ft:_create() end)

    -- Delete file or directory
    self:map('n', 'd', function() ft:_delete() end)

    -- Rename file or directory
    self:map('n', 'r', function() ft:_rename() end)

    -- Copy path to clipboard
    self:map('n', 'y', function() ft:_yank_path() end)

    -- Copy file (mark for copy)
    self:map('n', 'c', function() ft:_copy_to_clipboard() end)

    -- Cut file (mark for move)
    self:map('n', 'x', function() ft:_cut_to_clipboard() end)

    -- Paste (copy or move the clipboard file)
    self:map('n', 'p', function() ft:_paste() end)
end

--- Get the current selected index from the function component state.
---@return integer
function FileTree:_selected_index()
    local s = self._component_instance and self._component_instance.ctx.props._state or {}
    return s.selected or 1
end

--- Get the currently selected node.
---@return FileTreeNode|nil
function FileTree:_selected_node()
    return self._tree[self:_selected_index()]
end

--- Re-render the function component with updated tree data.
function FileTree:_rerender()
    if not self._component_instance then return end
    C.update(self._component_instance, {
        tree = self._tree,
        width = self._current_width or 35,
        height = self._current_height or 20,
        initial_selected = self:_selected_index(),
        _state = {},
    })
    self:_update_footer()
end

--- Update the footer with current path and status indicators.
function FileTree:_update_footer()
    if not self._win or not self._win:is_valid() then return end

    local rel = IDE and IDE.fs:display_path(self._cwd) or self._cwd
    local footer_parts = { { ' ' .. rel .. ' ', 'IDEDialogTitle' } }
    if self._show_hidden then
        footer_parts[#footer_parts + 1] = { ' [H] ', 'WarningMsg' }
    end
    if self._clipboard then
        local clip_name = IDE and IDE.fs:basename(self._clipboard.path)
            or vim.fs.basename(self._clipboard.path)
        local op_label = self._clipboard.op == 'cut' and 'CUT' or 'COPY'
        footer_parts[#footer_parts + 1] = { ' [' .. op_label .. ': ' .. clip_name .. '] ', 'Special' }
    end
    pcall(function()
        self._win:update_config({ footer = footer_parts, footer_pos = 'left' })
    end)
end

function FileTree:_expand()
    local node = self:_selected_node()
    if not node or not node.is_dir then return end
    self._expanded[node.path] = true
    self._tree = build_tree(self._cwd, self._expanded, self._show_hidden)
    self:_rerender()
end

function FileTree:_collapse()
    local node = self:_selected_node()
    if not node then return end
    if node.is_dir and self._expanded[node.path] then
        self._expanded[node.path] = nil
        self._tree = build_tree(self._cwd, self._expanded, self._show_hidden)
        self:_rerender()
    elseif node.depth > 0 then
        -- Collapse parent directory
        local parent = IDE and IDE.fs:dirname(node.path) or vim.fs.dirname(node.path)
        self._expanded[parent] = nil
        self._tree = build_tree(self._cwd, self._expanded, self._show_hidden)
        -- Move cursor to parent
        self:_navigate_to_path(parent)
    end
end

function FileTree:_activate()
    local node = self:_selected_node()
    if not node then return end

    if node.is_dir then
        -- Toggle expand
        if self._expanded[node.path] then
            self._expanded[node.path] = nil
        else
            self._expanded[node.path] = true
        end
        self._tree = build_tree(self._cwd, self._expanded, self._show_hidden)
        self:_rerender()
    else
        -- Open file
        local path = node.path
        self:hide()
        if self._on_select then
            Timer.defer(function() self._on_select(path) end)
        else
            Timer.defer(function()
                require('ide.Buffer').open(path)
            end)
        end
    end
end

--- Get the directory context for the selected node.
---@return string
function FileTree:_context_dir()
    local node = self:_selected_node()
    if not node then return self._cwd end
    if node.is_dir then return node.path end
    return IDE and IDE.fs:dirname(node.path) or vim.fs.dirname(node.path)
end

--- Navigate to a path after a tree rebuild, updating the component state.
---@param path string
function FileTree:_navigate_to_path(path)
    local s = self._component_instance and self._component_instance.ctx.props._state or {}
    for i, node in ipairs(self._tree) do
        if node.path == path then
            if s.setSelected then s.setSelected(i) end
            self:_rerender()
            return
        end
    end
    self:_rerender()
end

--- Refresh the tree, preserving selection as best as possible.
function FileTree:_refresh()
    local sel_path = self:_selected_node() and self:_selected_node().path
    self._tree = build_tree(self._cwd, self._expanded, self._show_hidden)

    if sel_path then
        self:_navigate_to_path(sel_path)
        return
    end

    -- Clamp selection
    local s = self._component_instance and self._component_instance.ctx.props._state or {}
    local sel = s.selected or 1
    if sel > #self._tree then
        if s.setSelected then s.setSelected(math.max(1, #self._tree)) end
    end
    self:_rerender()
end

--- Toggle hidden files visibility.
function FileTree:_toggle_hidden()
    self._show_hidden = not self._show_hidden
    self:_refresh()
end

--- Create a new file or directory.
function FileTree:_create()
    local dir = self:_context_dir()
    local ft = self

    IDE.ui:input('New file (end with / for directory): ', function(name)
        if not name or name == '' then return end

        local path = IDE.fs:join(dir, name)

        if IDE.fs:exists(path) then
            IDE.ui:warn('Already exists: ' .. name)
            return
        end

        if name:sub(-1) == '/' then
            -- Create directory
            IDE.fs:mkdir(path:sub(1, -2))
            IDE.ui:info('Created directory: ' .. name)
        else
            -- Create file, open in editor, and dismiss tree (#837, #1016)
            -- Without hiding, tree and newly-opened file coexist (dual-state confusion)
            IDE.fs:write(path, '')
            IDE.ui:info('Created file: ' .. name)
            require('ide.Buffer').open(path)
            ft:hide()  -- dismiss tree so editor takes focus
            return      -- tree is closed; no need to refresh it
        end

        -- Expand parent so the new entry is visible
        ft._expanded[dir] = true
        ft._tree = build_tree(ft._cwd, ft._expanded, ft._show_hidden)
        ft:_navigate_to_path(name:sub(-1) == '/' and path:sub(1, -2) or path)
    end)
end

--- Delete the selected file or directory.
function FileTree:_delete()
    local node = self:_selected_node()
    if not node then return end

    local name = IDE and IDE.fs:basename(node.path) or vim.fs.basename(node.path)
    local label = node.is_dir and ('directory "' .. name .. '"') or ('"' .. name .. '"')
    local ft = self

    -- Check for open buffers with unsaved changes before confirming (#1010)
    local modified_bufs = {}
    for buf in IDE.buffers:iter() do
        if buf:is_valid() and buf:is_modified() then
            local bp = buf:path()
            if bp and (bp == node.path or bp:sub(1, #node.path + 1) == node.path .. '/') then
                modified_bufs[#modified_bufs + 1] = buf
            end
        end
    end
    local confirm_msg = 'Delete ' .. label .. '?'
    if #modified_bufs > 0 then
        confirm_msg = 'Delete ' .. label .. '?\nWARNING: ' .. #modified_bufs ..
            ' open buffer(s) have unsaved changes and will lose them.'
    end

    IDE.ui:confirm(confirm_msg, function(yes)
        if not yes then return end

        local ok, err
        if node.is_dir then
            ok, err = IDE.fs:delete_recursive(node.path)
        else
            ok, err = IDE.fs:delete(node.path)
        end

        if not ok then
            IDE.ui:error('Delete failed: ' .. (err or 'unknown error'))
            return
        end

        -- Clear clipboard if it references the deleted path
        if ft._clipboard and ft._clipboard.path == node.path then
            ft._clipboard = nil
        end

        IDE.ui:info('Deleted: ' .. name)
        ft:_refresh()
    end)
end

--- Rename the selected file or directory.
function FileTree:_rename()
    local node = self:_selected_node()
    if not node then return end

    local old_name = IDE and IDE.fs:basename(node.path) or vim.fs.basename(node.path)
    local dir = IDE and IDE.fs:dirname(node.path) or vim.fs.dirname(node.path)
    local ft = self

    IDE.ui:input('Rename: ', function(new_name)
        if not new_name or new_name == '' or new_name == old_name then return end

        local new_path = IDE.fs:join(dir, new_name)

        if IDE.fs:exists(new_path) then
            IDE.ui:warn('Already exists: ' .. new_name)
            return
        end

        local ok, err = IDE.fs:rename(node.path, new_path)
        if not ok then
            IDE.ui:error('Rename failed: ' .. (err or 'unknown error'))
            return
        end

        -- Update clipboard reference if renamed file was in clipboard
        if ft._clipboard and ft._clipboard.path == node.path then
            ft._clipboard.path = new_path
        end

        -- Update any open buffers pointing to the old path (#1009)
        -- Without this, open buffers retain the old filename — dangling reference
        local old_path = node.path
        for buf in IDE.buffers:iter() do
            if buf:is_valid() and buf:path() == old_path then
                pcall(function() buf:set_name(new_path) end)
                buf:set_option('modified', false)  -- rename is not a content change
            end
        end

        -- Notify LSP about the rename
        if IDE.lsp then
            IDE.lsp:notify_file_renamed(old_path, new_path)
        end

        IDE.ui:info(old_name .. ' -> ' .. new_name)
        ft._tree = build_tree(ft._cwd, ft._expanded, ft._show_hidden)
        ft:_navigate_to_path(new_path)
    end, { default = old_name })
end

--- Copy the selected node's path to the system clipboard.
function FileTree:_yank_path()
    local node = self:_selected_node()
    if not node then return end

    IDE.ui:copy_to_clipboard(node.path)
    IDE.ui:info('Copied path: ' .. node.path)
end

--- Mark the selected node for copying.
function FileTree:_copy_to_clipboard()
    local node = self:_selected_node()
    if not node then return end

    self._clipboard = { path = node.path, op = 'copy' }
    local name = IDE and IDE.fs:basename(node.path) or vim.fs.basename(node.path)
    IDE.ui:info('Copied: ' .. name)
    self:_update_footer()
end

--- Mark the selected node for moving (cut).
function FileTree:_cut_to_clipboard()
    local node = self:_selected_node()
    if not node then return end

    self._clipboard = { path = node.path, op = 'cut' }
    local name = IDE and IDE.fs:basename(node.path) or vim.fs.basename(node.path)
    IDE.ui:info('Cut: ' .. name)
    self:_update_footer()
end

--- Paste the clipboard file/directory into the current context directory.
function FileTree:_paste()
    if not self._clipboard then
        IDE.ui:warn('Nothing in clipboard')
        return
    end

    local src = self._clipboard.path
    if not IDE.fs:exists(src) then
        IDE.ui:error('Source no longer exists: ' .. src)
        self._clipboard = nil
        self:_update_footer()
        return
    end

    local dest_dir = self:_context_dir()
    local name = IDE and IDE.fs:basename(src) or vim.fs.basename(src)
    local dest = IDE.fs:join(dest_dir, name)

    -- Handle name conflict: add _copy suffix
    if IDE.fs:exists(dest) and dest ~= src then
        local base = name:match('^(.+)%.[^.]+$')
        local ext = name:match('%.([^.]+)$')
        if base and ext then
            dest = IDE.fs:join(dest_dir, base .. '_copy.' .. ext)
        else
            dest = IDE.fs:join(dest_dir, name .. '_copy')
        end
    end

    local ft = self
    local ok, err

    if self._clipboard.op == 'copy' then
        if IDE.fs:is_directory(src) then
            ok, err = ft:_copy_directory_recursive(src, dest)
        else
            ok, err = IDE.fs:copy(src, dest)
        end
        if not ok then
            IDE.ui:error('Copy failed: ' .. (err or 'unknown error'))
            return
        end
        IDE.ui:info('Pasted copy: ' .. (IDE.fs:basename(dest)))
    else
        -- Cut = move
        ok, err = IDE.fs:rename(src, dest)
        if not ok then
            IDE.ui:error('Move failed: ' .. (err or 'unknown error'))
            return
        end
        -- Update open buffers pointing to the moved file — same fix as rename (#1020).
        for buf in IDE.buffers:iter() do
            if buf:is_valid() and buf:path() == src then
                pcall(function() buf:set_name(dest) end)
                buf:set_option('modified', false)
            end
        end
        if IDE.lsp then
            IDE.lsp:notify_file_renamed(src, dest)
        end
        self._clipboard = nil
        IDE.ui:info('Moved: ' .. name)
    end

    ft._expanded[dest_dir] = true
    ft._tree = build_tree(ft._cwd, ft._expanded, ft._show_hidden)
    ft:_navigate_to_path(dest)
end

--- Recursively copy a directory.
---@param src string
---@param dest string
---@return boolean, string|nil
function FileTree:_copy_directory_recursive(src, dest)
    IDE.fs:mkdir(dest)
    local entries = IDE.fs:list(src)
    for _, entry in ipairs(entries) do
        local s = IDE.fs:join(src, entry.name)
        local d = IDE.fs:join(dest, entry.name)
        if entry.type == 'directory' then
            local ok, err = self:_copy_directory_recursive(s, d)
            if not ok then return false, err end
        else
            local ok, err = IDE.fs:copy(s, d)
            if not ok then return false, err end
        end
    end
    return true, nil
end

function FileTree:hide()
    if self._component_instance then
        C.unmount(self._component_instance)
        self._component_instance = nil
    end
    Panel.hide(self)
end

function FileTree:close()
    self:hide()
end

function FileTree:is_visible()
    return self._mounted
end

function FileTree:toggle()
    if self:is_visible() then
        self:hide()
    else
        self:show()
    end
end

function FileTree:__tostring()
    return string.format('FileTree(%s, %d nodes)', self._cwd, #self._tree)
end

return FileTree
