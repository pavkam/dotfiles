-- KeyManager: keymap registration abstraction.
-- Owns all keymap registration. Uses the KeyHint toolkit component
-- to show available keymaps when a prefix key is paused on.

local KeyHint = require 'ide.toolkit.KeyHint'

local KeyManager = Class('KeyManager')

function KeyManager:init()
    self._maps = {}
    self._hint = KeyHint()
    self._dirty_modes = {}   -- modes that have changed since last flush (#908)
    self._flush_pending = false

    local Highlight = require 'ide.Highlight'
    Highlight('IDEKeyHintKey'):fg('#7dcfff'):bold():as_default():define()
    Highlight('IDEKeyHintDesc'):fg('#c0caf5'):as_default():define()
    Highlight('IDEKeyHintIcon'):fg('#bb9af7'):as_default():define()

    -- Emit IDE signals for macro recording state changes (#851, #853, #1049).
    -- IDs stored in self for future cleanup (#1147).
    -- Deferred: reg_recording() may return '' immediately at RecordingEnter before
    -- Neovim finishes setting up the recording buffer. vim.schedule ensures it's read
    -- AFTER the autocmd processing completes and the register is populated.
    self._recording_autocmds = {}
    self._recording_autocmds[1] = vim.api.nvim_create_autocmd('RecordingEnter', {
        callback = function()
            vim.schedule(function()
                local reg = vim.fn.reg_recording()
                if reg ~= '' then
                    pcall(vim.api.nvim_exec_autocmds, 'User', {
                        pattern = 'IDEMacroRecordingStarted',
                        data = { register = reg },
                        modeline = false,
                    })
                end
            end)
        end,
    })
    self._recording_autocmds[2] = vim.api.nvim_create_autocmd('RecordingLeave', {
        callback = function()
            pcall(vim.api.nvim_exec_autocmds, 'User',
                { pattern = 'IDEMacroRecordingDone', modeline = false })
        end,
    })
end

--- Get the key hint system for displaying available keymaps.
---@return KeyHint
function KeyManager:hints()
    return self._hint
end

--- Map a key to an action.
---@param mode string|string[]
---@param lhs string
---@param rhs string|function
---@param opts { desc?: string, icon?: string, buffer?: integer, silent?: boolean, expr?: boolean, noremap?: boolean, nowait?: boolean }|nil
---@return KeyManager
function KeyManager:map(mode, lhs, rhs, opts)
    opts = opts or {}

    if opts.buffer and not vim.api.nvim_buf_is_valid(opts.buffer) then
        return self
    end

    vim.keymap.set(mode, lhs, rhs, {
        desc = opts.desc,
        silent = opts.silent ~= false,
        expr = opts.expr,
        noremap = opts.noremap,
        nowait = opts.nowait,
        buffer = opts.buffer,
    })

    local modes = type(mode) == 'table' and mode or { mode }
    for _, m in ipairs(modes) do
        self._hint:register(m, lhs, opts.desc, opts.icon)
    end

    table.insert(self._maps, {
        mode = mode, lhs = lhs, rhs = rhs, opts = opts
    })

    -- Batch IDEKeymapsChanged — debounce to fire once per event-loop tick (#908, #1048).
    -- Race fix: capture dirty set BEFORE clearing and BEFORE firing autocmds.
    -- Any map() calls from within IDEKeymapsChanged subscribers will add to the
    -- NEW _dirty_modes table and get flushed in the NEXT scheduled tick.
    for _, m in ipairs(modes) do
        self._dirty_modes[m] = true
    end
    if not self._flush_pending then
        self._flush_pending = true
        vim.schedule(function()
            -- Atomically swap: capture current dirty set, give map() a fresh table
            local dirty = self._dirty_modes
            self._dirty_modes = {}
            self._flush_pending = false  -- after swap so new entries get their own flush
            for m in pairs(dirty) do
                pcall(vim.api.nvim_exec_autocmds, 'User',
                    { pattern = 'IDEKeymapsChanged', data = { mode = m }, modeline = false })
            end
        end)
    end
    return self
end

--- Register a key group (prefix label).
---@param lhs string
---@param opts { desc?: string, icon?: string, mode?: string|string[], buffer?: integer }|nil
---@return KeyManager
function KeyManager:group(lhs, opts)
    opts = opts or {}
    local modes = type(opts.mode) == 'table' and opts.mode or { opts.mode or 'n' }
    for _, m in ipairs(modes) do
        self._hint:register_group(m, lhs, opts.desc or '', opts.icon)
    end
    return self
end

--- Attach keymaps to a specific filetype.
---@param filetype string|string[]
---@param fn fun(set: fun(mode: string|string[], lhs: string, rhs: string|function, opts: table|nil))
---@param use_buffer boolean|nil
function KeyManager:attach(filetype, fn, use_buffer)
    local filetypes = type(filetype) == 'string' and { filetype } or filetype
    local attached_bufs = {}

    local id = vim.api.nvim_create_autocmd('FileType', {
        pattern = filetypes,
        callback = function(args)
            if attached_bufs[args.buf] then return end
            attached_bufs[args.buf] = true
            local self_ref = self
            fn(function(mode, lhs, rhs, opts)
                opts = opts or {}
                if use_buffer then
                    opts.buffer = args.buf
                end
                self_ref:map(mode, lhs, rhs, opts)
            end)
        end,
    })
    return function() pcall(vim.api.nvim_del_autocmd, id) end
end

--- Show key hints for a prefix.
---@param prefix string
---@param mode string|nil
function KeyManager:show_hints(prefix, mode)
    self._hint:show(prefix, mode)
end

--- Dismiss key hints.
function KeyManager:dismiss_hints()
    self._hint:dismiss()
end

--- Enable auto-show hints after prefix key timeout.
--- Intercepts the leader key to show hints if no continuation arrives.
--- Also registers visual mode hint triggers for textobject and navigation prefixes.
function KeyManager:enable_auto_hints()
    if self._auto_hints_enabled then return end
    self._auto_hints_enabled = true
    local km = self

    --- Show the which-key popup NON-BLOCKING — no getcharstr(), no event loop freeze.
    --- The popup is purely informational. All <leader>x keymaps still fire normally
    --- through Vim's own key processing within timeoutlen.
    ---
    --- Dismissal happens via three paths (NO auto-timeout):
    ---   1. Any <leader>x keymap fires → dismiss_hints() before action
    ---   2. WinLeave autocmd fires → KeyHint's internal listener closes the float
    ---   3. User presses Escape → returns to normal mode, next <leader> reopens
    ---
    --- The old auto-dismiss timer (timeoutlen + 100ms) was removed because it closed
    --- the popup while the user was still reading it — defeating the purpose of which-key.
    ---@param mode string
    local function show_leader_hints(mode)
        km:show_hints('<leader>', mode)
        vim.cmd('redraw')
    end

    -- F1 toggles key hints — display-only, no blocking
    vim.keymap.set('n', '<F1>', function()
        if km._hint:is_visible() then
            km:dismiss_hints()
        else
            show_leader_hints('n')
        end
    end, { desc = 'Toggle key hints', silent = true })

    vim.keymap.set('v', '<F1>', function()
        if km._hint:is_visible() then
            km:dismiss_hints()
        else
            show_leader_hints('x')
        end
    end, { desc = 'Toggle key hints', silent = true })

    -- <leader> shows advisory hints — does NOT block, does NOT capture keys.
    -- All <leader>x keymaps fire through normal Vim processing.
    vim.keymap.set('n', '<leader>', function()
        show_leader_hints('n')
    end, { desc = 'Show key hints', silent = true })

    vim.keymap.set('x', '<leader>', function()
        show_leader_hints('x')
    end, { desc = 'Show key hints', silent = true })

    -- Register visual mode textobject groups
    self:group('a', { desc = 'Around', mode = { 'x', 'o' } })
    self:group('i', { desc = 'Inside', mode = { 'x', 'o' } })
end

--- Convert a key notation string (e.g. '<CR>', '<Esc>') to internal terminal codes.
---@param key string
---@return string
function KeyManager:termcodes(key)
    return vim.api.nvim_replace_termcodes(key, true, true, true)
end

--- Send key sequence programmatically.
---@param keys string
---@param mode? string # default 'm'
function KeyManager:feed(keys, mode)
    vim.api.nvim_feedkeys(keys, mode or 'm', false)
end

--- Execute a normal mode command.
---@param cmd string
function KeyManager:normal(cmd)
    vim.cmd('normal! ' .. cmd)
end

--- Register a per-keystroke callback (wraps vim.on_key) (#1176).
--- Returns a cleanup function that removes the handler.
--- Extensions must call the returned cleanup in on_unregister().
---@param fn fun(char: string) # called for each key
---@param ns integer|nil  # optional namespace (Buffer.create_namespace)
---@return fun()  # call to remove the handler
function KeyManager:on_key(fn, ns)
    ns = ns or vim.api.nvim_create_namespace('ide_on_key_' .. tostring(fn))
    vim.on_key(fn, ns)
    return function()
        vim.on_key(nil, ns)
    end
end

--- Get the contents of a named register.
---@param name string # register name (e.g. 'a', '+', '"')
---@return string
function KeyManager:get_register(name)
    return vim.fn.getreg(name, 1)
end

--- Get all register contents as a table of { name, type, value } entries (#861).
--- Includes named (a-z), numbered (0-9), unnamed ("), small delete (-),
--- read-only (., %, #, :), expression (=), selection (*, +), and black hole (_).
---@return { name: string, regtype: string, value: string }[]
function KeyManager:registers()
    local result = {}
    local names = {}
    -- Named registers a-z
    for i = 97, 122 do names[#names + 1] = string.char(i) end
    -- Numbered registers 0-9
    for i = 0, 9 do names[#names + 1] = tostring(i) end
    -- Special registers
    for _, r in ipairs({ '"', '-', '.', '%', '#', ':', '=', '*', '+', '_' }) do
        names[#names + 1] = r
    end
    for _, name in ipairs(names) do
        local ok, val = pcall(vim.fn.getreg, name, 1)
        if ok and val and val ~= '' then
            result[#result + 1] = {
                name = name,
                regtype = vim.fn.getregtype(name),
                value = val,
            }
        end
    end
    return result
end

--- Get all current keymaps for a mode from Neovim (#866).
--- Read-only introspection — does NOT fire IDEKeymapsChanged.
---@param mode string # e.g. 'n', 'i', 'v'
---@return table[]
function KeyManager:get_all(mode)
    return vim.api.nvim_get_keymap(mode)
end

--- Get the register currently being recorded into, or '' if not recording.
---@return string
function KeyManager:recording()
    return vim.fn.reg_recording()
end

--- Get the current search match count.
---@param opts table|nil # options for searchcount (default: { maxcount = 999 })
---@return table # { current: integer, total: integer, ... }
function KeyManager:search_count(opts)
    return vim.fn.searchcount(opts or { maxcount = 999 })
end

--- Get the current editor mode.
---@return string # mode string (e.g. 'n', 'i', 'v')
function KeyManager:current_mode()
    return vim.fn.mode()
end

--- Get the position and dimensions of the popup completion menu.
---@return table # pum_getpos() result (row, col, width, height, etc.)
function KeyManager:popup_position()
    return vim.fn.pum_getpos()
end

--- Get the window ID of the completion preview popup (documentation).
---@return integer|nil # window ID, or nil if no preview window
function KeyManager:preview_window_id()
    local info = vim.fn.complete_info({ 'preview_winid' })
    return info and info.preview_winid or nil
end

--- Check if the popup completion menu is visible.
---@return boolean
function KeyManager:popup_visible()
    return vim.fn.pumvisible() == 1
end

---@return integer
function KeyManager:count()
    return #self._maps
end


---@return string
function KeyManager:__tostring()
    return string.format('KeyManager(%d maps)', #self._maps)
end

return KeyManager
