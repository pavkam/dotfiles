-- hooks.lua: React-like hooks for function components.
-- Provides useState, useMemo, useCallback, useEffect for declarative UI.
--
-- Usage:
--   local h = require('ide.toolkit.hooks')
--   local function MyComponent(props)
--     local count, setCount = h.useState(0)
--     local doubled = h.useMemo(function() return count * 2 end, { count })
--     h.useEffect(function()
--       print('count changed to', count)
--       return function() print('cleanup') end
--     end, { count })
--     return { type = 'text', text = tostring(doubled) }
--   end

local M = {}

-- ── IDE event naming convention ─────────────────────────────────
-- IDE classes fire vim User autocmds to announce state changes:
--   vim.api.nvim_exec_autocmds('User', { pattern = 'IDEThemeChanged', data = {name=...} })
-- Hooks subscribe via useAutoCmd({'User', pattern='IDEXxx'}, fn).
-- No internal signal bus needed — vim's autocmd system IS the bus.

-- Internal state: current component context during render
local _current_ctx = nil
local _hook_index = 0
local _batching = false
local _batch_queue = {}

---@class HookContext
---@field hooks table[] # array of hook states
---@field effects { fn: function, deps: any[], cleanup?: function }[]
---@field dirty boolean # whether the component needs re-render
---@field render_fn function # the component function
---@field props table # current props
---@field on_dirty function|nil # callback when state changes

--- Begin a render cycle for a component.
---@param ctx HookContext
function M.begin_render(ctx)
    _current_ctx = ctx
    _hook_index = 0
end

--- End the render cycle.
function M.end_render()
    _current_ctx = nil
    _hook_index = 0
end

--- Create a new hook context for a function component.
---@param render_fn function
---@param props table
---@param on_dirty function|nil # called when state changes trigger re-render
---@return HookContext
function M.create_context(render_fn, props, on_dirty)
    return {
        hooks = {},
        effects = {},
        dirty = true,
        render_fn = render_fn,
        props = props,
        on_dirty = on_dirty,
    }
end

--- Run all pending effects after render.
---@param ctx HookContext
function M.run_effects(ctx)
    for _, effect in ipairs(ctx.effects) do
        if effect.pending then
            if effect.cleanup then
                pcall(effect.cleanup)
            end
            local cleanup = effect.fn()
            effect.cleanup = type(cleanup) == 'function' and cleanup or nil
            effect.pending = false
        end
    end
end

--- Clean up all effects.
---@param ctx HookContext
function M.cleanup(ctx)
    for _, effect in ipairs(ctx.effects) do
        if effect.cleanup then
            pcall(effect.cleanup)
            effect.cleanup = nil
        end
    end
    -- Also clean up useLayoutEffect hooks
    for _, hook in ipairs(ctx.hooks) do
        if type(hook) == 'table' and hook.cleanup then
            pcall(hook.cleanup)
            hook.cleanup = nil
        end
    end
end

-- ── Hooks ──────────────────────────────────────────────────────

--- useState: reactive state that triggers re-render on change.
---@param initial any
---@return any value, fun(new: any) setter
function M.useState(initial)
    assert(_current_ctx, 'useState must be called inside a component render')
    _hook_index = _hook_index + 1
    local idx = _hook_index
    local ctx = _current_ctx

    if ctx.hooks[idx] == nil then
        ctx.hooks[idx] = { value = initial }
    end

    local hook = ctx.hooks[idx]
    local setter = function(new_value)
        if type(new_value) == 'function' then
            new_value = new_value(hook.value)
        end
        if hook.value ~= new_value then
            hook.value = new_value
            ctx.dirty = true
            if _batching then
                _batch_queue[ctx] = ctx.on_dirty
            elseif ctx.on_dirty then
                vim.schedule(ctx.on_dirty)
            end
        end
    end

    return hook.value, setter
end

--- useMemo: memoized computation, recomputed when deps change.
---@param fn function
---@param deps any[]
---@return any
function M.useMemo(fn, deps)
    assert(_current_ctx, 'useMemo must be called inside a component render')
    _hook_index = _hook_index + 1
    local idx = _hook_index
    local ctx = _current_ctx

    if ctx.hooks[idx] == nil then
        ctx.hooks[idx] = { value = nil, deps = nil }
    end

    local hook = ctx.hooks[idx]
    local deps_changed = hook.deps == nil or not M._deps_equal(hook.deps, deps)

    if deps_changed then
        hook.value = fn()
        hook.deps = deps
    end

    return hook.value
end

--- useCallback: stable function reference, recreated when deps change.
---@param fn function
---@param deps any[]
---@return function
function M.useCallback(fn, deps)
    return M.useMemo(function() return fn end, deps)
end

--- useEffect: side effect that runs after render, with optional cleanup.
---@param fn fun(): fun()|nil # effect function, may return cleanup
---@param deps any[]|nil # dependency array (nil = run every render)
function M.useEffect(fn, deps)
    assert(_current_ctx, 'useEffect must be called inside a component render')
    _hook_index = _hook_index + 1
    local idx = _hook_index
    local ctx = _current_ctx

    if ctx.hooks[idx] == nil then
        ctx.hooks[idx] = { deps = nil }
        ctx.effects[#ctx.effects + 1] = { fn = fn, deps = deps, pending = true, hook_idx = idx }
    else
        local hook = ctx.hooks[idx]
        local should_run = deps == nil or not M._deps_equal(hook.deps, deps)
        hook.deps = deps

        for _, effect in ipairs(ctx.effects) do
            if effect.hook_idx == idx then
                effect.fn = fn
                effect.pending = should_run
                break
            end
        end
    end
end

--- useRef: mutable ref that persists across renders without triggering re-render.
---@param initial any
---@return { current: any }
function M.useRef(initial)
    assert(_current_ctx, 'useRef must be called inside a component render')
    _hook_index = _hook_index + 1
    local idx = _hook_index
    local ctx = _current_ctx

    if ctx.hooks[idx] == nil then
        ctx.hooks[idx] = { current = initial }
    end

    return ctx.hooks[idx]
end

--- useReducer: complex state management via a reducer function.
--- Like React's useReducer: (state, action) => newState.
---@param reducer fun(state: any, action: any): any
---@param initial_state any
---@return any state, fun(action: any) dispatch
function M.useReducer(reducer, initial_state)
    assert(_current_ctx, 'useReducer must be called inside a component render')
    _hook_index = _hook_index + 1
    local idx = _hook_index
    local ctx = _current_ctx

    if ctx.hooks[idx] == nil then
        ctx.hooks[idx] = { value = initial_state }
    end

    local hook = ctx.hooks[idx]
    local dispatch = function(action)
        local new_state = reducer(hook.value, action)
        if hook.value ~= new_state then
            hook.value = new_state
            ctx.dirty = true
            if _batching then
                _batch_queue[ctx] = ctx.on_dirty
            elseif ctx.on_dirty then
                vim.schedule(ctx.on_dirty)
            end
        end
    end

    return hook.value, dispatch
end

--- Context: shared state across a component tree.
---@class ReactContext
---@field _value any
---@field _subscribers function[]

--- createContext: create a context object for shared state.
---@param default_value any
---@return ReactContext
function M.createContext(default_value)
    return {
        _value = default_value,
        _subscribers = {},
        Provider = function(self, value)
            self._value = value
            for _, sub in ipairs(self._subscribers) do
                local ok, err = pcall(sub, value)
                if not ok then vim.notify('Context subscriber error: ' .. tostring(err), vim.log.levels.WARN) end
            end
        end,
    }
end

--- useContext: read a context value reactively.
--- Re-renders the component when the context value changes.
---@param context ReactContext
---@return any
function M.useContext(context)
    assert(_current_ctx, 'useContext must be called inside a component render')
    local value, setValue = M.useState(context._value)
    M.useEffect(function()
        local function on_change(new_val) setValue(new_val) end
        context._subscribers[#context._subscribers + 1] = on_change
        return function()
            for i, sub in ipairs(context._subscribers) do
                if sub == on_change then
                    table.remove(context._subscribers, i)
                    break
                end
            end
        end
    end, { context })
    return value
end

--- useLayoutEffect: like useEffect but runs synchronously after render.
--- Use for DOM measurements or synchronous side effects.
---@param fn fun(): fun()|nil
---@param deps any[]|nil
function M.useLayoutEffect(fn, deps)
    assert(_current_ctx, 'useLayoutEffect must be called inside a component render')
    _hook_index = _hook_index + 1
    local idx = _hook_index
    local ctx = _current_ctx

    if ctx.hooks[idx] == nil then
        ctx.hooks[idx] = { deps = nil, cleanup = nil }
    end

    local hook = ctx.hooks[idx]
    local should_run = deps == nil or not M._deps_equal(hook.deps, deps)
    hook.deps = deps

    if should_run then
        if hook.cleanup then pcall(hook.cleanup) end
        local cleanup = fn()
        hook.cleanup = type(cleanup) == 'function' and cleanup or nil
    end
end

--- batch: group multiple state updates into a single re-render.
--- All setState/dispatch calls inside fn() are deferred. Re-render fires once after fn() returns.
---@param fn function
function M.batch(fn)
    _batching = true
    _batch_queue = {}
    local ok, err = pcall(fn)
    _batching = false
    for _, on_dirty in pairs(_batch_queue) do
        if on_dirty then vim.schedule(on_dirty) end
    end
    _batch_queue = {}
    if not ok then error(err) end
end

-- ── IDE-specific hooks ────────────────────────────────────────

--- useKeymap: declarative keymap that is set on mount and removed on unmount.
--- Automatically re-registers when mode, lhs, or rhs changes.
---@param mode string|string[]
---@param lhs string
---@param rhs string|function
---@param opts { desc?: string, buffer?: integer, expr?: boolean }|nil
function M.useKeymap(mode, lhs, rhs, opts)
    opts = opts or {}
    M.useEffect(function()
        if IDE and IDE.keys then
            IDE.keys:map(mode, lhs, rhs, opts)
        end
        return function()
            local modes = type(mode) == 'table' and mode or { mode }
            for _, m in ipairs(modes) do
                pcall(vim.keymap.del, m, lhs, opts.buffer and { buffer = opts.buffer } or {})
            end
        end
    end, { mode, lhs, opts.buffer })
end

-- Internal autocmd primitive — private. Public API: use the named hooks below.
-- If you find yourself reaching for this, add a named hook instead.
local function _autocmd(events, callback, opts)
    opts = opts or {}
    M.useEffect(function()
        local id = vim.api.nvim_create_autocmd(events, {
            pattern = opts.pattern,
            buffer = opts.buffer,
            callback = callback,
            desc = opts.desc,
        })
        return function()
            pcall(vim.api.nvim_del_autocmd, id)
        end
    end, { events, opts.pattern, opts.buffer })
end

--- useToggle: subscribe to a config toggle value reactively.
--- Returns the current value and a setter function.
---@param name string
---@return boolean value, fun(enabled: boolean) setter
function M.useToggle(name)
    local enabled, setEnabled = M.useState(
        IDE and IDE.config and IDE.config:is_enabled(name) or false
    )
    _autocmd({ 'User' }, function(ev)
        if ev.data and ev.data.name == name then
            setEnabled(ev.data.value)
        end
    end, { pattern = 'IDEToggleChanged' })
    local setter = M.useCallback(function(value)
        if IDE and IDE.config then
            IDE.config:set_toggle(name, value)
        end
    end, { name })
    return enabled, setter
end

--- useTheme: fires callback when the colorscheme changes, with the new name.
--- Fires once immediately with the current colorscheme on mount.
---@param fn fun(name: string)
function M.useTheme(fn)
    M.useEffect(function()
        if IDE and IDE.theme then fn(IDE.theme:colorscheme()) end
    end, {})
    _autocmd({ 'User' }, function(ev)
        fn(ev.data and ev.data.name or (IDE and IDE.theme and IDE.theme:colorscheme()) or '')
    end, { pattern = 'IDEThemeChanged' })
end

--- useConfigChanged: fires callback when any config value changes.
--- Callback receives (name, value). Use useToggle for toggle-specific changes.
---@param fn fun(name: string, value: any)
function M.useConfigChanged(fn)
    _autocmd({ 'User' }, function(ev)
        if ev.data then fn(ev.data.name, ev.data.value) end
    end, { pattern = 'IDEConfigChanged' })
end

--- useBuffer: get the current buffer reactively (updates on BufEnter).
---@return table|nil # Buffer instance
function M.useBuffer()
    local Buffer = require 'ide.Buffer'
    local buf, setBuf = M.useState(Buffer.current())
    _autocmd('BufEnter', function()
        setBuf(Buffer.current())
    end)
    return buf
end

--- useLsp: get LSP clients for the current buffer reactively.
---@return table[] # array of LSP client objects
function M.useLsp()
    local buf = M.useBuffer()
    local clients, setClients = M.useState({})
    _autocmd({ 'LspAttach', 'LspDetach' }, function()
        if buf and buf:is_valid() then
            setClients(buf:lsp():clients())
        end
    end)
    return clients
end

--- useIdeFocus: fires when the IDE window gains or loses OS-level focus.
--- on_gain fires on FocusGained; on_lose fires on FocusLost.
---@param on_gain function|nil
---@param on_lose function|nil
function M.useIdeFocus(on_gain, on_lose)
    if on_gain then
        _autocmd({ 'FocusGained', 'TermClose', 'TermLeave' }, on_gain)
    end
    if on_lose then
        _autocmd('FocusLost', on_lose)
    end
end

--- useWindowFocus: fires when a NON-FLOATING window gains or loses focus (#830).
--- on_enter fires on WinEnter or InsertLeave (excluding floats).
--- on_leave fires on WinLeave or InsertEnter (excluding floats).
---@param on_enter function|nil
---@param on_leave function|nil
function M.useWindowFocus(on_enter, on_leave)
    if on_enter then
        _autocmd({ 'WinEnter', 'InsertLeave' }, function()
            if vim.api.nvim_win_get_config(vim.api.nvim_get_current_win()).relative == '' then
                on_enter()
            end
        end)
    end
    if on_leave then
        _autocmd({ 'WinLeave', 'InsertEnter' }, function()
            -- Use previous window (#805 fix context: WinLeave fires after switch)
            local prev_id = vim.fn.win_getid(vim.fn.winnr('#'))
            if vim.api.nvim_win_get_config(prev_id).relative == '' then
                on_leave()
            end
        end)
    end
end

--- useBufferEnter: fires callback when entering a buffer, passing the IDE Buffer object.
--- Callback receives the current Buffer on mount and on every BufEnter.
---@param fn fun(buf: table) callback receiving the IDE Buffer
--- useBufferEnter: fires whenever a buffer becomes active in any context —
--- switching buffers (BufEnter), opening a file from disk (BufReadPost, BufNewFile),
--- or a buffer appearing in a window (BufWinEnter). Also fires once on mount.
--- Use this any time you need to react to "the user is now working with this buffer."
---@param fn fun(buf: table) callback receiving the IDE Buffer
function M.useBufferEnter(fn)
    local Buffer = require 'ide.Buffer'
    M.useEffect(function()
        fn(Buffer.current())
    end, {})
    _autocmd({ 'BufEnter', 'BufReadPost', 'BufNewFile', 'BufWinEnter' }, function(ev)
        local buf = Buffer.get(ev.buf) or Buffer.current()
        if buf then fn(buf) end
    end)
end

--- useInsertMode: fires on_enter when entering insert mode, on_leave when leaving.
---@param on_enter function|nil
---@param on_leave function|nil
function M.useInsertMode(on_enter, on_leave)
    if on_enter then
        _autocmd('InsertEnter', on_enter)
    end
    if on_leave then
        _autocmd('InsertLeave', on_leave)
    end
end

--- useIdleBuffer: fires callback when the cursor has been idle (CursorHold/CursorHoldI).
--- Useful for expensive on-idle operations like LSP hover or diagnostics refresh.
---@param fn function
function M.useIdleBuffer(fn)
    _autocmd({ 'CursorHold', 'CursorHoldI' }, fn)
end

--- useBeforeSave: fires callback before buffer write (BufWritePre), passing IDE Buffer.
---@param fn fun(buf: table)
function M.useBeforeSave(fn)
    local Buffer = require 'ide.Buffer'
    _autocmd('BufWritePre', function(ev)
        local buf = Buffer.get(ev.buf)
        if buf then fn(buf) end
    end)
end

--- useAfterSave: fires callback after buffer write (BufWritePost), passing IDE Buffer.
---@param fn fun(buf: table)
function M.useAfterSave(fn)
    local Buffer = require 'ide.Buffer'
    _autocmd('BufWritePost', function(ev)
        local buf = Buffer.get(ev.buf)
        if buf then fn(buf) end
    end)
end

--- useLspAttached: fires on_attach when LSP attaches to a buffer, on_detach when it leaves.
--- Callbacks receive the IDE Buffer and LSP client table.
---@param on_attach fun(buf: table, client: table)|nil
---@param on_detach fun(buf: table, client: table)|nil
function M.useLspAttached(on_attach, on_detach)
    local Buffer = require 'ide.Buffer'
    if on_attach then
        _autocmd('LspAttach', function(ev)
            local buf = Buffer.get(ev.buf)
            local client = vim.lsp.get_client_by_id(ev.data and ev.data.client_id)
            if buf and client then on_attach(buf, client) end
        end)
    end
    if on_detach then
        _autocmd('LspDetach', function(ev)
            local buf = Buffer.get(ev.buf)
            local client = vim.lsp.get_client_by_id(ev.data and ev.data.client_id)
            if buf and client then on_detach(buf, client) end
        end)
    end
end

--- useKeymappings: reactively subscribe to all registered keymaps for a mode.
--- Fires callback immediately with current keymaps, then re-fires whenever any
--- keymap is registered in that mode via IDEKeymapsChanged User autocmd.
---@param mode string # e.g. 'n', 'i', 'v'
---@param fn fun(keymaps: table[]) callback receiving array of keymap objects
function M.useKeymappings(mode, fn)
    M.useEffect(function()
        fn(vim.api.nvim_get_keymap(mode))
    end, {})
    _autocmd({ 'User' }, function(ev)
        if not ev.data or ev.data.mode == mode then
            fn(vim.api.nvim_get_keymap(mode))
        end
    end, { pattern = 'IDEKeymapsChanged' })
end

--- useFileType: fires when a buffer's filetype is determined.
--- Receives the filetype string and the IDE Buffer.
---@param fn fun(ft: string, buf: table)
function M.useFileType(fn)
    local Buffer = require 'ide.Buffer'
    _autocmd('FileType', function(ev)
        local buf = Buffer.get(ev.buf)
        if buf then fn(vim.bo[ev.buf].filetype, buf) end
    end)
end

--- useBufferEdit: fires when the user edits buffer content (in normal or insert mode).
--- Use this for live features like linting-as-you-type or completion triggers.
--- Always pair with useDebouncedEffect to avoid thrashing on every keystroke.
---@param fn fun(buf: table)
function M.useBufferEdit(fn)
    local Buffer = require 'ide.Buffer'
    _autocmd({ 'TextChanged', 'TextChangedI' }, function(ev)
        local buf = Buffer.get(ev.buf)
        if buf then fn(buf) end
    end)
end

--- useBufferClose: fires when a buffer is removed from the editor.
--- Use for cleanup: releasing references, closing associated UI, etc.
---@param fn fun(buf: table)
function M.useBufferClose(fn)
    local Buffer = require 'ide.Buffer'
    _autocmd({ 'BufDelete', 'BufWipeout' }, function(ev)
        local buf = Buffer.get(ev.buf)
        if buf then fn(buf) end
    end)
end

--- useWorkspaceChanged: fires when the working directory changes (#1143).
--- Subscribes to IDEWorkspaceChanged (fired by init.lua on DirChanged) instead of
--- raw DirChanged, preserving the IDE signal layer contract.
---@param fn fun(dir: string)
function M.useWorkspaceChanged(fn)
    _autocmd({ 'User' }, function(ev)
        fn((ev.data and ev.data.dir) or vim.fn.getcwd())
    end, { pattern = 'IDEWorkspaceChanged' })
end

--- useDiagnosticsChanged: fires when LSP diagnostics change for a buffer.
--- Subscribes to IDEDiagnosticsChanged (already fired by init.lua on DiagnosticChanged)
--- instead of raw vim DiagnosticChanged (#1000). Also subscribes to IDELspReady so
--- the callback fires when LSP first becomes ready (after initial diagnostics pass).
---@param fn fun(buf: table)
function M.useDiagnosticsChanged(fn)
    local Buffer = require 'ide.Buffer'
    _autocmd({ 'User' }, function(ev)
        local bufnr = ev.data and ev.data.buf
        if not bufnr then return end
        local buf = Buffer.get(bufnr)
        if buf then fn(buf) end
    end, { pattern = 'IDEDiagnosticsChanged' })
    -- Also fire on LspReady so first-attach diagnostics land (IDELspReady carries buf)
    _autocmd({ 'User' }, function(ev)
        local bufnr = ev.data and ev.data.buf
        if not bufnr then return end
        local buf = Buffer.get(bufnr)
        if buf then fn(buf) end
    end, { pattern = 'IDELspReady' })
end

--- useBufferList: fires callbacks when buffers are opened, closed, or saved.
--- All three callbacks are optional. Callbacks receive the IDE Buffer object.
---@param opts { on_open?: fun(buf: table), on_close?: fun(buf: table), on_change?: fun(buf: table) }
function M.useBufferList(opts)
    opts = opts or {}
    local Buffer = require 'ide.Buffer'
    if opts.on_open then
        _autocmd({ 'User' }, function(ev)
            local buf = ev.data and Buffer.get(ev.data.buf)
            if buf then opts.on_open(buf) end
        end, { pattern = 'IDEBufferOpened' })
    end
    if opts.on_close then
        _autocmd({ 'User' }, function(ev)
            -- Buffer may already be invalid on close; pass the last known object if any
            local buf = ev.data and Buffer.get(ev.data.buf)
            opts.on_close(buf or ev.data)
        end, { pattern = 'IDEBufferClosed' })
    end
    if opts.on_change then
        _autocmd({ 'User' }, function(ev)
            local buf = ev.data and Buffer.get(ev.data.buf)
            if buf then opts.on_change(buf) end
        end, { pattern = 'IDEBufferChanged' })
    end
end

--- useWindowEnter: fires when any window becomes active (WinEnter via IDEWindowEnter signal).
--- Callback receives the window ID.
---@param fn fun(win_id: integer)
function M.useWindowEnter(fn)
    _autocmd({ 'User' }, function(ev)
        if ev.data and ev.data.win then fn(ev.data.win) end
    end, { pattern = 'IDEWindowEnter' })
end

--- useWindowLeave: fires when a window loses focus (WinLeave via IDEWindowLeave signal) (#1106).
--- Callback receives the window ID of the window being left.
---@param fn fun(win_id: integer)
function M.useWindowLeave(fn)
    _autocmd({ 'User' }, function(ev)
        if ev.data and ev.data.win then fn(ev.data.win) end
    end, { pattern = 'IDEWindowLeave' })
end

--- useSession: fires when the IDE session is saved or restored.
---@param on_save fun(name: string)|nil
---@param on_restore fun(name: string, buf_count: integer)|nil
function M.useSession(on_save, on_restore)
    if on_save then
        _autocmd({ 'User' }, function(ev)
            if ev.data then on_save(ev.data.name or '') end
        end, { pattern = 'IDESessionSaved' })
    end
    if on_restore then
        _autocmd({ 'User' }, function(ev)
            if ev.data then on_restore(ev.data.name or '', ev.data.buf_count or 0) end
        end, { pattern = 'IDESessionRestored' })
    end
end

--- useFormatComplete: fires after a formatter finishes running on a buffer.
--- Callback receives the IDE Buffer.
---@param fn fun(buf: table)
function M.useFormatComplete(fn)
    local Buffer = require 'ide.Buffer'
    _autocmd({ 'User' }, function(ev)
        local buf = ev.data and Buffer.get(ev.data.buf)
        if buf then fn(buf) end
    end, { pattern = 'IDEFormatComplete' })
end

--- useLintResults: fires after linting completes for a buffer.
--- Callback receives the IDE Buffer with fresh diagnostics already applied.
---@param fn fun(buf: table)
function M.useLintResults(fn)
    local Buffer = require 'ide.Buffer'
    _autocmd({ 'User' }, function(ev)
        local buf = ev.data and Buffer.get(ev.data.buf)
        if buf then fn(buf) end
    end, { pattern = 'IDELintComplete' })
end

--- useGitChanged: fires after git diff signs update for a buffer.
--- Callback receives the IDE Buffer with fresh hunk data.
---@param fn fun(buf: table)
function M.useGitChanged(fn)
    local Buffer = require 'ide.Buffer'
    _autocmd({ 'User' }, function(ev)
        local buf = ev.data and Buffer.get(ev.data.buf)
        if buf then fn(buf) end
    end, { pattern = 'IDEGitChanged' })
end

--- useMarksChanged: fires when marks are set, deleted, or cleared in any buffer (#1170).
--- Callback receives { buf?, mark? } from ev.data.
---@param fn fun(data: { buf?: integer, mark?: string })
function M.useMarksChanged(fn)
    _autocmd({ 'User' }, function(ev)
        fn(ev.data or {})
    end, { pattern = 'IDEMarksChanged' })
end

--- useQuickFixChanged: fires when the quickfix list is modified (#1170).
---@param fn fun()
function M.useQuickFixChanged(fn)
    _autocmd({ 'User' }, function()
        fn()
    end, { pattern = 'IDEQuickFixChanged' })
end

--- useMacroRecording: fires when the user starts or stops recording a macro.
--- Subscribes to IDEMacroRecordingStarted/Done signals fired by KeyManager (#1050).
--- Raw RecordingEnter/Leave bypassed the extension lifecycle and had timing issues
--- (reg_recording() could return '' immediately at RecordingEnter).
--- on_start receives the register name; on_stop receives no arguments.
---@param on_start fun(register: string)|nil
---@param on_stop fun()|nil
function M.useMacroRecording(on_start, on_stop)
    if on_start then
        _autocmd({ 'User' }, function(ev)
            local reg = (ev.data and ev.data.register) or vim.fn.reg_recording()
            on_start(reg)
        end, { pattern = 'IDEMacroRecordingStarted' })
    end
    if on_stop then
        _autocmd({ 'User' }, function() on_stop() end, { pattern = 'IDEMacroRecordingDone' })
    end
end

--- useLspReady: fires when an LSP client finishes initialization for a buffer (#911).
--- Unlike useLspAttached, this fires AFTER the client handshake completes and is
--- ready to serve requests. Callback receives { client_id, buf, name }.
---@param fn fun(info: { client_id: integer, buf: integer, name: string })
function M.useLspReady(fn)
    _autocmd({ 'User' }, function(ev)
        if ev.data then fn(ev.data) end
    end, { pattern = 'IDELspReady' })
end

--- useLspProgress: fires when an LSP server sends a progress notification (#903).
--- Useful for showing a spinner or progress bar during indexing.
---@param fn fun(data: table) # raw LSP progress data
function M.useLspProgress(fn)
    _autocmd({ 'User' }, function(ev)
        if ev.data then fn(ev.data) end
    end, { pattern = 'IDELspProgress' })
end

--- useCompletionAccepted: fires when the user accepts a completion item (#801).
--- Callback receives { word, kind, source } from the accepted completion.
---@param fn fun(item: { word: string, kind: string, source: string })
function M.useCompletionAccepted(fn)
    _autocmd({ 'User' }, function(ev)
        if ev.data then fn(ev.data) end
    end, { pattern = 'IDECompletionAccepted' })
end

--- useLayoutChanged: fires when the editor window is resized and layout needs recalculating.
--- Uses IDELayoutChanged User autocmd so OOP extensions can subscribe via ctx:on() (#832).
---@param fn fun()
function M.useLayoutChanged(fn)
    _autocmd({ 'User' }, fn, { pattern = 'IDELayoutChanged' })
end

--- useDebouncedEffect: like useEffect but debounces — only fires after
--- the deps stabilize for `delay` ms. Useful for expensive operations
--- triggered by rapidly-changing state (search input, cursor movement).
---@param fn function
---@param deps any[]
---@param delay integer # debounce delay in milliseconds
function M.useDebouncedEffect(fn, deps, delay)
    local timer_ref = M.useRef(nil)
    M.useEffect(function()
        if timer_ref.current then
            timer_ref.current:stop()
        end
        local Timer = require 'ide.Timer'
        timer_ref.current = Timer.delay(delay, function()
            fn()
        end)
        return function()
            if timer_ref.current then
                timer_ref.current:stop()
                timer_ref.current = nil
            end
        end
    end, deps)
end

--- useDebouncedState: like useState but the setter debounces updates.
--- The value updates immediately in the component, but effects/renders
--- are batched to avoid excessive re-renders.
---@param initial any
---@param delay integer # debounce delay in ms
---@return any value, fun(new: any) setter
function M.useDebouncedState(initial, delay)
    local value, setValue = M.useState(initial)
    local timer_ref = M.useRef(nil)
    -- Cancel any pending timer on component unmount (#1151/#1140).
    M.useEffect(function()
        return function()
            if timer_ref.current then
                timer_ref.current:stop()
                timer_ref.current = nil
            end
        end
    end, {})
    local setter = function(new_value)
        if timer_ref.current then timer_ref.current:stop() end
        local Timer = require 'ide.Timer'
        timer_ref.current = Timer.delay(delay, function()
            setValue(new_value)
        end)
    end
    return value, setter
end

-- ── Internal ───────────────────────────────────────────────────

--- Compare two dependency arrays for equality.
---@param a any[]
---@param b any[]
---@return boolean
function M._deps_equal(a, b)
    if a == nil or b == nil then return false end
    if #a ~= #b then return false end
    for i = 1, #a do
        if a[i] ~= b[i] then return false end
    end
    return true
end

return M
