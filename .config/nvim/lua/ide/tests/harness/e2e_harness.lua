-- harness/e2e_harness.lua — Playwright-like E2E test harness.
--
-- Each E2E test file runs against a FULLY ISOLATED tmux session with a fresh
-- Neovim instance. The session is created before the first test in the file
-- and destroyed after the last. Tests within a file share the session.
--
-- Test file shape:
--   return function(E)
--     -- E provides: test(), suite(), fixture_path()
--     -- Each test() receives (ctx) where ctx is the live session
--
--     E.test('leader popup stays open', function(ctx)
--       ctx:edit(E.fixture('sample.go'))
--       ctx:wait(500)
--       ctx:send_keys('Space')
--       ctx:assert_has_float(ctx:capture_after(500), 'popup must appear')
--       ctx:wait(3000)
--       ctx:assert_has_float(ctx:capture(), 'popup must STILL be open at 3s')
--       ctx:send_keys('Escape')
--     end)
--   end
--
-- Usage from run.lua / :IDETest e2e:
--   local E = require 'ide.tests.harness.e2e_harness'
--   local results = E.run_file('/path/to/whichkey_test.lua')

local E = {}

-- ── Fixture paths (shared with ide_harness) ──────────────────────

E.fixture_dir = vim.fs.joinpath(
    vim.fn.stdpath('config') --[[@as string]],
    'lua', 'ide', 'test_fixtures'
)

---@param name string
---@return string
function E.fixture(name)
    return vim.fs.joinpath(E.fixture_dir, name)
end

function E.project_fixture(project, name)
    return vim.fs.joinpath(E.fixture_dir, project, name)
end

-- ── Session context ─────────────────────────────────────────────

--- Start an isolated Neovim session in a new detached tmux session.
--- The caller is responsible for calling ctx:destroy() when done.
---@param opts? { width?: integer, height?: integer, startup_wait?: integer, extra_args?: string[] }
---@return table ctx  live session context
function E.start_session(opts)
    opts = opts or {}
    if not vim.env.TMUX then
        error('E2E tests require a tmux session. Start Neovim inside tmux.', 2)
    end

    local session = 'ide_e2e_' .. math.floor(vim.uv.now())
    local width   = opts.width or 220
    local height  = opts.height or 50
    local nvim_args = opts.extra_args or {}
    local snapshot_dir = opts.snapshot_dir or '/tmp/ide_e2e_snapshots'

    -- Build nvim command — skip plugins during E2E by default unless full=true
    local cmd = { 'nvim', '--headless' }
    if opts.full then
        cmd = { 'nvim' }
    end
    for _, a in ipairs(nvim_args) do cmd[#cmd + 1] = a end

    -- Start detached tmux session
    local create_cmd = {
        'tmux', 'new-session', '-d', '-s', session,
        '-x', tostring(width), '-y', tostring(height),
    }
    for _, c in ipairs(cmd) do create_cmd[#create_cmd + 1] = c end
    local r = vim.system(create_cmd):wait(8000)
    if r.code ~= 0 then
        error('Failed to create tmux session: ' .. (r.stderr or ''), 2)
    end

    -- Wait for Neovim to start
    vim.wait(opts.startup_wait or 2000, function() return false end)

    -- Build context object
    local ctx = {
        _session      = session,
        _snapshot_dir = snapshot_dir,
        _last_snap    = '',
    }

    -- ── Input ───────────────────────────────────────────────────

    --- Send key sequences (tmux interprets special names like Enter, Escape, Space).
    ---@param keys string   e.g. 'Space', 'Escape', 'C-p'
    function ctx:send_keys(keys)
        vim.system({ 'tmux', 'send-keys', '-t', self._session, keys }):wait(3000)
    end

    --- Send raw literal text without tmux key-name interpretation.
    ---@param text string
    function ctx:send_text(text)
        vim.system({ 'tmux', 'send-keys', '-t', self._session, '-l', text }):wait(3000)
    end

    --- Type a Vim command (prefixes with : and sends Enter).
    ---@param cmd string  e.g. 'edit /tmp/foo.lua'
    function ctx:vim_cmd(cmd)
        self:send_keys(':')
        self:send_text(cmd)
        self:send_keys('Enter')
        self:wait(300)
    end

    --- Open a file in Neovim.
    ---@param path string
    ---@param ms? integer  wait after open
    function ctx:edit(path, ms)
        self:vim_cmd('edit ' .. path)
        self:wait(ms or 500)
    end

    --- Ensure normal mode (double Escape).
    function ctx:ensure_normal()
        self:send_keys('Escape')
        self:wait(80)
        self:send_keys('Escape')
        self:wait(80)
    end

    -- ── Timing ──────────────────────────────────────────────────

    ---@param ms integer
    function ctx:wait(ms)
        vim.wait(ms, function() return false end)
    end

    -- ── Capture ──────────────────────────────────────────────────

    --- Capture the current pane content (plain text, no ANSI).
    ---@return string
    function ctx:capture()
        local r = vim.system(
            { 'tmux', 'capture-pane', '-t', self._session, '-p' },
            { text = true }
        ):wait(5000)
        self._last_snap = r.stdout or ''
        return self._last_snap
    end

    --- Capture with ANSI color codes preserved.
    ---@return string
    function ctx:capture_color()
        local r = vim.system(
            { 'tmux', 'capture-pane', '-t', self._session, '-e', '-p' },
            { text = true }
        ):wait(5000)
        return r.stdout or ''
    end

    --- Wait then capture (most common pattern).
    ---@param ms integer
    ---@return string
    function ctx:capture_after(ms)
        self:wait(ms)
        return self:capture()
    end

    --- Force a redraw and capture.
    ---@return string
    function ctx:redraw_capture()
        self:vim_cmd('redraw!')
        self:wait(100)
        return self:capture()
    end

    --- Save a snapshot to disk for debugging.
    ---@param name string  snapshot name (no extension)
    ---@param snap? string  content (defaults to last captured)
    ---@return string snap  the saved content
    function ctx:snapshot(name, snap)
        snap = snap or self._last_snap
        vim.fn.mkdir(self._snapshot_dir, 'p')
        local path = self._snapshot_dir .. '/' .. name .. '.txt'
        local f = io.open(path, 'w')
        if f then f:write(snap); f:close() end
        return snap
    end

    -- ── Screen region extractors ─────────────────────────────────

    --- Last non-empty line (typically the statusline).
    ---@param snap? string
    ---@return string
    function ctx:statusline(snap)
        snap = snap or self._last_snap
        local lines = vim.split(snap, '\n')
        for i = #lines, 1, -1 do
            if lines[i] and lines[i]:match('%S') then return lines[i] end
        end
        return ''
    end

    --- First line (typically tabline / menubar).
    ---@param snap? string
    ---@return string
    function ctx:tabline(snap)
        snap = snap or self._last_snap
        return (vim.split(snap, '\n')[1] or '')
    end

    --- Second line (winbar if present).
    ---@param snap? string
    ---@return string
    function ctx:winbar(snap)
        snap = snap or self._last_snap
        return (vim.split(snap, '\n')[2] or '')
    end

    -- ── Assertions ───────────────────────────────────────────────

    --- Assert the pane contains a floating window (border characters present).
    ---@param snap? string
    ---@param msg? string
    function ctx:assert_has_float(snap, msg)
        snap = snap or self._last_snap
        local has = snap:match('[│┃╎┤├]') ~= nil
        if not has then
            error((msg or 'expected floating window') .. '\npane:\n' .. snap:sub(1, 400), 2)
        end
    end

    --- Assert no floating window is present.
    ---@param snap? string
    ---@param msg? string
    function ctx:assert_no_float(snap, msg)
        snap = snap or self._last_snap
        -- Count lines that look like float borders (│ at start/end)
        local border_lines = 0
        for _, line in ipairs(vim.split(snap, '\n')) do
            if line:match('^%s*│') and line:match('│%s*$') then
                border_lines = border_lines + 1
            end
        end
        if border_lines >= 2 then
            error((msg or 'expected no floating window') .. '\npane:\n' .. snap:sub(1, 400), 2)
        end
    end

    --- Assert the pane does NOT contain Neovim error patterns.
    ---@param snap? string
    ---@param context? string  description of what was just done
    function ctx:assert_screen_clean(snap, context)
        snap = snap or self._last_snap
        local patterns = {
            'E5113', 'E5108', 'E1513', 'E5107', 'E5560',
            'stack traceback:',
            'Error executing',
            'Error in autocmd',
            'attempt to index',
            'attempt to call',
        }
        for _, p in ipairs(patterns) do
            if snap:find(p, 1, true) then
                error(string.format(
                    'Screen error%s: found %q\npane:\n%s',
                    context and (' after ' .. context) or '',
                    p,
                    snap:sub(1, 600)
                ), 2)
            end
        end
    end

    --- Assert the color capture has RGB ANSI codes (syntax highlighting active).
    ---@param msg? string
    function ctx:assert_has_colors(msg)
        local snap = self:capture_color()
        if not snap:find('38;2;') then
            error((msg or 'expected RGB color codes in pane'), 2)
        end
    end

    --- Assert the pane contains a literal string.
    ---@param text string
    ---@param snap? string
    ---@param msg? string
    function ctx:assert_contains(text, snap, msg)
        snap = snap or self._last_snap
        if not snap:find(text, 1, true) then
            error(string.format(
                '%s: expected %q in pane\n%s',
                msg or 'assert_contains', text, snap:sub(1, 400)
            ), 2)
        end
    end

    --- Assert the pane does NOT contain a literal string.
    ---@param text string
    ---@param snap? string
    ---@param msg? string
    function ctx:assert_not_contains(text, snap, msg)
        snap = snap or self._last_snap
        if snap:find(text, 1, true) then
            error(string.format(
                '%s: did not expect %q in pane\n%s',
                msg or 'assert_not_contains', text, snap:sub(1, 400)
            ), 2)
        end
    end

    --- Assert the pane matches a Lua pattern.
    ---@param pattern string
    ---@param snap? string
    ---@param msg? string
    function ctx:assert_matches(pattern, snap, msg)
        snap = snap or self._last_snap
        if not snap:match(pattern) then
            error(string.format(
                '%s: pane did not match %q\n%s',
                msg or 'assert_matches', pattern, snap:sub(1, 400)
            ), 2)
        end
    end

    -- ── Lifecycle ─────────────────────────────────────────────────

    --- Kill the tmux session and clean up.
    function ctx:destroy()
        pcall(function()
            vim.system({ 'tmux', 'kill-session', '-t', self._session }):wait(3000)
        end)
    end

    return ctx
end

-- ── File runner ───────────────────────────────────────────────────

--- Run an E2E test file in an isolated session.
--- The file returns function(E_module) — E_module has E.test(), E.suite(),
--- E.fixture(), and the session ctx is passed to each test function.
---@param path string
---@param opts? table  passed to start_session
---@return table summary  { passed, failed, total, failures }
function E.run_file(path, opts)
    local Runner = require 'ide.tests.harness.runner'
    local file_ctx = Runner.new_context()

    -- Load the E2E test module
    local fn, load_err = loadfile(path)
    if not fn then
        file_ctx.results[1] = { name = 'LOAD: ' .. path, passed = false, error = tostring(load_err) }
        file_ctx.failed = 1
        return file_ctx:summary()
    end

    -- The E2E module builds test definitions first (no session needed yet)
    local tests  = {}   -- { name, fn }
    local suites = {}   -- stack

    local e_ctx = {}    -- what the file sees as its "E" module

    e_ctx.fixture         = E.fixture
    e_ctx.project_fixture = E.project_fixture
    e_ctx.fixture_dir     = E.fixture_dir

    function e_ctx.test(name, fn)
        local prefix = table.concat(suites, ' / ')
        local full = prefix ~= '' and (prefix .. ' > ' .. name) or name
        tests[#tests + 1] = { name = full, fn = fn }
    end

    function e_ctx.suite(name, fn)
        suites[#suites + 1] = name
        fn()
        suites[#suites] = nil
    end

    -- Collect test definitions
    local ok, def_err = pcall(function()
        local test_definer = fn()  -- module returns function(e_ctx)
        if type(test_definer) == 'function' then
            test_definer(e_ctx)
        end
    end)
    if not ok then
        file_ctx.results[1] = { name = 'DEFINE: ' .. path, passed = false, error = tostring(def_err) }
        file_ctx.failed = 1
        return file_ctx:summary()
    end

    if #tests == 0 then
        return file_ctx:summary()   -- nothing to run
    end

    -- Start ONE shared session for this file
    local session_ok, session_or_err = pcall(E.start_session, opts)
    if not session_ok then
        file_ctx.results[1] = {
            name   = 'SESSION_START',
            passed = false,
            error  = tostring(session_or_err),
        }
        file_ctx.failed = 1
        return file_ctx:summary()
    end
    local session = session_or_err

    -- Run each test in the shared session
    for _, t in ipairs(tests) do
        local test_ok, test_err = pcall(t.fn, session)
        local result = { name = t.name, passed = test_ok, error = not test_ok and tostring(test_err) or nil }
        file_ctx.results[#file_ctx.results + 1] = result
        if test_ok then
            file_ctx.passed = file_ctx.passed + 1
        else
            file_ctx.failed = file_ctx.failed + 1
        end
        -- Ensure clean state between tests
        pcall(function() session:ensure_normal() end)
        pcall(function() session:wait(100) end)
    end

    -- Tear down the session
    pcall(function() session:destroy() end)

    return file_ctx:summary()
end

return E
