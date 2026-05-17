-- KeyManager: keymap registration abstraction.
-- Owns all keymap registration. Uses the KeyHint toolkit component
-- to show available keymaps when a prefix key is paused on.

local KeyHint = require 'ide.toolkit.KeyHint'

local KeyManager = Class('KeyManager')

function KeyManager:init()
    self._maps = {}
    self._hint = KeyHint()

    local Highlight = require 'ide.Highlight'
    Highlight('IDEKeyHintKey'):fg('#7dcfff'):bold():as_default():define()
    Highlight('IDEKeyHintDesc'):fg('#c0caf5'):as_default():define()
    Highlight('IDEKeyHintIcon'):fg('#bb9af7'):as_default():define()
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

    -- F1 toggles key hints (always available)
    vim.keymap.set('n', '<F1>', function()
        if km._hint:is_visible() then
            km:dismiss_hints()
        else
            km:show_hints('<leader>', 'n')
        end
    end, { desc = 'Toggle key hints', silent = true })

    -- F1 in visual mode shows visual-mode leader hints
    vim.keymap.set('v', '<F1>', function()
        if km._hint:is_visible() then
            km:dismiss_hints()
        else
            km:show_hints('<leader>', 'x')
        end
    end, { desc = 'Toggle key hints', silent = true })

    -- Leader key which-key popup.
    -- Use Neovim's native WhichKey event (available in Nvim 0.12+)
    -- which fires when a prefix key times out without a completion.
    local Timer = require 'ide.Timer'
    local ns = vim.api.nvim_create_namespace('ide_key_hints')

    -- Neovim fires WhichKey autocmd when operator/leader waits for next key
    pcall(function()
        vim.api.nvim_create_autocmd('WhichKey', {
            callback = function(args)
                local key = args.data and args.data.keys or ''
                if key == ' ' or key == '<Space>' then
                    Timer.defer(function() km:show_hints('<leader>', 'n') end)
                end
            end,
        })
    end)

    -- Fallback for older Neovim: use a direct mapping with timer
    if not vim.fn.exists('##WhichKey') or vim.fn.exists('##WhichKey') == 0 then
        vim.on_key(function(key)
            if km._hint:is_visible() then
                Timer.defer(function() km:dismiss_hints() end)
                return
            end
            if key == ' ' and vim.fn.mode() == 'n' then
                if km._leader_timer then km._leader_timer:stop() end
                km._leader_timer = Timer.delay(vim.o.timeoutlen + 50, function()
                    if vim.fn.mode() == 'n' then
                        km:show_hints('<leader>', 'n')
                    end
                end)
            elseif key ~= '' and km._leader_timer then
                km._leader_timer:stop()
                km._leader_timer = nil
            end
        end, ns)
    else
        -- Just dismiss on any key when hints are visible
        vim.on_key(function()
            if km._hint:is_visible() then
                Timer.defer(function() km:dismiss_hints() end)
            end
        end, ns)
    end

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

--- Get the contents of a named register.
---@param name string # register name (e.g. 'a', '+', '"')
---@return string
function KeyManager:get_register(name)
    return vim.fn.getreg(name, 1)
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
