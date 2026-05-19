-- harness/ide_harness.lua — Neovim-side test helpers.
-- Provides fixture management, editor state helpers, and IDE-specific
-- assertion utilities for unit and integration tests running inside Neovim.
--
-- Usage inside a test file:
--   return function(ctx)
--     local H = require 'ide.tests.harness.ide_harness'
--     ctx:suite('Buffer: file ops', function()
--       ctx:test('save writes to disk', function()
--         local buf = H.open_fix('sample.go')
--         -- ... test with buf ...
--         H.close_fix()
--       end)
--     end)
--   end

local H = {}

-- ── Fixture paths ────────────────────────────────────────────────

H.fixture_dir = vim.fs.joinpath(vim.fn.stdpath('config') --[[@as string]], 'lua', 'ide', 'test_fixtures')

--- Absolute path to a fixture file.
---@param name string  e.g. 'sample.go', 'broken.lua'
---@return string
function H.fixture(name)
    return vim.fs.joinpath(H.fixture_dir, name)
end

--- Absolute path to a file inside a project fixture.
---@param project string  e.g. 'go_project', 'ts_project'
---@param name string     e.g. 'main.go'
---@return string
function H.project_fixture(project, name)
    return vim.fs.joinpath(H.fixture_dir, project, name)
end

-- ── Editor state helpers ────────────────────────────────────────

--- Ensure the editor is in a clean normal-mode state.
--- Closes floats, exits insert mode, unlocks any fixed buffers.
function H.ensure_normal()
    pcall(vim.cmd, 'stopinsert')
    -- Close any floating windows
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
        if ok and cfg.relative and cfg.relative ~= '' then
            pcall(vim.api.nvim_win_close, win, true)
        end
    end
    -- Switch to a non-floating window
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
        if ok and (not cfg.relative or cfg.relative == '') then
            pcall(vim.api.nvim_set_current_win, win)
            break
        end
    end
    -- Unlock winfixbuf on all windows
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        pcall(function() vim.wo[win].winfixbuf = false end)
    end
end

--- Open a single fixture file and wait for it to load.
---@param name string   fixture filename (e.g. 'sample.go')
---@param ms? integer   wait ms after opening (default 300)
---@return integer bufnr
function H.open_fix(name, ms)
    H.ensure_normal()
    local path = H.fixture(name)
    -- Wipe any existing buffer for this path
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(buf)
            and vim.api.nvim_buf_get_name(buf):find(name, 1, true) then
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
    end
    vim.cmd('edit ' .. path)
    vim.wait(ms or 300, function() return false end)
    return vim.api.nvim_get_current_buf()
end

--- Open a file inside a project fixture.
---@param project string
---@param name string
---@param ms? integer
---@return integer bufnr
function H.open_project_fix(project, name, ms)
    H.ensure_normal()
    local path = H.project_fixture(project, name)
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(buf)
            and vim.api.nvim_buf_get_name(buf):find(name, 1, true) then
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
    end
    vim.cmd('edit ' .. path)
    vim.wait(ms or 1000, function() return false end)
    return vim.api.nvim_get_current_buf()
end

--- Close the fixture buffer (bdelete!).
function H.close_fix()
    H.ensure_normal()
    pcall(vim.cmd, 'bdelete!')
end

--- Wait for an extension to register (up to timeout ms).
---@param name string   extension name e.g. 'GitSigns'
---@param timeout? integer  ms to wait (default 500)
---@return table ext
function H.assert_ext(name, timeout)
    vim.wait(timeout or 500, function()
        return IDE and IDE:extension(name) ~= nil
    end)
    local ext = IDE and IDE:extension(name)
    assert(ext ~= nil, 'Extension ' .. name .. ' must be registered')
    return ext
end

--- Create a temporary scratch buffer (listed=false, auto-deleted on close).
---@param lines? string[]
---@return table buf  Buffer instance
function H.scratch_buf(lines)
    local Buffer = require 'ide.Buffer'
    local buf = Buffer.create({ listed = false, scratch = true })
    if lines then buf:set_lines(0, -1, lines) end
    return buf
end

--- Create a temp file on disk for testing file operations.
---@param content string
---@param suffix? string  file extension (default '.lua')
---@return string path
function H.temp_file(content, suffix)
    suffix = suffix or '.lua'
    local path = vim.fn.tempname() .. suffix
    local f = io.open(path, 'w')
    if f then f:write(content); f:close() end
    return path
end

-- ── Error capture ───────────────────────────────────────────────

local _orig_notify = nil
local _captured    = {}

--- Start capturing vim.notify ERROR messages.
function H.start_capture()
    _captured = {}
    _orig_notify = vim.notify
    vim.notify = function(msg, level)
        if level == vim.log.levels.ERROR then
            _captured[#_captured + 1] = msg
        end
    end
end

--- Stop capturing and restore vim.notify.
---@return string[] captured_errors
function H.stop_capture()
    if _orig_notify then
        vim.notify = _orig_notify
        _orig_notify = nil
    end
    return _captured
end

--- Assert no ERROR-level notifications were emitted.
function H.assert_no_errors()
    if #_captured > 0 then
        error('unexpected errors: ' .. _captured[1], 2)
    end
end

-- ── LSP / async helpers ─────────────────────────────────────────

--- Wait for at least one LSP client to attach to bufnr.
---@param bufnr integer
---@param timeout? integer ms (default 5000)
---@return boolean  true if client attached
function H.wait_for_lsp(bufnr, timeout)
    return vim.wait(timeout or 5000, function()
        return #vim.lsp.get_clients({ bufnr = bufnr }) > 0
    end)
end

--- Wait for IDELspReady for a given buffer.
---@param bufnr integer
---@param timeout? integer ms
---@return boolean
function H.wait_for_lsp_ready(bufnr, timeout)
    local ready = false
    local id = vim.api.nvim_create_autocmd('User', {
        pattern  = 'IDELspReady',
        callback = function(ev)
            if ev.data and ev.data.buf == bufnr then ready = true end
        end,
    })
    vim.wait(timeout or 8000, function() return ready end)
    pcall(vim.api.nvim_del_autocmd, id)
    return ready
end

return H
