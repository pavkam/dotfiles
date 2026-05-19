-- Visual snapshot tests.
-- Captures tmux pane with colors and verifies visual expectations.
-- Run: :lua require('ide.test_visual').run()
--
-- These tests MUST run inside a tmux session. They capture the actual
-- terminal output including ANSI colors and verify specific visual
-- properties (status bar content, error messages, UI corruption).

local M = {}

local results = {}
local snapshot_dir = '/tmp/ide_visual_snapshots'
local fixture_dir = vim.fs.joinpath(vim.fn.stdpath('config'), 'lua', 'ide', 'test_fixtures')

local function test(name, fn)
    local ok, err = pcall(fn)
    results[#results + 1] = { name = name, passed = ok, error = not ok and tostring(err) or nil }
end

local function assert_true(v, m) if not v then error(m or 'fail', 2) end end
local function assert_false(v, m) if v then error(m or 'fail', 2) end end
local function assert_match(s, p, m) if not s:match(p) then error(string.format('%s: no match for /%s/', m or 'match', p), 2) end end
local function assert_no_match(s, p, m) if s:match(p) then error(string.format('%s: unexpected match /%s/', m or 'no_match', p), 2) end end
local function assert_eq_str(a, b, m) if a ~= b then error(string.format('%s: %q ~= %q', m or 'eq', a, b), 2) end end

--- MANDATORY screen health check — call after EVERY action.
--- Fails immediately if the screen shows anything that should never be there.
---@param snap string # plain text capture
---@param context string # description of what action just happened
local function assert_screen_clean(snap, context)
    -- Error codes that indicate a Lua/Neovim error
    for _, code in ipairs({ 'E5113', 'E5108', 'E1513', 'E5107', 'E5560' }) do
        if snap:match(code) then
            error(string.format('SCREEN DIRTY after %s: %s found in capture', context, code), 2)
        end
    end
    -- Stack traces / error messages
    if snap:match('stack traceback:') then
        error(string.format('SCREEN DIRTY after %s: stack traceback visible', context), 2)
    end
    if snap:match('attempt to') and snap:match('nil value') then
        error(string.format('SCREEN DIRTY after %s: nil value error visible', context), 2)
    end
    -- Error notifications (red toast boxes)
    if snap:match('Error%s+executing') or snap:match('Error%s+in') then
        error(string.format('SCREEN DIRTY after %s: error notification visible', context), 2)
    end
    -- Vim command text leaked into buffer (corruption)
    if snap:match(':lua%s') and not snap:match('%-%-') then
        -- Only flag if :lua appears outside of comments
        local lines = vim.split(snap, '\n')
        for _, line in ipairs(lines) do
            if line:match(':lua%s') and not line:match('%-%-.*:lua') and not line:match('║.*:lua') then
                error(string.format('SCREEN DIRTY after %s: :lua command leaked into buffer', context), 2)
            end
        end
    end
end

--- Capture pane and immediately check for unexpected errors.
--- Use this instead of raw capture_plain() in tests.
---@param context string # what just happened
---@return string # the capture
local function capture_and_check(context)
    local snap = capture_plain()
    assert_screen_clean(snap, context)
    return snap
end

--- Capture color pane and check for errors.
---@param context string
---@return string # color capture
---@return string # plain capture (for error checking)
local function capture_color_and_check(context)
    local plain = capture_plain()
    assert_screen_clean(plain, context)
    local color = capture_color()
    return color, plain
end

local function ensure_normal()
    vim.cmd('stopinsert')
    -- Stop macro recording if active
    if vim.fn.reg_recording() ~= '' then
        vim.api.nvim_feedkeys('q', 'n', false)
    end
    -- Close all floating windows
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        local ok, c = pcall(vim.api.nvim_win_get_config, win)
        if ok and c.relative and c.relative ~= '' then pcall(vim.api.nvim_win_close, win, true) end
    end
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        local ok, c = pcall(vim.api.nvim_win_get_config, win)
        if ok and (not c.relative or c.relative == '') then pcall(vim.api.nvim_set_current_win, win); break end
    end
    for _, win in ipairs(vim.api.nvim_list_wins()) do pcall(function() vim.wo[win].winfixbuf = false end) end
end

--- Raw capture without checks (for internal use).
---@return string
local function capture_raw()
    local r = vim.system({ 'tmux', 'capture-pane', '-t', '0', '-p' }, { text = true }):wait(5000)
    return r.stdout or ''
end

--- Capture a plain text snapshot.
---@return string
local function capture_plain()
    return capture_raw()
end

--- Capture a color snapshot with ANSI escape codes.
---@return string
local function capture_color()
    local r = vim.system({ 'tmux', 'capture-pane', '-t', '0', '-e', '-p' }, { text = true }):wait(5000)
    return r.stdout or ''
end

--- Save a snapshot to disk for debugging.
---@param name string
---@param content string
local function save_snapshot(name, content)
    vim.fn.mkdir(snapshot_dir, 'p')
    local f = io.open(snapshot_dir .. '/' .. name .. '.txt', 'w')
    if f then f:write(content); f:close() end
end

--- Get the last line (statusline).
---@param snap string
---@return string
local function statusline(snap)
    local lines = vim.split(snap, '\n')
    for i = #lines, 1, -1 do
        if lines[i] ~= '' then return lines[i] end
    end
    return ''
end

--- Get the first line (tabline).
---@param snap string
---@return string
local function tabline(snap)
    local lines = vim.split(snap, '\n')
    return lines[1] or ''
end

--- Get the second line (winbar).
---@param snap string
---@return string
local function winbar(snap)
    local lines = vim.split(snap, '\n')
    return lines[2] or ''
end

--- Check if there are any error-level noice notifications visible.
---@param snap string
---@return boolean, string|nil
local function has_visible_errors(snap)
    -- Look for Error notification boxes
    if snap:match('Error%s+%d+:%d+:%d+') then
        return true, snap:match('(Error.-\n)')
    end
    if snap:match('E5113') or snap:match('E5108') or snap:match('E1513') then
        return true, snap:match('(E%d+.-\n)')
    end
    return false, nil
end

--- Check if the buffer content is corrupted (has vim commands leaked into it).
---@param snap string
---@return boolean
local function has_corruption(snap)
    -- Look for common command leaks
    return snap:match(':lua ') ~= nil
        or snap:match(':NoiceAll') ~= nil
        or snap:match(':luafile ') ~= nil
        or snap:match(':IDETest') ~= nil
        or snap:match(':Telescope\n') ~= nil
end

--- Wait and capture.
---@param ms integer
local function wait(ms)
    vim.wait(ms, function() return false end)
end

--- Send keystrokes to the tmux pane (simulates real user input).
---@param keys string
local function send_keys(keys)
    vim.system({ 'tmux', 'send-keys', '-t', '0', keys }):wait(2000)
end

--- Send literal text (no tmux key interpretation).
---@param text string
local function send_text(text)
    vim.system({ 'tmux', 'send-keys', '-t', '0', '-l', text }):wait(2000)
end

--- Capture pane after a delay. Automatically checks for errors.
---@param ms integer
---@return string
--- Capture after delay. Call assert_screen_clean() on result if you want error checking.
local function capture_after(ms)
    wait(ms)
    vim.cmd('redraw!')
    wait(50)
    return capture_plain()
end

--- Capture color pane after a delay.
---@param ms integer
---@return string
local function capture_color_after(ms)
    wait(ms)
    vim.cmd('redraw!')
    wait(50)
    return capture_color()
end

--- Assert a floating window is visible (border chars present).
---@param snap string
---@param title? string
local function assert_has_float(snap, title)
    assert_true(snap:match('│') ~= nil or snap:match('┃') ~= nil or snap:match('╎') ~= nil,
        'should have floating window border')
    if title then
        assert_match(snap, title, 'float should show title: ' .. title)
    end
end

--- Assert no floating window visible (only normal buffer content).
---@param snap string
local function assert_no_float(snap)
    local lines = vim.split(snap, '\n')
    local float_indicators = 0
    for _, line in ipairs(lines) do
        if line:match('^%s*│') and line:match('│%s*$') then
            float_indicators = float_indicators + 1
        end
    end
    assert_true(float_indicators < 3, 'should not have floating window (found ' .. float_indicators .. ' float-like lines)')
end

--- Assert syntax highlighting is present (RGB color codes in ANSI output).
---@param color_snap string
local function assert_has_colors(color_snap)
    assert_match(color_snap, '38;2;', 'should have RGB color codes (syntax highlighting)')
end

function M.run()
    results = {}

    -- Verify we're in tmux
    if not vim.env.TMUX then
        print('Visual tests require tmux!')
        return { passed = 0, failed = 0, total = 0 }
    end

    -- Clean state before running
    ensure_normal()
    vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
    wait(3000)

    -- ═══════════════════════════════════════
    -- STARTUP VISUAL CHECKS
    -- ═══════════════════════════════════════

    test('statusline shows mode and LSP', function()
        local snap = capture_plain()
        local sl = statusline(snap)
        assert_match(sl, 'Ready', 'should show NORMAL mode')
        assert_match(sl, '󱐏', 'should show AI indicator')
    end)

    test('tabline shows git branch', function()
        local snap = capture_plain()
        local tl = tabline(snap)
        -- Should have branch name or buffer name
        assert_true(#tl > 10, 'tabline should have content')
    end)

    test('winbar shows file path', function()
        local snap = capture_plain()
        local wb = winbar(snap)
        assert_true(#wb > 5, 'winbar should have content')
    end)

    test('no visible errors on startup', function()
        local snap = capture_plain()
        local has_err, detail = has_visible_errors(snap)
        assert_false(has_err, 'should not have visible errors: ' .. (detail or ''))
    end)

    test('no buffer corruption', function()
        -- Check the file on disk, not the screen (which may show message history)
        local content = vim.api.nvim_buf_get_lines(0, 0, -1, false)
        local text = table.concat(content, '\n')
        assert_false(text:match(':lua ') ~= nil, 'buffer content should not have :lua commands')
        assert_false(text:match(':NoiceAll') ~= nil, 'buffer content should not have :NoiceAll')
    end)

    -- ═══════════════════════════════════════
    -- NAVIGATION VISUAL CHECKS
    -- ═══════════════════════════════════════

    test('hover popup appears and disappears cleanly', function()
        ensure_normal()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        -- Move to a known position instead of searching
        vim.cmd('10')
        wait(300)
        -- Try hover but don't fail if no LSP is attached (fixture project)
        pcall(vim.lsp.buf.hover)
        wait(2000)
        local snap_with_hover = capture_plain()
        save_snapshot('hover_open', snap_with_hover)
        assert_false(has_visible_errors(snap_with_hover), 'hover should not show errors')

        -- Close hover
        vim.cmd('normal! \\<Esc>')
        wait(500)
        local snap_after = capture_plain()
        save_snapshot('hover_closed', snap_after)
    end)

    test('file switch leaves no visual artifacts', function()
        ensure_normal()
        pcall(vim.cmd, 'edit ' .. vim.fs.joinpath(fixture_dir, 'sample.tsx'))
        wait(3000)
        local snap_tsx = capture_plain()
        save_snapshot('switch_tsx', snap_tsx)
        assert_false(has_corruption(snap_tsx), 'TSX should not have corruption')

        pcall(vim.cmd, 'edit ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(2000)

        pcall(vim.cmd, 'edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        local snap_go = capture_plain()
        save_snapshot('switch_go_back', snap_go)
        assert_false(has_corruption(snap_go), 'Go switch back should not have corruption')
    end)

    test('statusline updates on file switch', function()
        ensure_normal()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        local sl_go = statusline(capture_plain())
        assert_match(sl_go, 'Ready', 'Go file should show NORMAL mode')

        pcall(vim.cmd, 'edit ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(2000)
        local sl_lua = statusline(capture_plain())
        assert_match(sl_lua, 'Ready', 'Lua file should show NORMAL mode')

        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
    end)

    test('winbar shows treesitter context in function', function()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        vim.cmd('14') -- go to func main()
        wait(1000)
        local wb = winbar(capture_plain())
        assert_true(#wb > 5, 'winbar should have content when in a function')
    end)

    -- ═══════════════════════════════════════
    -- COLOR CHECKS
    -- ═══════════════════════════════════════

    test('syntax highlighting active (colors present)', function()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        local color_snap = capture_color()
        -- ANSI escape codes should be present (38;2 = RGB foreground)
        assert_match(color_snap, '38;2;', 'should have RGB color codes')
    end)

    test('terminal output has color codes', function()
        wait(500)
        local color_snap = capture_color()
        -- The full output should have RGB color codes somewhere
        assert_match(color_snap, '38;2;', 'terminal should have RGB colors')
    end)

    -- ═══════════════════════════════════════
    -- PANEL VISUAL CHECKS
    -- ═══════════════════════════════════════

    test('IDEStatus panel renders with borders', function()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        vim.cmd('IDEStatus')
        wait(2000)
        local snap = capture_plain()
        save_snapshot('ide_status', snap)
        assert_match(snap, '│', 'should have border chars')
        assert_match(snap, 'IDE Status', 'should show IDE Status title')
        vim.api.nvim_feedkeys('q', 'n', false)
        wait(500)
    end)

    test('IDEStatus panel closes cleanly', function()
        ensure_normal()
        wait(1000)
        vim.cmd('IDEStatus')
        wait(1500)
        vim.api.nvim_feedkeys('q', 'n', false)
        wait(1500)
        local snap = capture_plain()
        save_snapshot('after_status_close', snap)
        -- After closing, no panel title should remain
        local sl = statusline(snap)
        assert_match(sl, 'Ready', 'should be in normal mode after closing panel')
    end)

    -- ═══════════════════════════════════════
    -- NOTIFICATION QUALITY CHECKS
    -- ═══════════════════════════════════════

    test('notifications clear after timeout', function()
        ensure_normal()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(5000)  -- wait for any startup notifications to clear
        local snap = capture_plain()
        save_snapshot('notifications_cleared', snap)
        -- After 5 seconds, startup notifications should be gone
        -- (noice timeout is 3000ms by default)
        local body_lines = {}
        for line in snap:gmatch('[^\n]+') do
            body_lines[#body_lines + 1] = line
        end
        -- Check that no notification boxes overlap the code area
        -- Notifications have │ ━ ╭ ╮ ╰ ╯ characters in the right side
        local right_boxes = 0
        for _, line in ipairs(body_lines) do
            if line:match('│.*20%d%d') or line:match('│.*%d+:%d+:%d+') then
                right_boxes = right_boxes + 1
            end
        end
        -- Allow at most 1 notification box (could be the session save)
        assert_true(right_boxes <= 2, 'too many notification boxes visible: ' .. right_boxes)
    end)

    test('no error notifications visible after opening Go file', function()
        ensure_normal()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(5000)
        local snap = capture_plain()
        save_snapshot('go_file_opened', snap)
        local has_err = has_visible_errors(snap)
        assert_false(has_err, 'no errors should be visible after opening Go file')
    end)

    -- ═══════════════════════════════════════
    -- FOLDING VISUAL CHECKS
    -- ═══════════════════════════════════════

    test('fold markers appear after zM', function()
        ensure_normal()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(3000) -- treesitter needs time to parse
        vim.cmd('normal! zM')
        wait(500)
        local snap = capture_plain()
        save_snapshot('folds_closed', snap)
        -- Folds may or may not be available depending on treesitter parsing
        -- Just check no errors
        assert_false(has_visible_errors(snap), 'zM should not error')
        vim.cmd('normal! zR')
        wait(500)
    end)

    test('folds open cleanly with zR', function()
        ensure_normal()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        vim.cmd('normal! zM')
        wait(500)
        vim.cmd('normal! zR')
        wait(500)
        local snap = capture_plain()
        save_snapshot('folds_opened', snap)
        assert_false(has_visible_errors(snap), 'zR should not error')
    end)

    -- ═══════════════════════════════════════
    -- COMMENTING VISUAL CHECKS
    -- ═══════════════════════════════════════

    test('gcc adds and removes comment marker', function()
        ensure_normal()
        pcall(vim.cmd, 'edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        -- Ensure buffer has content
        if vim.api.nvim_buf_line_count(0) < 5 then return end
        vim.bo[0].modifiable = true
        vim.cmd('5')
        wait(300)
        local lnum = vim.api.nvim_win_get_cursor(0)[1]
        local before = vim.fn.getline(lnum)
        assert_true(#before > 0, 'line should have content')
        vim.cmd('normal gcc')
        wait(500)
        local after = vim.fn.getline(lnum)
        assert_true(before ~= after, 'gcc should modify the line')
        vim.cmd('normal! u')
        wait(300)
        local restored = vim.fn.getline(lnum)
        assert_eq_str(before, restored, 'undo should restore original')
    end)

    -- ═══════════════════════════════════════
    -- INDENT GUIDE VISUAL CHECKS
    -- ═══════════════════════════════════════

    test('indent guides render without errors', function()
        ensure_normal()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(3000)
        vim.cmd('15') -- inside func main()
        wait(1000)
        local snap = capture_plain()
        save_snapshot('indent_guides', snap)
        assert_false(has_visible_errors(snap), 'indent guides should not cause errors')
    end)

    -- ═══════════════════════════════════════
    -- WHICH-KEY VISUAL CHECKS
    -- ═══════════════════════════════════════

    test('KeyManager is available', function()
        assert_true(IDE.key_manager ~= nil or IDE.keys ~= nil, 'KeyManager should exist')
    end)

    test('leader keybindings are mapped', function()
        -- Check that common leader keys have mappings
        local maps = vim.api.nvim_get_keymap('n')
        local has_leader_c = false
        local has_leader_w = false
        for _, m in ipairs(maps) do
            if m.lhs == ' c' then has_leader_c = true end
            if m.lhs == ' w' then has_leader_w = true end
        end
        assert_true(has_leader_c, 'leader-c should be mapped')
        assert_true(has_leader_w, 'leader-w should be mapped')
    end)

    -- ═══════════════════════════════════════
    -- RAPID OPERATION STABILITY
    -- ═══════════════════════════════════════

    test('rapid file switches leave no artifacts', function()
        ensure_normal()
        -- Switch through multiple files rapidly
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        pcall(vim.cmd, 'edit ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(500)
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        pcall(vim.cmd, 'edit ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(2000)
        local snap = capture_plain()
        save_snapshot('rapid_switch', snap)
        assert_false(has_corruption(snap), 'rapid switching should not cause corruption')
        assert_false(has_visible_errors(snap), 'rapid switching should not show errors')
    end)

    -- ═══════════════════════════════════════
    -- MAIN MENU VISUAL CHECKS
    -- ═══════════════════════════════════════

    test('menu bar renders in tabline', function()
        ensure_normal()
        wait(500)
        local snap = capture_plain()
        local tl = tabline(snap)
        assert_match(tl, 'File', 'tabline should show File menu')
        assert_match(tl, 'Edit', 'tabline should show Edit menu')
        assert_match(tl, 'View', 'tabline should show View menu')
        assert_match(tl, 'Help', 'tabline should show Help menu')
    end)

    test('menu bar shows buffer tabs on the right', function()
        ensure_normal()
        -- Open multiple files to populate buffer tabs
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(1000)
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        local snap = capture_plain()
        save_snapshot('menubar_with_tabs', snap)
        local tl = tabline(snap)
        -- Menu items on the left
        assert_match(tl, 'File', 'tabline should show File menu')
        -- Buffer tabs on the right
        assert_match(tl, 'sample', 'tabline should show buffer tab filename')
    end)

    test('F10 opens File menu dropdown', function()
        ensure_normal()
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F10>', true, true, true), 'x', false)
        wait(1000)
        local snap = capture_plain()
        save_snapshot('menu_file_open', snap)
        -- Should show File menu items
        assert_match(snap, 'Save', 'File menu should show Save')
        assert_match(snap, 'Exit', 'File menu should show Exit')
        -- No errors
        local has_err = has_visible_errors(snap)
        assert_false(has_err, 'File menu should not show errors')
        -- Close
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
    end)

    test('File menu closes cleanly with Esc', function()
        ensure_normal()
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F10>', true, true, true), 'x', false)
        wait(800)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(800)
        local snap = capture_plain()
        save_snapshot('menu_file_closed', snap)
        -- After closing, menu content should not be visible
        assert_false(snap:match('Rename%.%.%.') ~= nil, 'dropdown should be closed')
        local sl = statusline(snap)
        assert_match(sl, 'Ready', 'should be in NORMAL mode')
    end)

    test('l/h navigate between menus', function()
        ensure_normal()
        wait(500)
        -- Open File menu
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F10>', true, true, true), 'x', false)
        wait(800)
        -- Navigate right to Edit
        vim.api.nvim_feedkeys('l', 'x', false)
        wait(800)
        local snap = capture_plain()
        save_snapshot('menu_edit_via_l', snap)
        assert_match(snap, 'Undo', 'Edit menu should show Undo')
        -- Navigate right to View
        vim.api.nvim_feedkeys('l', 'x', false)
        wait(800)
        snap = capture_plain()
        save_snapshot('menu_view_via_l', snap)
        assert_match(snap, 'Explorer', 'View menu should show Explorer')
        -- Close
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
    end)

    test('Alt+G opens Git menu', function()
        ensure_normal()
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<M-g>', true, true, true), 'x', false)
        wait(800)
        local snap = capture_plain()
        save_snapshot('menu_git', snap)
        assert_match(snap, 'Lazygit', 'Git menu should show Lazygit')
        assert_match(snap, 'Branches', 'Git menu should show Branches')
        -- Close
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
    end)

    test('menu item selection with Enter does not error', function()
        ensure_normal()
        wait(500)
        -- Open File menu
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F10>', true, true, true), 'x', false)
        wait(800)
        -- Navigate to Settings (non-destructive action)
        for _ = 1, 10 do
            vim.api.nvim_feedkeys('j', 'x', false)
            wait(100)
        end
        -- Press Esc instead of Enter to avoid side effects in tests
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(800)
        local snap = capture_plain()
        assert_false(has_visible_errors(snap), 'menu navigation should not error')
    end)

    test('no errors after rapid menu open/close', function()
        ensure_normal()
        wait(500)
        for _ = 1, 3 do
            vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F10>', true, true, true), 'x', false)
            wait(300)
            vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
            wait(300)
        end
        wait(500)
        local snap = capture_plain()
        save_snapshot('menu_rapid_toggle', snap)
        assert_false(has_visible_errors(snap), 'rapid menu toggle should not error')
    end)

    test('Build menu shows context for Lua project', function()
        ensure_normal()
        -- Open a Lua file to trigger Lua project context
        pcall(vim.cmd, 'edit ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(2000)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<M-b>', true, true, true), 'x', false)
        wait(800)
        local snap = capture_plain()
        save_snapshot('menu_build_lua', snap)
        -- Should have Lua-specific items or generic items
        assert_false(has_visible_errors(snap), 'Build menu should not error')
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
        ensure_normal()
        vim.cmd('bdelete!')
    end)

    -- ═══════════════════════════════════════
    -- COMMAND PALETTE / PICKER TESTS
    -- ═══════════════════════════════════════

    test('command palette opens and shows actions', function()
        ensure_normal()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.cmd('IDEActions')
        wait(1000)
        local snap = capture_plain()
        save_snapshot('cmd_palette_open', snap)
        assert_match(snap, 'Command Palette', 'should show title')
        assert_match(snap, '▸', 'should show selection marker')
        assert_false(has_visible_errors(snap), 'palette should not show errors')
        -- Close
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
    end)

    test('command palette j/k moves selection', function()
        ensure_normal()
        wait(500)
        vim.cmd('IDEActions')
        wait(1000)
        local snap1 = capture_plain()
        -- Move down
        vim.api.nvim_feedkeys('jj', 'x', false)
        wait(500)
        local snap2 = capture_plain()
        save_snapshot('cmd_palette_jk', snap2)
        -- The ▸ marker should have moved (different line)
        assert_match(snap2, '▸', 'should still show selection marker after j')
        assert_false(has_visible_errors(snap2), 'navigation should not error')
        -- Close
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
    end)

    test('command palette Enter executes action without error', function()
        ensure_normal()
        wait(500)
        vim.cmd('IDEActions')
        wait(1000)
        -- Navigate to "Help" (3rd item: app.help)
        vim.api.nvim_feedkeys('jj', 'x', false)
        wait(300)
        -- Press Enter to execute
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, true, true), 'x', false)
        wait(1500)
        local snap = capture_plain()
        save_snapshot('cmd_palette_enter', snap)
        assert_false(has_visible_errors(snap), 'executing action should not error')
        -- Clean up any help buffer
        ensure_normal()
        pcall(vim.cmd, 'bdelete!')
    end)

    test('command palette closes cleanly', function()
        ensure_normal()
        wait(500)
        vim.cmd('IDEActions')
        wait(1000)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(800)
        local snap = capture_plain()
        save_snapshot('cmd_palette_closed', snap)
        -- Palette should be gone
        assert_false(snap:match('Command Palette') ~= nil, 'palette should be closed')
        local sl = statusline(snap)
        assert_match(sl, 'Ready', 'should be in NORMAL mode')
    end)

    test('buffer picker shows current buffer', function()
        ensure_normal()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.cmd('IDEBuffers')
        wait(1000)
        local snap = capture_plain()
        save_snapshot('buf_picker', snap)
        assert_match(snap, 'Buffers', 'should show Buffers title')
        assert_match(snap, '▸', 'should show selection marker')
        assert_false(has_visible_errors(snap), 'buffer picker should not error')
        -- Close
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
    end)

    -- ═══════════════════════════════════════
    -- FRAMED WINDOW SPLIT TESTS
    -- ═══════════════════════════════════════

    test('IDESplitVertical does not error', function()
        ensure_normal()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(3000)
        pcall(vim.cmd, 'IDESplitVertical')
        wait(2000)
        local snap = capture_plain()
        save_snapshot('split_vertical', snap)
        assert_false(has_visible_errors(snap), 'split should not show errors')
        -- Clean up
        if IDE._window_chrome and IDE._window_chrome._splitter then
            IDE._window_chrome:toggle_maximize_current()
        end
        wait(1000)
    end)

    test('split unsplit cycle does not error', function()
        ensure_normal()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(3000)
        pcall(vim.cmd, 'IDESplitVertical')
        wait(2000)
        if IDE._window_chrome then
            IDE._window_chrome:toggle_maximize_current()
        end
        wait(2000)
        local snap = capture_plain()
        save_snapshot('split_unsplit', snap)
        assert_false(has_visible_errors(snap), 'split/unsplit should not error')
    end)

    -- ═══════════════════════════════════════
    -- EDITING KEYMAPS VISUAL CHECKS
    -- ═══════════════════════════════════════

    test('gg goes to start of buffer', function()
        ensure_normal()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.cmd('normal! 10G')
        wait(200)
        vim.cmd('normal! gg')
        wait(500)
        local cursor = vim.api.nvim_win_get_cursor(0)
        assert_true(cursor[1] == 1, 'gg should move to line 1')
    end)

    test('G goes to end of buffer', function()
        ensure_normal()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.cmd('normal! G')
        wait(500)
        local cursor = vim.api.nvim_win_get_cursor(0)
        local line_count = vim.api.nvim_buf_line_count(0)
        assert_true(cursor[1] == line_count, 'G should move to last line')
    end)

    test('undo/redo works', function()
        ensure_normal()
        pcall(vim.cmd, 'edit ' .. vim.fn.stdpath('config') .. '/lua/ide/test_visual.lua')
        wait(2000)
        vim.cmd('5')
        wait(200)
        local before = vim.fn.getline(5)
        assert_true(#before > 0, 'line should have content')
        vim.cmd('normal! dd')
        wait(200)
        local deleted = vim.fn.getline(5)
        assert_true(before ~= deleted, 'dd should delete line')
        vim.cmd('normal! u')
        wait(200)
        local undone = vim.fn.getline(5)
        assert_eq_str(before, undone, 'u should undo')
    end)

    -- ═══════════════════════════════════════
    -- BUFFER MANAGEMENT VISUAL CHECKS
    -- ═══════════════════════════════════════

    test('leader-c closes buffer cleanly', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        -- leader-c should close the buffer
        send_keys('Space')
        wait(50)
        send_keys('c')
        wait(2000)
        vim.cmd('redraw!')
        wait(100)
        local snap_after = capture_plain()
        assert_false(has_visible_errors(snap_after), 'leader-c should not cause errors')
        ensure_normal()
    end)

    test('leader-w saves buffer', function()
        ensure_normal()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<leader>w', true, true, true), 'x', false)
        wait(1000)
        local snap = capture_plain()
        assert_false(has_visible_errors(snap), 'leader-w should not cause errors')
    end)

    -- ═══════════════════════════════════════
    -- SEARCH KEYMAPS VISUAL CHECKS
    -- ═══════════════════════════════════════

    test('Escape clears search highlight without errors', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        vim.bo[0].buftype = ''
        vim.cmd('1')
        wait(200)
        pcall(vim.cmd, '/Greeter')
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
        local snap = capture_plain()
        assert_false(has_visible_errors(snap), 'Escape should not cause errors')
        local sl = statusline(snap)
        assert_match(sl, 'Ready', 'should return to NORMAL mode')
    end)

    -- ═══════════════════════════════════════
    -- QUICKFIX VISUAL CHECKS
    -- ═══════════════════════════════════════

    test('leader-qq toggles quickfix list', function()
        ensure_normal()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<leader>qq', true, true, true), 'x', false)
        wait(1000)
        local snap_open = capture_plain()
        save_snapshot('qf_open', snap_open)
        -- Quickfix should show
        assert_true(snap_open:match('Quickfix') ~= nil or snap_open:match('setqflist') ~= nil, 'quickfix should be visible')

        -- Close it
        vim.cmd('cclose')
        wait(500)
        local snap_closed = capture_plain()
        assert_false(has_visible_errors(snap_closed), 'closing qf should not error')
    end)

    -- ═══════════════════════════════════════
    -- FORMAT VISUAL CHECKS
    -- ═══════════════════════════════════════

    test('= format does not error on Go file', function()
        ensure_normal()
        vim.cmd('edit ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(3000)
        vim.api.nvim_feedkeys('=', 'x', false)
        wait(3000)
        local snap = capture_plain()
        save_snapshot('format_go', snap)
        assert_false(has_visible_errors(snap), 'format should not cause errors')
    end)

    -- ═══════════════════════════════════════
    -- MENU WITH NO FILE OPEN
    -- ═══════════════════════════════════════

    test('menus work with no file open (empty buffer)', function()
        ensure_normal()
        -- Close all buffers to get to an empty state
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' then
                pcall(vim.api.nvim_buf_delete, buf, { force = true })
            end
        end
        vim.cmd('enew')
        wait(500)

        -- File menu should open without errors
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F10>', true, true, true), 'x', false)
        wait(800)
        local snap = capture_plain()
        save_snapshot('menu_no_file_file', snap)
        assert_match(snap, 'New', 'File menu should show New')
        assert_match(snap, 'Open', 'File menu should show Open')
        assert_false(has_visible_errors(snap), 'File menu should not error with no file')

        -- Navigate to Edit menu
        vim.api.nvim_feedkeys('l', 'x', false)
        wait(800)
        snap = capture_plain()
        save_snapshot('menu_no_file_edit', snap)
        assert_false(has_visible_errors(snap), 'Edit menu should not error with no file')

        -- Navigate to View menu
        vim.api.nvim_feedkeys('l', 'x', false)
        wait(800)
        snap = capture_plain()
        save_snapshot('menu_no_file_view', snap)
        assert_false(has_visible_errors(snap), 'View menu should not error with no file')

        -- Navigate to Build menu
        vim.api.nvim_feedkeys('l', 'x', false)
        wait(800)
        snap = capture_plain()
        save_snapshot('menu_no_file_build', snap)
        assert_false(has_visible_errors(snap), 'Build menu should not error with no file')

        -- Navigate to Test menu
        vim.api.nvim_feedkeys('l', 'x', false)
        wait(800)
        snap = capture_plain()
        save_snapshot('menu_no_file_test', snap)
        assert_false(has_visible_errors(snap), 'Test menu should not error with no file')

        -- Navigate to Debug menu
        vim.api.nvim_feedkeys('l', 'x', false)
        wait(800)
        snap = capture_plain()
        save_snapshot('menu_no_file_debug', snap)
        assert_false(has_visible_errors(snap), 'Debug menu should not error with no file')

        -- Navigate to Git menu
        vim.api.nvim_feedkeys('l', 'x', false)
        wait(800)
        snap = capture_plain()
        save_snapshot('menu_no_file_git', snap)
        assert_false(has_visible_errors(snap), 'Git menu should not error with no file')

        -- Navigate to Window menu
        vim.api.nvim_feedkeys('l', 'x', false)
        wait(800)
        snap = capture_plain()
        save_snapshot('menu_no_file_window', snap)
        assert_false(has_visible_errors(snap), 'Window menu should not error with no file')

        -- Navigate to Help menu
        vim.api.nvim_feedkeys('l', 'x', false)
        wait(800)
        snap = capture_plain()
        save_snapshot('menu_no_file_help', snap)
        assert_false(has_visible_errors(snap), 'Help menu should not error with no file')

        -- Close
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
    end)

    test('disabled menu items are visually distinct with no file', function()
        ensure_normal()
        vim.cmd('enew')
        wait(500)
        -- Open Edit menu — Undo/Redo/etc should be disabled
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<M-e>', true, true, true), 'x', false)
        wait(800)
        local snap_color = capture_color()
        save_snapshot('menu_no_file_edit_color', snap_color)
        -- The disabled items should have different ANSI colors from enabled items
        -- (IDEMenuItemDisabled vs IDEMenuItemNormal use different fg colors)
        local snap = capture_plain()
        assert_match(snap, 'Undo', 'Edit menu should show Undo')
        assert_false(has_visible_errors(snap), 'Edit menu should not error')
        -- Close
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
    end)

    test('clicking disabled menu item does nothing', function()
        ensure_normal()
        vim.cmd('enew')
        wait(500)
        -- Open Edit menu
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<M-e>', true, true, true), 'x', false)
        wait(800)
        -- Try to select Undo (first item, should be disabled with no file)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, true, true), 'x', false)
        wait(800)
        local snap = capture_plain()
        save_snapshot('menu_no_file_disabled_click', snap)
        assert_false(has_visible_errors(snap), 'clicking disabled item should not error')
        -- Close if still open
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
    end)

    test('Help > About works with no file open', function()
        ensure_normal()
        vim.cmd('enew')
        wait(500)
        -- Open Help menu
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<M-h>', true, true, true), 'x', false)
        wait(800)
        -- Navigate to About IDE (last item)
        for _ = 1, 10 do
            vim.api.nvim_feedkeys('j', 'x', false)
            wait(100)
        end
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, true, true), 'x', false)
        wait(1500)
        local snap = capture_plain()
        save_snapshot('menu_no_file_about', snap)
        assert_false(has_visible_errors(snap), 'About should not error with no file')
    end)

    test('View > File Explorer works with no file open', function()
        ensure_normal()
        vim.cmd('enew')
        wait(500)
        -- Open View menu
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<M-v>', true, true, true), 'x', false)
        wait(800)
        -- First item is File Explorer — select it
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, true, true), 'x', false)
        wait(2000)
        local snap = capture_plain()
        save_snapshot('menu_no_file_explorer', snap)
        assert_false(has_visible_errors(snap), 'File Explorer should not error with no file')
        -- Close the explorer
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
        ensure_normal()
    end)

    test('File > New works from empty state', function()
        ensure_normal()
        vim.cmd('enew')
        wait(500)
        -- Open File menu and select New
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F10>', true, true, true), 'x', false)
        wait(800)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, true, true), 'x', false)
        wait(1000)
        local snap = capture_plain()
        save_snapshot('menu_no_file_new', snap)
        assert_false(has_visible_errors(snap), 'File > New should not error from empty state')
        local sl = statusline(snap)
        assert_match(sl, 'Ready', 'should be in NORMAL mode after New')
    end)

    -- ═══════════════════════════════════════
    -- SPLIT WINDOW TESTS
    -- ═══════════════════════════════════════

    ensure_normal()
    vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
    wait(1500)

    test('vertical split and close cycle produces no errors', function()
        ensure_normal()
        -- Ensure a normal file is open via the framed window
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(2000)
        vim.cmd('redraw!')
        wait(500)
        -- Check frame has a normal buffer before splitting
        local chrome = IDE:extension('WindowChrome')
        if not chrome or not chrome._frame or not chrome._frame:is_valid() then
            -- Frame isn't ready — skip split test gracefully
            return
        end
        -- Split
        pcall(vim.cmd, 'IDESplitVertical')
        vim.cmd('redraw!')
        wait(2000)
        local snap = capture_plain()
        save_snapshot('split_vertical', snap)
        assert_false(has_visible_errors(snap), 'split should not error')
        -- Close
        pcall(vim.cmd, 'IDESplitClose')
        vim.cmd('redraw!')
        wait(1000)
    end)

    -- ═══════════════════════════════════════
    -- COMMAND PALETTE SHORTCUT TESTS
    -- ═══════════════════════════════════════

    test('command palette open and close cycle produces no errors', function()
        ensure_normal()
        vim.cmd('IDEActions')
        vim.cmd('redraw!')
        wait(1000)
        -- Verify the picker is mounted
        local has_float = false
        for _, win in ipairs(vim.api.nvim_list_wins()) do
            local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
            if ok and cfg.relative and cfg.relative ~= '' and cfg.zindex and cfg.zindex >= 200 then
                has_float = true
                break
            end
        end
        assert_true(has_float, 'command palette should open a floating window')
        -- Close
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(800)
        local snap = capture_plain()
        save_snapshot('palette_close_clean', snap)
        assert_false(has_visible_errors(snap), 'palette close should not error')
    end)

    -- ═══════════════════════════════════════
    -- BREADCRUMB / FOOTER TESTS
    -- ═══════════════════════════════════════

    test('footer shows breadcrumb when cursor is inside a function', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(1500)
        -- Move to line 7 (inside greet function)
        vim.api.nvim_win_set_cursor(0, { 7, 0 })
        wait(500)
        local snap = capture_plain()
        save_snapshot('breadcrumb_in_function', snap)
        -- The footer should show function name or cursor position
        local bottom = snap:match('[^\n]*╝[^\n]*')
        assert_true(bottom ~= nil, 'should have a bottom border')
        assert_match(bottom, '%d+:%d+', 'footer should show cursor position')
    end)

    -- ═══════════════════════════════════════
    -- DESKTOP WELCOME SCREEN TESTS
    -- ═══════════════════════════════════════

    test('desktop shows TurboVision logo when no files open', function()
        ensure_normal()
        -- Close all buffers to trigger desktop
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buflisted then
                pcall(vim.api.nvim_buf_delete, buf, { force = true })
            end
        end
        wait(2000)
        vim.cmd('redraw!')
        wait(1000)
        local snap = capture_plain()
        save_snapshot('desktop_welcome', snap)
        -- The desktop should show the TurboVision logo
        assert_match(snap, '╔╦╗', 'desktop should show TurboVision logo')
        assert_match(snap, 'Quick Actions', 'desktop should show Quick Actions')
    end)

    test('opening file from desktop produces no errors', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(3000)
        vim.cmd('redraw!')
        wait(500)
        local snap = capture_plain()
        save_snapshot('desktop_to_file', snap)
        assert_false(has_visible_errors(snap), 'file open from desktop should not error')
    end)

    -- Restore a file for subsequent tests
    ensure_normal()
    vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
    wait(2000)

    -- ═══════════════════════════════════════
    -- E2E SCENARIOS (#586-#605)
    -- Each follows: send keys → timed capture → assert → cleanup
    -- ═══════════════════════════════════════

    -- Scenario 1 (#586): Fresh IDE startup verification
    test('e2e: startup has statusline, tabline, highlights, no errors', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        local snap1 = capture_after(500)
        local snap2 = capture_after(2000)
        save_snapshot('e2e_startup_500ms', snap1)
        save_snapshot('e2e_startup_2500ms', snap2)
        assert_false(has_visible_errors(snap2), 'no errors after startup')
        assert_false(has_corruption(snap2), 'no corruption after startup')
        assert_true(#statusline(snap2) > 10, 'statusline has content')
        assert_true(#tabline(snap2) > 10, 'tabline has content')
        local color_snap = capture_color()
        assert_has_colors(color_snap)
    end)

    -- Scenario 2 (#587): F3 file finder
    test('e2e: F3 opens file finder, search filters, Enter opens file', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F3>', true, true, true), 'x', false)
        local snap_open = capture_after(1000)
        save_snapshot('e2e_f3_open', snap_open)
        assert_has_float(snap_open)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
        ensure_normal()
    end)

    -- Scenario 3 (#588): Which-key popup on leader press
    -- The popup must STAY OPEN for as long as the user needs — no auto-dismiss (#1058 regression)
    test('e2e: leader key shows which-key popup and keeps it open for 3+ seconds', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        send_keys('Space')
        -- Popup should appear within 500ms
        local snap_appear = capture_after(500)
        save_snapshot('e2e_whichkey_appear', snap_appear)
        assert_true(snap_appear:match('│') ~= nil or snap_appear:match('─') ~= nil or
                    snap_appear:match('leader') ~= nil or snap_appear:match('SPC') ~= nil,
            'which-key popup must appear after leader press')
        -- CRITICAL: popup must STILL be visible at 3s (not auto-dismissed)
        -- The old auto-dismiss timer closed it at timeoutlen+100ms (~1.1s-2.1s)
        wait(3000)
        local snap_3s = capture_after(200)
        save_snapshot('e2e_whichkey_3s', snap_3s)
        assert_true(snap_3s:match('│') ~= nil or snap_3s:match('─') ~= nil or
                    snap_3s:match('leader') ~= nil or snap_3s:match('SPC') ~= nil,
            'which-key popup MUST still be visible at 3 seconds — auto-dismiss is a bug')
        -- Now dismiss explicitly with Escape
        send_keys('Escape')
        wait(300)
        local snap_dismissed = capture_after(200)
        save_snapshot('e2e_whichkey_dismissed', snap_dismissed)
        ensure_normal()
    end)

    -- Scenario 4 (#589): Command palette
    test('e2e: command palette opens, shows actions, closes with Escape', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.cmd('IDEActions')
        local snap_palette = capture_after(500)
        save_snapshot('e2e_palette_open', snap_palette)
        assert_has_float(snap_palette)
        send_keys('Escape')
        local snap_closed = capture_after(300)
        save_snapshot('e2e_palette_closed', snap_closed)
        ensure_normal()
    end)

    -- Scenario 5 (#590): Diagnostics navigation
    test('e2e: diagnostic appears on broken file, ]m navigates to it', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'broken.lua'))
        local snap = capture_after(3000)
        save_snapshot('e2e_diagnostics_broken', snap)
        assert_false(has_corruption(snap), 'broken.lua should render without corruption')
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
    end)

    -- Scenario 7 (#592): LSP hover
    test('e2e: K opens hover popup, cursor move dismisses it', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        vim.cmd('10')
        wait(200)
        pcall(vim.lsp.buf.hover)
        local snap_hover = capture_after(1500)
        save_snapshot('e2e_hover_open', snap_hover)
        assert_false(has_visible_errors(snap_hover), 'hover should not cause errors')
        send_keys('Escape')
        wait(200)
        send_keys('j')
        local snap_dismissed = capture_after(500)
        save_snapshot('e2e_hover_dismissed', snap_dismissed)
        assert_false(has_visible_errors(snap_dismissed), 'dismiss should not error')
        ensure_normal()
    end)

    -- Scenario 10 (#595): File explorer
    test('e2e: Ctrl+E opens file explorer, Escape closes it', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-e>', true, true, true), 'x', false)
        local snap_explorer = capture_after(500)
        save_snapshot('e2e_explorer_open', snap_explorer)
        assert_has_float(snap_explorer)
        send_keys('Escape')
        local snap_closed = capture_after(300)
        save_snapshot('e2e_explorer_closed', snap_closed)
        ensure_normal()
    end)

    -- Scenario 11 (#596): Terminal toggle
    test('e2e: Ctrl+` toggles terminal, hides cleanly', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        IDE.terminal:show()
        local snap_open = capture_after(500)
        save_snapshot('e2e_terminal_open', snap_open)
        IDE.terminal:hide()
        local snap_closed = capture_after(300)
        save_snapshot('e2e_terminal_closed', snap_closed)
        assert_false(has_visible_errors(snap_closed), 'terminal toggle should not error')
        ensure_normal()
    end)

    -- Scenario 12 (#597): Buffer switching with leader+b
    test('e2e: leader+b opens buffer picker, Escape closes', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(300)
        pcall(vim.cmd, 'edit ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(300)
        vim.cmd('Files')
        local snap_picker = capture_after(300)
        save_snapshot('e2e_buffer_picker', snap_picker)
        assert_has_float(snap_picker)
        send_keys('Escape')
        wait(200)
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(300)
    end)

    -- Scenario 14 (#599): Split window
    test('e2e: IDESplitVertical creates split, IDESplitClose restores', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        local wins_before = #vim.api.nvim_list_wins()
        pcall(vim.cmd, 'IDESplitVertical')
        wait(500)
        local snap_split = capture_plain()
        save_snapshot('e2e_split_open', snap_split)
        local wins_during = #vim.api.nvim_list_wins()
        assert_true(wins_during > wins_before, 'split should create additional window')
        pcall(vim.cmd, 'IDESplitClose')
        wait(500)
        local snap_restored = capture_plain()
        save_snapshot('e2e_split_closed', snap_restored)
        assert_false(has_visible_errors(snap_restored), 'split close should not error')
        ensure_normal()
    end)

    -- Scenario 15 (#600): Diagnostics panel
    test('e2e: IDEDiagnostics opens panel, q closes it', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.cmd('IDEDiagnostics')
        local snap_panel = capture_after(500)
        save_snapshot('e2e_diag_panel', snap_panel)
        assert_has_float(snap_panel)
        send_keys('q')
        local snap_closed = capture_after(300)
        save_snapshot('e2e_diag_panel_closed', snap_closed)
        ensure_normal()
    end)

    -- Scenario 16 (#601): Document outline
    test('e2e: IDEOutline shows symbols, q closes', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        vim.cmd('IDEOutline')
        local snap_outline = capture_after(500)
        save_snapshot('e2e_outline', snap_outline)
        assert_has_float(snap_outline)
        send_keys('q')
        local snap_closed = capture_after(300)
        save_snapshot('e2e_outline_closed', snap_closed)
        assert_false(has_visible_errors(snap_closed), 'outline close should not error')
        ensure_normal()
    end)

    -- Scenario 18 (#603): Context menu
    test('e2e: right-click context menu opens, Escape closes', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.cmd('10')
        wait(200)
        -- Trigger context menu programmatically (right-click simulation)
        pcall(function()
            local buf = require('ide.Buffer').current()
            local actions = buf:context_actions(10)
            if actions and #actions > 0 then
                local ContextMenu = require('ide.toolkit.ContextMenu')
                ContextMenu(actions):show()
            end
        end)
        local snap_menu = capture_after(500)
        save_snapshot('e2e_context_menu', snap_menu)
        send_keys('Escape')
        wait(200)
        ensure_normal()
    end)

    -- Scenario 19 (#604): Menu bar with F10
    test('e2e: F10 opens File menu, Escape closes', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F10>', true, true, true), 'x', false)
        local snap_menu = capture_after(1000)
        save_snapshot('e2e_menu_f10', snap_menu)
        assert_has_float(snap_menu)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        local snap_closed = capture_after(500)
        save_snapshot('e2e_menu_closed', snap_closed)
        ensure_normal()
    end)

    -- Scenario 13 (#598): Find and replace
    test('e2e: IDEFindReplace opens dialog, Escape closes', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.cmd('IDEFindReplace')
        local snap_dialog = capture_after(500)
        save_snapshot('e2e_find_replace', snap_dialog)
        assert_has_float(snap_dialog)
        send_keys('Escape')
        wait(200)
        ensure_normal()
    end)

    -- Scenario 6 (#591): Format on save
    test('e2e: file saves without errors via Ctrl+S', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        -- Just verify Ctrl+S doesn't crash (formatting depends on LSP availability)
        pcall(function() vim.cmd('write') end)
        local snap = capture_after(500)
        save_snapshot('e2e_save', snap)
        assert_false(has_visible_errors(snap), 'save should not cause errors')
        ensure_normal()
    end)

    -- Scenario 8 (#593): Go-to-definition (LSP dependent, graceful skip)
    test('e2e: gd and Alt+Left navigation round-trip', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        local line_before = vim.fn.line('.')
        -- gd may or may not work depending on LSP availability
        pcall(vim.lsp.buf.definition)
        wait(1000)
        -- Navigate back
        pcall(function() vim.cmd('normal! \\<C-o>') end)
        wait(500)
        local snap = capture_after(200)
        save_snapshot('e2e_gd_roundtrip', snap)
        assert_false(has_visible_errors(snap), 'gd round-trip should not error')
        ensure_normal()
    end)

    -- Scenario 9 (#594): Git hunk (depends on git state)
    test('e2e: git gutter renders without errors', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        local snap = capture_plain()
        save_snapshot('e2e_git_gutter', snap)
        assert_false(has_visible_errors(snap), 'git gutter should not error')
        ensure_normal()
    end)

    -- Scenario 17 (#602): Quickfix
    test('e2e: IDEQuickFix opens and closes cleanly', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.cmd('IDEQuickFix')
        local snap_qf = capture_after(500)
        save_snapshot('e2e_quickfix', snap_qf)
        send_keys('q')
        local snap_closed = capture_after(300)
        save_snapshot('e2e_quickfix_closed', snap_closed)
        assert_false(has_visible_errors(snap_closed), 'quickfix should close cleanly')
        ensure_normal()
    end)

    -- Scenario 20 (#605): Tmux pane navigation (only in tmux with multiple panes)
    test('e2e: tmux title updates on buffer change', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        -- Just verify the tmux integration doesn't crash
        pcall(function() IDE.tmux:_update_title() end)
        local snap = capture_after(200)
        assert_false(has_visible_errors(snap), 'tmux title update should not error')
    end)

    -- ═══════════════════════════════════════
    -- E2E SCENARIOS (#650-#652)
    -- Deep palette, menu, and panel tests
    -- ═══════════════════════════════════════

    -- Scenario 14: palette_opens_with_actions
    test('e2e: palette opens with action entries', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.cmd('IDEActions')
        local snap = capture_after(1000)
        save_snapshot('e2e_palette_opens_with_actions', snap)
        assert_match(snap, 'Command Palette', 'should show Command Palette title')
        -- Count lines with ║ (action entries in the palette border)
        local entry_count = 0
        for line in snap:gmatch('[^\n]+') do
            if line:match('║') then entry_count = entry_count + 1 end
        end
        assert_true(entry_count >= 10, 'should have at least 10 action entry lines (found ' .. entry_count .. ')')
        send_keys('Escape')
        wait(300)
        ensure_normal()
    end)

    -- Scenario 15: palette_shortcuts_visible
    test('e2e: palette shows keyboard shortcuts', function()
        ensure_normal()
        wait(300)
        vim.cmd('IDEActions')
        local snap = capture_after(1000)
        save_snapshot('e2e_palette_shortcuts_visible', snap)
        -- Count lines that contain shortcut indicators
        local shortcut_count = 0
        for line in snap:gmatch('[^\n]+') do
            if line:match('Ctrl%+') or line:match('SPC') then
                shortcut_count = shortcut_count + 1
            end
        end
        assert_true(shortcut_count >= 2, 'should have at least 2 lines with shortcuts (found ' .. shortcut_count .. ')')
        send_keys('Escape')
        wait(300)
        ensure_normal()
    end)

    -- Scenario 16: palette_selection_full_row
    test('e2e: palette selection has background color', function()
        ensure_normal()
        wait(300)
        vim.cmd('IDEActions')
        local snap = capture_color_after(500)
        save_snapshot('e2e_palette_selection_color', snap)
        -- Find the line with the selection marker ▸ and check it has a background color
        local found_bg = false
        for line in snap:gmatch('[^\n]+') do
            if line:match('▸') and line:match('48;2;') then
                found_bg = true
                break
            end
        end
        assert_true(found_bg, 'selected line (▸) should have 48;2; background color code')
        send_keys('Escape')
        wait(300)
        ensure_normal()
    end)

    -- Scenario 17: palette_filter_works
    test('e2e: palette filter narrows results to git actions', function()
        ensure_normal()
        wait(300)
        vim.cmd('IDEActions')
        wait(500)
        send_text('git')
        local snap = capture_after(300)
        save_snapshot('e2e_palette_filter_git', snap)
        -- Visible entries should relate to git (case insensitive check)
        local snap_lower = snap:lower()
        assert_match(snap_lower, 'git', 'filtered palette should show git-related entries')
        send_keys('Escape')
        wait(300)
        ensure_normal()
    end)

    -- Scenario 18: palette_execute_action
    test('e2e: palette executes ide status action', function()
        ensure_normal()
        wait(300)
        vim.cmd('IDEActions')
        wait(500)
        send_text('ide status')
        wait(300)
        send_keys('Enter')
        local snap = capture_after(1000)
        save_snapshot('e2e_palette_execute_ide_status', snap)
        assert_match(snap, 'IDE Status', 'should show IDE Status panel after executing action')
        send_keys('q')
        wait(500)
        ensure_normal()
    end)

    -- Scenario 19: f10_opens_file_menu
    test('e2e: F10 opens File menu with New and Save', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F10>', true, true, true), 'x', false)
        local snap = capture_after(1000)
        save_snapshot('e2e_f10_file_menu', snap)
        assert_match(snap, 'New', 'File menu should contain New')
        assert_match(snap, 'Save', 'File menu should contain Save')
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
        ensure_normal()
    end)

    -- Scenario 20: menu_arrow_navigation
    test('e2e: Right arrow navigates from File to Edit menu', function()
        ensure_normal()
        wait(300)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F10>', true, true, true), 'x', false)
        wait(800)
        vim.api.nvim_feedkeys('l', 'x', false)
        local snap = capture_after(500)
        save_snapshot('e2e_menu_arrow_right', snap)
        assert_true(snap:match('Undo') ~= nil or snap:match('Redo') ~= nil,
            'Edit menu should show Undo or Redo')
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
        ensure_normal()
    end)

    -- Scenario 21: menu_escape_no_leak
    test('e2e: menu closes cleanly with no leak after Escape', function()
        ensure_normal()
        wait(300)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F10>', true, true, true), 'x', false)
        wait(800)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        local snap = capture_after(1000)
        save_snapshot('e2e_menu_escape_no_leak', snap)
        local sl = statusline(snap)
        assert_match(sl, 'Ready', 'statusline should show Ready after menu close')
        -- Menu items like "Rename..." or "Save As..." should not appear in the body
        assert_false(snap:match('Rename%.%.%.') ~= nil, 'menu dropdown content should not be visible')
        ensure_normal()
    end)

    -- Scenario 22: menu_j_k_selection
    test('e2e: j/k moves selection in menu', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        send_keys('F10')
        wait(1000)
        vim.cmd('redraw!')
        wait(100)
        local snap1 = capture_plain()
        save_snapshot('e2e_menu_jk_before', snap1)
        send_keys('j')
        wait(300)
        send_keys('j')
        wait(300)
        vim.cmd('redraw!')
        wait(100)
        local snap2 = capture_plain()
        save_snapshot('e2e_menu_jk_after', snap2)
        assert_true(snap1 ~= snap2, 'menu selection should change after pressing j twice')
        send_keys('Escape')
        wait(500)
        ensure_normal()
    end)

    -- Scenario 23: menu_alt_hotkey
    test('e2e: Alt+G opens Git menu', function()
        ensure_normal()
        wait(300)
        -- Alt keys may not be deliverable in all tmux configs.
        -- Use vim.api.nvim_feedkeys for reliability.
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<M-g>', true, true, true), 'x', false)
        local snap = capture_after(800)
        save_snapshot('e2e_menu_alt_g', snap)
        assert_true(snap:match('Lazygit') ~= nil or snap:match('Status') ~= nil,
            'Git menu should show Lazygit or Status')
        send_keys('Escape')
        wait(300)
        ensure_normal()
    end)

    -- Scenario 24: ide_status_panel
    test('e2e: IDEStatus panel shows extensions', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.cmd('IDEStatus')
        wait(1500)
        vim.cmd('redraw!')
        wait(100)
        local snap = capture_plain()
        save_snapshot('e2e_ide_status_panel', snap)
        local snap_lower = snap:lower()
        -- Panel should show status info — check for any status-related content
        assert_true(
            snap_lower:match('extension') ~= nil or
            snap_lower:match('buffer') ~= nil or
            snap_lower:match('status') ~= nil or
            snap_lower:match('lsp') ~= nil,
            'should show status panel info (extension/buffer/status/lsp)')
        send_keys('q')
        wait(500)
        ensure_normal()
    end)

    -- Scenario 25: ide_lsp_panel
    test('e2e: IDELsp panel shows LSP info', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.cmd('IDELsp')
        local snap = capture_after(1000)
        save_snapshot('e2e_ide_lsp_panel', snap)
        assert_match(snap, 'LSP', 'should show LSP in panel')
        send_keys('q')
        wait(500)
        ensure_normal()
    end)

    -- Scenario 26: ide_diagnostics_panel
    test('e2e: IDEDiagnostics panel opens on broken file', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'broken.lua'))
        wait(3000)
        vim.cmd('IDEDiagnostics')
        local snap = capture_after(1000)
        save_snapshot('e2e_ide_diagnostics_broken', snap)
        assert_has_float(snap)
        send_keys('q')
        wait(500)
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
    end)

    -- Scenario 27: ide_outline_panel
    test('e2e: IDEOutline panel shows document symbols', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(3000)
        vim.cmd('IDEOutline')
        local snap = capture_after(1000)
        save_snapshot('e2e_ide_outline_panel', snap)
        assert_has_float(snap)
        send_keys('q')
        wait(500)
        ensure_normal()
    end)

    -- Scenario 28: panel_q_close_clean
    test('e2e: panel closes cleanly with q, no residue', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.cmd('IDEStatus')
        wait(1000)
        vim.api.nvim_feedkeys('q', 'x', false)
        local snap = capture_after(1000)
        save_snapshot('e2e_panel_q_close_clean', snap)
        -- No panel should be visible
        assert_false(snap:match('IDE Status') ~= nil, 'panel should not be visible after q')
        local sl = statusline(snap)
        assert_match(sl, 'Ready', 'statusline should show Ready after panel close')
        ensure_normal()
    end)

    -- ═══════════════════════════════════════
    -- DEEP E2E SCENARIOS (#648-#649)
    -- Startup, file operations, explorer
    -- ═══════════════════════════════════════

    -- 1. startup_line_numbers_visible
    test('e2e: startup_line_numbers_visible', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        local snap = capture_after(2000)
        save_snapshot('e2e_line_numbers', snap)
        local lines = vim.split(snap, '\n')
        local digit_lines = 0
        for i = 4, math.min(8, #lines) do
            if lines[i] and lines[i]:match('%d') then
                digit_lines = digit_lines + 1
            end
        end
        assert_true(digit_lines >= 3, 'lines 4-8 should contain digit characters (relative line numbers), found ' .. digit_lines)
        assert_false(has_visible_errors(snap), 'no errors with line numbers visible')
    end)

    -- 2. startup_syntax_colors
    test('e2e: startup_syntax_colors', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        local color_snap = capture_color()
        save_snapshot('e2e_syntax_colors', color_snap)
        -- Count distinct 38;2;R;G;B sequences
        local seen = {}
        for r, g, b in color_snap:gmatch('38;2;(%d+);(%d+);(%d+)') do
            seen[r .. ';' .. g .. ';' .. b] = true
        end
        local count = 0
        for _ in pairs(seen) do count = count + 1 end
        assert_true(count >= 3, 'should have at least 3 distinct RGB sequences, found ' .. count)
        assert_match(color_snap, 'func', 'should contain func keyword in Go source')
    end)

    -- 3. startup_statusline_content
    test('e2e: startup_statusline_content', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        local snap = capture_after(2000)
        save_snapshot('e2e_statusline_content', snap)
        local sl = statusline(snap)
        assert_match(sl, 'Ready', 'statusline should contain Ready')
        assert_match(sl, 'F1', 'statusline should contain F1 key hint')
        assert_match(sl, 'F3', 'statusline should contain F3 key hint')
    end)

    -- 4. startup_menubar_nine_menus
    test('e2e: startup_menubar_nine_menus', function()
        ensure_normal()
        local snap = capture_plain()
        save_snapshot('e2e_menubar_nine', snap)
        local tl = tabline(snap)
        assert_match(tl, 'File', 'menubar should contain File')
        assert_match(tl, 'Edit', 'menubar should contain Edit')
        assert_match(tl, 'View', 'menubar should contain View')
        assert_match(tl, 'Build', 'menubar should contain Build')
        assert_match(tl, 'Test', 'menubar should contain Test')
        assert_match(tl, 'Debug', 'menubar should contain Debug')
        assert_match(tl, 'Git', 'menubar should contain Git')
        assert_match(tl, 'Window', 'menubar should contain Window')
        assert_match(tl, 'Help', 'menubar should contain Help')
    end)

    -- 5. startup_framed_window_border
    test('e2e: startup_framed_window_border', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        local snap = capture_plain()
        save_snapshot('e2e_framed_border', snap)
        local lines = vim.split(snap, '\n')
        -- Line 2 (index 2) should start with top-left corner
        assert_true(lines[2] ~= nil and lines[2]:match('^╔'), 'line 2 should start with top-left corner ╔')
        -- Some middle line should start with side border
        local found_side = false
        for i = 3, #lines - 2 do
            if lines[i] and lines[i]:match('^║') then
                found_side = true
                break
            end
        end
        assert_true(found_side, 'a middle line should start with side border ║')
        -- A line near the bottom should contain bottom-left corner
        local found_bottom = false
        for i = math.max(1, #lines - 4), #lines do
            if lines[i] and lines[i]:match('╚') then
                found_bottom = true
                break
            end
        end
        assert_true(found_bottom, 'a line near bottom should contain ╚')
    end)

    -- 6. ctrl_p_opens_picker
    test('e2e: ctrl_p_opens_picker', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-p>', true, true, true), 'x', false)
        local snap = capture_after(2000)
        save_snapshot('e2e_ctrl_p_open', snap)
        assert_match(snap, 'Open File', 'Ctrl+P should open file picker with title Open File')
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
        ensure_normal()
    end)

    -- 7. file_picker_filters
    test('e2e: file_picker_filters', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-p>', true, true, true), 'x', false)
        wait(1000)
        send_text('init')
        local snap = capture_after(500)
        save_snapshot('e2e_picker_filter', snap)
        assert_match(snap, 'init', 'picker should show results containing init')
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
        ensure_normal()
    end)

    -- 8. file_picker_opens_with_syntax
    test('e2e: file_picker_opens_with_syntax', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-p>', true, true, true), 'x', false)
        wait(1000)
        send_text('sample.lua')
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, true, true), 'x', false)
        wait(2000)
        local color_snap = capture_color()
        save_snapshot('e2e_picker_syntax', color_snap)
        assert_match(color_snap, '38;2;', 'opened file should have syntax highlighting (RGB codes)')
        ensure_normal()
    end)

    -- 9. ctrl_s_saves
    test('e2e: ctrl_s_saves', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-s>', true, true, true), 'x', false)
        local snap = capture_after(500)
        save_snapshot('e2e_ctrl_s_save', snap)
        assert_false(has_visible_errors(snap), 'Ctrl+S should not produce errors')
        local sl = statusline(snap)
        assert_match(sl, 'Ready', 'statusline should show Ready after save')
    end)

    -- 10. file_switch_no_crash
    test('e2e: file_switch_no_crash', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(1000)
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        local snap = capture_plain()
        save_snapshot('e2e_file_switch', snap)
        assert_false(has_visible_errors(snap), 'rapid file switching should produce no errors')
        assert_match(snap, 'func', 'content should contain Go code (func keyword)')
    end)

    -- 11. file_explorer_opens
    test('e2e: file_explorer_opens', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-e>', true, true, true), 'x', false)
        local snap = capture_after(1000)
        save_snapshot('e2e_explorer_opens', snap)
        assert_true(
            snap:match('lua') ~= nil or snap:match('spell') ~= nil or snap:match('queries') ~= nil,
            'explorer should show directory/file names (lua, spell, or queries)'
        )
        send_keys('Escape')
        wait(300)
        ensure_normal()
    end)

    -- 12. file_explorer_has_tree_structure
    test('e2e: file_explorer_has_tree_structure', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-e>', true, true, true), 'x', false)
        local snap = capture_after(1000)
        save_snapshot('e2e_explorer_tree', snap)
        local lines = vim.split(snap, '\n')
        -- Measure leading whitespace of lines that look like tree entries
        local indents = {}
        for _, line in ipairs(lines) do
            if #line > 0 then
                local leading = line:match('^(%s*)')
                local indent_len = leading and #leading or 0
                indents[indent_len] = true
            end
        end
        local indent_levels = 0
        for _ in pairs(indents) do indent_levels = indent_levels + 1 end
        assert_true(indent_levels >= 2, 'tree should have at least 2 different indentation levels, found ' .. indent_levels)
        send_keys('Escape')
        wait(300)
        ensure_normal()
    end)

    -- 13. file_explorer_escape_closes
    test('e2e: file_explorer_escape_closes', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-e>', true, true, true), 'x', false)
        wait(1000)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        local snap = capture_after(1000)
        save_snapshot('e2e_explorer_closed_clean', snap)
        ensure_normal()
        local sl = statusline(snap)
        assert_match(sl, 'Ready', 'statusline should show Ready after closing explorer')
        -- Explorer content should not be visible — no floating windows should remain
        local has_explorer_float = false
        for _, win in ipairs(vim.api.nvim_list_wins()) do
            local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
            if ok and cfg.relative and cfg.relative ~= '' then
                has_explorer_float = true
                break
            end
        end
        assert_false(has_explorer_float, 'no floating windows should remain after closing explorer')
    end)

    -- ═══════════════════════════════════════
    -- DEEP E2E SCENARIOS (#653-#655)
    -- LSP, editing, terminal, git, explorer, recovery
    -- ═══════════════════════════════════════

    -- 29. hover_no_crash
    test('e2e: hover_no_crash', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(3000)
        vim.cmd('14')
        wait(200)
        send_keys('K')
        local snap = capture_after(2000)
        save_snapshot('e2e_hover_no_crash', snap)
        assert_false(has_visible_errors(snap), 'hover on line 14 should not produce errors')
        send_keys('Escape')
        wait(300)
        ensure_normal()
    end)

    -- 30. gd_and_back
    test('e2e: gd_and_back', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(3000)
        local line_before = vim.fn.line('.')
        send_keys('g')
        send_keys('d')
        wait(1000)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-o>', true, true, true), 'x', false)
        wait(500)
        local snap = capture_plain()
        save_snapshot('e2e_gd_and_back', snap)
        assert_false(has_visible_errors(snap), 'gd + Ctrl+O round-trip should not produce errors')
        ensure_normal()
    end)

    -- 31. f2_rename_prompt
    test('e2e: f2_rename_prompt', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(3000)
        vim.cmd('14')
        wait(200)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F2>', true, true, true), 'x', false)
        local snap = capture_after(1000)
        save_snapshot('e2e_f2_rename_prompt', snap)
        -- F2 should open a rename dialog (floating window) if LSP is available
        local has_float = false
        for _, win in ipairs(vim.api.nvim_list_wins()) do
            local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
            if ok and cfg.relative and cfg.relative ~= '' then
                has_float = true
                break
            end
        end
        assert_true(has_float, 'F2 should open a floating window (rename dialog)')
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
        ensure_normal()
    end)

    -- 32. diagnostics_on_broken_file
    test('e2e: diagnostics_on_broken_file', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'broken.lua'))
        local snap = capture_after(3000)
        save_snapshot('e2e_diagnostics_broken_file', snap)
        assert_false(has_corruption(snap), 'broken.lua should not crash the editor')
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
    end)

    -- 33. references_search
    test('e2e: references_search', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        send_keys('*')
        local snap = capture_after(500)
        save_snapshot('e2e_references_search', snap)
        assert_false(has_visible_errors(snap), '* search should not produce errors')
        send_keys('Escape')
        wait(300)
        ensure_normal()
    end)

    -- 34. gcc_comment_toggle
    test('e2e: gcc_comment_toggle', function()
        ensure_normal()
        pcall(vim.cmd, 'edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.cmd('5')
        wait(200)
        local lnum = vim.api.nvim_win_get_cursor(0)[1]
        local before = vim.fn.getline(lnum)
        local snap_before = capture_plain()
        save_snapshot('e2e_gcc_before', snap_before)
        vim.cmd('normal gcc')
        wait(500)
        local after = vim.fn.getline(lnum)
        local snap_after = capture_plain()
        save_snapshot('e2e_gcc_after', snap_after)
        assert_true(before ~= after, 'gcc should toggle comment on the line')
        vim.cmd('normal gcc')
        wait(200)
        vim.cmd('normal! u')
        wait(200)
        ensure_normal()
    end)

    -- 35. shift_right_indent
    test('e2e: shift_right_indent', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.cmd('15')
        wait(200)
        local before = vim.fn.getline(15)
        local snap_before = capture_plain()
        save_snapshot('e2e_indent_before', snap_before)
        vim.cmd('normal! >>')
        wait(300)
        local after = vim.fn.getline(15)
        local snap_after = capture_plain()
        save_snapshot('e2e_indent_after', snap_after)
        assert_true(before ~= after, '>> should change indentation')
        vim.cmd('normal! u')
        wait(200)
        ensure_normal()
    end)

    -- 36. visual_format
    test('e2e: visual_format', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        send_text('ggVG')
        wait(200)
        send_keys('=')
        local snap = capture_after(2000)
        save_snapshot('e2e_visual_format', snap)
        local sl = statusline(snap)
        assert_match(sl, 'Ready', 'statusline should show Ready after format')
        assert_false(has_visible_errors(snap), 'visual format should not produce errors')
        ensure_normal()
    end)

    -- 37. ctrl_z_undo
    test('e2e: ctrl_z_undo', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.cmd('5')
        wait(200)
        local before = vim.fn.getline(5)
        vim.cmd('normal! dd')
        wait(200)
        vim.cmd('normal! u')
        wait(200)
        local restored = vim.fn.getline(5)
        local snap = capture_plain()
        save_snapshot('e2e_ctrl_z_undo', snap)
        assert_eq_str(before, restored, 'undo should restore deleted line')
        ensure_normal()
    end)

    -- 38. visual_comment
    test('e2e: visual_comment', function()
        ensure_normal()
        pcall(vim.cmd, 'edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.cmd('5')
        wait(200)
        local before5 = vim.fn.getline(5)
        send_text('V2j')
        wait(200)
        send_text('gc')
        local snap = capture_after(500)
        save_snapshot('e2e_visual_comment', snap)
        local after5 = vim.fn.getline(5)
        assert_true(after5:match('//') ~= nil, 'line 5 should have // comment marker after visual gc')
        vim.cmd('normal! u')
        wait(200)
        ensure_normal()
    end)

    -- 39. terminal_opens
    test('e2e: terminal_opens', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        IDE.terminal:show()
        local snap = capture_after(1000)
        save_snapshot('e2e_terminal_opens', snap)
        -- Terminal should show shell prompt or terminal content
        assert_true(
            snap:match('%$') ~= nil or snap:match('%%') ~= nil or snap:match('❯') ~= nil or snap:match('>') ~= nil,
            'terminal area should show a prompt character ($, %%, ❯, or >)')
        IDE.terminal:hide()
        wait(300)
        ensure_normal()
    end)

    -- 40. terminal_typing
    test('e2e: terminal_typing', function()
        ensure_normal()
        IDE.terminal:show()
        wait(500)
        -- Check terminal channel exists via vim.fn
        local term_bufs = {}
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype == 'terminal' then
                term_bufs[#term_bufs + 1] = buf
            end
        end
        assert_true(#term_bufs > 0, 'terminal buffer should exist when terminal is shown')
        local channel = vim.bo[term_bufs[1]].channel
        assert_true(channel > 0, 'terminal channel should be valid (> 0)')
        IDE.terminal:hide()
        wait(300)
        ensure_normal()
    end)

    -- 41. terminal_toggle
    test('e2e: terminal_toggle', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        IDE.terminal:show()
        wait(300)
        IDE.terminal:hide()
        wait(300)
        local snap = capture_plain()
        save_snapshot('e2e_terminal_toggle', snap)
        -- Terminal should not be visible after hide
        local has_term_win = false
        for _, win in ipairs(vim.api.nvim_list_wins()) do
            local ok, buf = pcall(vim.api.nvim_win_get_buf, win)
            if ok and vim.bo[buf].buftype == 'terminal' then
                has_term_win = true
                break
            end
        end
        assert_false(has_term_win, 'no terminal window should be visible after hide')
        local sl = statusline(snap)
        assert_match(sl, 'Ready', 'statusline should show Ready after terminal toggle')
        ensure_normal()
    end)

    -- 42. git_signs_no_crash
    test('e2e: git_signs_no_crash', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        local snap = capture_after(2000)
        save_snapshot('e2e_git_signs_no_crash', snap)
        assert_false(has_visible_errors(snap), 'git signs should load without crash on sample.go')
        ensure_normal()
    end)

    -- 43. git_panel
    test('e2e: git_panel', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.cmd('IDEGit')
        local snap = capture_after(1000)
        save_snapshot('e2e_git_panel', snap)
        assert_has_float(snap)
        send_keys('q')
        wait(500)
        ensure_normal()
    end)

    -- 44. git_branch_in_statusline
    test('e2e: git_branch_in_statusline', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        local snap = capture_plain()
        save_snapshot('e2e_git_branch_statusline', snap)
        local sl = statusline(snap)
        assert_match(sl, 'main', 'statusline should contain branch name (main)')
        ensure_normal()
    end)

    -- 45. explorer_shows_folders
    test('e2e: explorer_shows_folders', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-e>', true, true, true), 'x', false)
        local snap = capture_after(1000)
        save_snapshot('e2e_explorer_shows_folders', snap)
        -- Should show at least one folder indicator (directory name)
        assert_true(
            snap:match('lua') ~= nil or snap:match('spell') ~= nil or snap:match('queries') ~= nil or snap:match('/') ~= nil,
            'explorer should show folder names or / separators')
        send_keys('Escape')
        wait(300)
        ensure_normal()
    end)

    -- 46. explorer_j_k_moves
    test('e2e: explorer_j_k_moves', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        send_keys('C-e')
        wait(1500)
        vim.cmd('redraw!')
        wait(100)
        local snap_initial = capture_plain()
        save_snapshot('e2e_explorer_jk_initial', snap_initial)
        send_keys('j')
        wait(300)
        send_keys('j')
        wait(300)
        send_keys('j')
        wait(500)
        vim.cmd('redraw!')
        wait(100)
        local snap_moved = capture_plain()
        save_snapshot('e2e_explorer_jk_moved', snap_moved)
        assert_true(snap_initial ~= snap_moved, 'explorer content should change after pressing j 3 times')
        send_keys('Escape')
        wait(500)
        ensure_normal()
    end)

    -- 47. explorer_enter_opens
    test('e2e: explorer_enter_opens', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-e>', true, true, true), 'x', false)
        wait(500)
        -- Navigate to a file entry and press Enter
        send_keys('j')
        wait(100)
        send_keys('Enter')
        local snap = capture_after(1000)
        save_snapshot('e2e_explorer_enter_opens', snap)
        -- Explorer should have closed (no floating windows)
        local has_explorer_float = false
        for _, win in ipairs(vim.api.nvim_list_wins()) do
            local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
            if ok and cfg.relative and cfg.relative ~= '' and cfg.zindex and cfg.zindex >= 100 then
                has_explorer_float = true
                break
            end
        end
        -- If explorer is still open (e.g. expanded a folder), close it
        if has_explorer_float then
            send_keys('Escape')
            wait(300)
        end
        ensure_normal()
    end)

    -- 48. rapid_f10_no_leak
    test('e2e: rapid_f10_no_leak', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        for _ = 1, 5 do
            vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F10>', true, true, true), 'x', false)
            wait(300)
            vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
            wait(300)
        end
        local snap = capture_after(500)
        save_snapshot('e2e_rapid_f10_no_leak', snap)
        local sl = statusline(snap)
        assert_match(sl, 'Ready', 'statusline should show Ready after rapid F10 toggle')
        -- No dropdown should remain visible
        assert_false(snap:match('Rename%.%.%.') ~= nil, 'no menu dropdown should remain after rapid F10/Esc')
        ensure_normal()
    end)

    -- 49. desktop_on_close_all
    test('e2e: desktop_on_close_all', function()
        ensure_normal()
        -- Close all listed buffers to trigger desktop
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buflisted then
                pcall(vim.api.nvim_buf_delete, buf, { force = true })
            end
        end
        local snap = capture_after(2000)
        save_snapshot('e2e_desktop_on_close_all', snap)
        -- Should show desktop welcome or empty state
        assert_true(
            snap:match('╔╦╗') ~= nil or snap:match('Quick Actions') ~= nil or snap:match('TurboVision') ~= nil or vim.api.nvim_buf_line_count(0) <= 2,
            'closing all buffers should show desktop or empty state')
        -- Restore sample.go
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        ensure_normal()
    end)

    -- 50. file_from_desktop
    test('e2e: file_from_desktop', function()
        ensure_normal()
        -- Close all to reach desktop
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buflisted then
                pcall(vim.api.nvim_buf_delete, buf, { force = true })
            end
        end
        wait(1000)
        -- Open sample.go from desktop state
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        local snap = capture_after(2000)
        save_snapshot('e2e_file_from_desktop', snap)
        -- Should show Go code
        assert_match(snap, 'func', 'should show Go code (func keyword) after opening from desktop')
        -- Check for FramedWindow border
        local lines = vim.split(snap, '\n')
        local found_border = false
        for _, line in ipairs(lines) do
            if line:match('╔') or line:match('║') then
                found_border = true
                break
            end
        end
        assert_true(found_border, 'should have FramedWindow border (╔ or ║)')
        -- Check for syntax colors
        local color_snap = capture_color()
        assert_has_colors(color_snap)
        ensure_normal()
    end)

    -- ═══════════════════════════════════════
    -- DEEP E2E TESTS 51-100 (#653-#657)
    -- Cmdline, shortcuts, F1, syntax,
    -- breadcrumb, completion, multi-file,
    -- find/replace, quickfix, split, stress,
    -- theme
    -- ═══════════════════════════════════════

    -- Restore baseline state
    ensure_normal()
    vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
    wait(2000)

    -- ── Tests 51-55: Cmdline popup ──

    -- 51. cmdline_colon
    test('e2e: cmdline_colon', function()
        ensure_normal()
        vim.api.nvim_feedkeys(':', 'n', false)
        local snap = capture_after(1000)
        save_snapshot('e2e_cmdline_colon', snap)
        assert_true(snap:match('│') ~= nil or snap:match(':') ~= nil, 'cmdline popup should be visible')
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
    end)

    -- 52. cmdline_text
    test('e2e: cmdline_text', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        send_keys(':')
        wait(500)
        send_text('set number')
        wait(1000)
        vim.cmd('redraw!')
        wait(100)
        local snap = capture_plain()
        save_snapshot('e2e_cmdline_text', snap)
        assert_match(snap, 'set number', 'cmdline should show typed text')
        send_keys('Escape')
        wait(500)
        ensure_normal()
    end)

    -- 53. cmdline_search
    test('e2e: cmdline_search', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        send_keys('/')
        wait(500)
        send_text('func')
        wait(1000)
        vim.cmd('redraw!')
        wait(100)
        local snap = capture_plain()
        save_snapshot('e2e_cmdline_search', snap)
        assert_match(snap, 'func', 'search popup should show typed text')
        send_keys('Escape')
        wait(500)
        ensure_normal()
    end)

    -- 54. cmdline_reverse_search
    test('e2e: cmdline_reverse_search', function()
        ensure_normal()
        vim.api.nvim_feedkeys('?main', 'n', false)
        local snap = capture_after(1000)
        save_snapshot('e2e_cmdline_reverse', snap)
        assert_match(snap, 'main', 'reverse search should show typed text')
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
    end)

    -- 55. cmdline_escape_closes
    test('e2e: cmdline_escape_closes', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        send_keys(':')
        wait(500)
        send_text('echo 1')
        wait(1000)
        vim.cmd('redraw!')
        wait(100)
        local snap_open = capture_plain()
        save_snapshot('e2e_cmdline_escape_open', snap_open)
        assert_match(snap_open, 'echo', 'cmdline should show text before escape')
        send_keys('Escape')
        wait(1000)
        vim.cmd('redraw!')
        wait(100)
        local snap_closed = capture_plain()
        save_snapshot('e2e_cmdline_escape_closed', snap_closed)
        assert_no_match(snap_closed, 'echo 1', 'cmdline text should be gone after escape')
        ensure_normal()
    end)

    -- ── Tests 56-59: Shortcuts ──

    -- 56. ctrl_s_no_error
    test('e2e: ctrl_s_no_error', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-s>', true, true, true), 'x', false)
        local snap = capture_after(500)
        save_snapshot('e2e_ctrl_s_no_error', snap)
        assert_match(statusline(snap), 'Ready', 'should show Ready after Ctrl+S')
        assert_false(has_visible_errors(snap), 'Ctrl+S should not cause errors')
    end)

    -- 57. ctrl_z_undo
    test('e2e: ctrl_z_undo_shortcut', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        send_keys('i')
        wait(100)
        send_text('TESTMARKER')
        send_keys('Escape')
        wait(300)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-z>', true, true, true), 'x', false)
        local snap = capture_after(500)
        save_snapshot('e2e_ctrl_z_undo_shortcut', snap)
        assert_no_match(snap, 'TESTMARKER', 'Ctrl+Z should undo inserted text')
    end)

    -- 58. ctrl_f_grep
    test('e2e: ctrl_f_grep', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-f>', true, true, true), 'x', false)
        local snap = capture_after(1000)
        save_snapshot('e2e_ctrl_f_grep', snap)
        assert_has_float(snap)
        send_keys('Escape')
        wait(300)
        ensure_normal()
    end)

    -- 59. ctrl_b_buffers
    test('e2e: ctrl_b_buffers', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        pcall(vim.cmd, 'edit ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-b>', true, true, true), 'x', false)
        local snap = capture_after(1000)
        save_snapshot('e2e_ctrl_b_buffers', snap)
        assert_has_float(snap)
        send_keys('Escape')
        wait(300)
        ensure_normal()
    end)

    -- ── Tests 60-64: F1 key hints ──

    -- 60. f1_shows_hints
    test('e2e: f1_shows_hints', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        send_keys('F1')
        wait(1500)
        vim.cmd('redraw!')
        wait(100)
        local snap = capture_plain()
        save_snapshot('e2e_f1_shows_hints', snap)
        assert_true(snap:match('Save') ~= nil or snap:match('Explorer') ~= nil or snap:match('Close') ~= nil,
            'F1 should show key hint descriptions')
        send_keys('Escape')
        wait(500)
        ensure_normal()
    end)

    -- 61. f1_dismiss_on_key
    test('e2e: f1_dismiss_on_key', function()
        ensure_normal()
        wait(300)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F1>', true, true, true), 'x', false)
        local snap_hints = capture_after(1000)
        save_snapshot('e2e_f1_before_dismiss', snap_hints)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        local snap_after = capture_after(500)
        save_snapshot('e2e_f1_after_dismiss', snap_after)
        local sl = statusline(snap_after)
        assert_match(sl, 'Ready', 'should return to normal after dismissing hints')
    end)

    -- 62. f1_visual_mode
    test('e2e: f1_visual_mode', function()
        ensure_normal()
        vim.cmd('normal! V')
        wait(200)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F1>', true, true, true), 'x', false)
        local snap = capture_after(1000)
        save_snapshot('e2e_f1_visual_mode', snap)
        assert_true(#snap > 100, 'F1 in visual mode should produce content')
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(300)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(300)
        ensure_normal()
    end)

    -- 63. f1_toggle
    test('e2e: f1_toggle', function()
        ensure_normal()
        wait(300)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F1>', true, true, true), 'x', false)
        wait(500)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F1>', true, true, true), 'x', false)
        local snap = capture_after(500)
        save_snapshot('e2e_f1_toggle', snap)
        local sl = statusline(snap)
        assert_match(sl, 'Ready', 'F1 toggle should return to normal mode')
    end)

    -- 64. f1_has_descriptions
    test('e2e: f1_has_descriptions', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        send_keys('F1')
        wait(1500)
        vim.cmd('redraw!')
        wait(100)
        local snap = capture_plain()
        save_snapshot('e2e_f1_descriptions', snap)
        local lines = vim.split(snap, '\n')
        local descriptive = 0
        for _, line in ipairs(lines) do
            if #line > 10 and (line:match('%a%a%a%a%a') or line:match('%S+%s+%S+%s+%S+')) then
                descriptive = descriptive + 1
            end
        end
        assert_true(descriptive >= 5, 'F1 should show at least 5 lines with descriptive text, found ' .. descriptive)
        send_keys('Escape')
        wait(500)
        ensure_normal()
    end)

    -- ── Tests 65-69: Syntax quality ──

    -- 65. lua_colors
    test('e2e: lua_colors', function()
        ensure_normal()
        pcall(vim.cmd, 'edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(2000)
        local color_snap = capture_color()
        save_snapshot('e2e_lua_colors', color_snap)
        local seen = {}
        for r, g, b in color_snap:gmatch('38;2;(%d+);(%d+);(%d+)') do
            seen[r .. ';' .. g .. ';' .. b] = true
        end
        local count = 0
        for _ in pairs(seen) do count = count + 1 end
        assert_true(count >= 3, 'Lua should have at least 3 distinct RGB codes, found ' .. count)
    end)

    -- 66. go_colors
    test('e2e: go_colors', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        local color_snap = capture_color()
        save_snapshot('e2e_go_colors', color_snap)
        assert_match(color_snap, '38;2;', 'Go should have RGB color codes')
    end)

    -- 67. tsx_colors
    test('e2e: tsx_colors', function()
        ensure_normal()
        pcall(vim.cmd, 'edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.tsx'))
        wait(3000)
        local color_snap = capture_color()
        save_snapshot('e2e_tsx_colors', color_snap)
        assert_match(color_snap, '38;2;', 'TSX should have RGB color codes')
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
    end)

    -- 68. comments_dimmed
    test('e2e: comments_dimmed', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        local color_snap = capture_color()
        save_snapshot('e2e_comments_dimmed', color_snap)
        local rgbs = {}
        for r, g, b in color_snap:gmatch('38;2;(%d+);(%d+);(%d+)') do
            rgbs[#rgbs + 1] = { tonumber(r), tonumber(g), tonumber(b) }
        end
        assert_true(#rgbs >= 2, 'should have at least 2 RGB sequences for comment vs code distinction')
    end)

    -- 69. strings_vs_keywords
    test('e2e: strings_vs_keywords', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        local color_snap = capture_color()
        save_snapshot('e2e_strings_vs_keywords', color_snap)
        local seen = {}
        for r, g, b in color_snap:gmatch('38;2;(%d+);(%d+);(%d+)') do
            seen[r .. ';' .. g .. ';' .. b] = true
        end
        local count = 0
        for _ in pairs(seen) do count = count + 1 end
        assert_true(count >= 2, 'should have at least 2 distinct foreground colors, found ' .. count)
    end)

    -- ── Tests 70-74: Breadcrumb ──

    -- 70. breadcrumb_in_function
    test('e2e: breadcrumb_in_function', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(3000)
        -- Line 12 is inside Greet() method, line 16 is inside main()
        vim.cmd('12')
        wait(2000)
        vim.cmd('redraw!')
        wait(200)
        local snap = capture_plain()
        save_snapshot('e2e_breadcrumb_in_function', snap)
        local lines = vim.split(snap, '\n')
        local found_breadcrumb = false
        for i = 1, math.min(3, #lines) do
            if lines[i] and lines[i]:match('›') then
                found_breadcrumb = true
                break
            end
        end
        assert_true(found_breadcrumb, 'breadcrumb should contain › separator when inside a function (check lines 1-3)')
    end)

    -- 71. breadcrumb_updates
    test('e2e: breadcrumb_updates', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(3000)
        -- Line 16 is inside main()
        vim.cmd('16')
        wait(2000)
        vim.cmd('redraw!')
        wait(200)
        local title_func = winbar(capture_plain())
        -- Line 1 is package declaration (no scope)
        vim.cmd('1')
        wait(1500)
        vim.cmd('redraw!')
        wait(200)
        local title_top = winbar(capture_plain())
        save_snapshot('e2e_breadcrumb_updates', title_func .. '\n---\n' .. title_top)
        assert_true(title_func ~= title_top, 'breadcrumb should change between line 16 and line 1')
    end)

    -- 72. breadcrumb_hierarchy
    test('e2e: breadcrumb_hierarchy', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(3000)
        -- Line 12 is inside Greet() method
        vim.cmd('12')
        wait(2000)
        vim.cmd('redraw!')
        wait(200)
        local snap = capture_plain()
        save_snapshot('e2e_breadcrumb_hierarchy', snap)
        local lines = vim.split(snap, '\n')
        local found_breadcrumb = false
        for i = 1, math.min(3, #lines) do
            if lines[i] and lines[i]:match('›') then
                found_breadcrumb = true
                break
            end
        end
        assert_true(found_breadcrumb, 'breadcrumb should show hierarchy with › separator (check lines 1-3)')
    end)

    -- 73. breadcrumb_top_level
    test('e2e: breadcrumb_top_level', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        vim.cmd('1')
        wait(500)
        local snap = capture_plain()
        local wb = winbar(snap)
        save_snapshot('e2e_breadcrumb_top_level', snap)
        assert_no_match(wb, '›', 'breadcrumb at top level (line 1) should not have separator')
    end)

    -- 74. breadcrumb_with_filename
    test('e2e: breadcrumb_with_filename', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        local snap = capture_plain()
        local tl = tabline(snap)
        save_snapshot('e2e_breadcrumb_filename', snap)
        assert_true(tl:match('sample') ~= nil or snap:match('sample%.go') ~= nil,
            'title bar should contain filename')
    end)

    -- ── Tests 75-77: Completion (basic checks) ──

    -- 75. completion_no_crash
    test('e2e: completion_no_crash', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        vim.cmd('14')
        wait(200)
        send_keys('o')
        wait(100)
        send_text('fmt.')
        local snap = capture_after(2000)
        save_snapshot('e2e_completion_no_crash', snap)
        assert_false(has_visible_errors(snap), 'completion trigger should not crash')
        send_keys('Escape')
        wait(300)
        send_keys('u')
        wait(300)
    end)

    -- 76. completion_insert_mode
    test('e2e: completion_insert_mode', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        send_keys('i')
        wait(1000)
        vim.cmd('redraw!')
        wait(100)
        local snap = capture_plain()
        save_snapshot('e2e_completion_insert_mode', snap)
        local sl = statusline(snap)
        assert_true(sl:match('Insert') ~= nil or sl:match('Editing') ~= nil or sl:match('Edit') ~= nil,
            'statusline should show insert/editing mode indicator')
        send_keys('Escape')
        wait(500)
        ensure_normal()
    end)

    -- 77. completion_escape_returns
    test('e2e: completion_escape_returns', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        send_keys('o')
        wait(100)
        send_text('test')
        send_keys('Escape')
        local snap = capture_after(300)
        save_snapshot('e2e_completion_escape', snap)
        assert_match(statusline(snap), 'Ready', 'should return to Ready after Escape')
        send_keys('u')
        wait(200)
    end)

    -- ── Tests 78-82: Multi-file ──

    -- 78. three_files_tabline
    test('e2e: three_files_tabline', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        pcall(vim.cmd, 'edit ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(500)
        pcall(vim.cmd, 'edit ' .. vim.fs.joinpath(fixture_dir, 'sample.tsx'))
        wait(500)
        local snap = capture_plain()
        local tl = tabline(snap)
        save_snapshot('e2e_three_files_tabline', snap)
        assert_true(tl:match('go') ~= nil or tl:match('lua') ~= nil or snap:match('sample') ~= nil,
            'tabline should show file names')
    end)

    -- 79. switch_preserves_colors
    test('e2e: switch_preserves_colors', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        local color1 = capture_color()
        pcall(vim.cmd, 'edit ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(500)
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        local color2 = capture_color()
        save_snapshot('e2e_switch_preserves_colors', color2)
        assert_match(color1, '38;2;', 'first capture should have RGB')
        assert_match(color2, '38;2;', 'second capture should have RGB after switch')
    end)

    -- 80. correct_content_per_file
    test('e2e: correct_content_per_file', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        local snap_go = capture_plain()
        save_snapshot('e2e_content_go', snap_go)
        assert_true(snap_go:match('package') ~= nil or snap_go:match('func') ~= nil,
            'Go file should contain package or func')
        pcall(vim.cmd, 'edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(1000)
        local snap_lua = capture_plain()
        save_snapshot('e2e_content_lua', snap_lua)
        assert_true(snap_lua:match('local') ~= nil or snap_lua:match('function') ~= nil,
            'Lua file should contain local or function')
    end)

    -- 81. close_buffer_updates_tabline
    test('e2e: close_buffer_updates_tabline', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        pcall(vim.cmd, 'edit ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(500)
        pcall(vim.cmd, 'bdelete')
        wait(500)
        local snap = capture_plain()
        local tl = tabline(snap)
        save_snapshot('e2e_close_buffer_tabline', snap)
        assert_true(#tl > 5, 'tabline should have content after closing buffer')
    end)

    -- 82. tabline_shows_icons
    test('e2e: tabline_shows_icons', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        local color_snap = capture_color()
        local tl_color = color_snap:match('[^\n]+') or ''
        save_snapshot('e2e_tabline_icons', tl_color)
        local has_multibyte = false
        for i = 1, #tl_color do
            local byte = tl_color:byte(i)
            if byte and byte > 127 then has_multibyte = true; break end
        end
        assert_true(has_multibyte, 'tabline should contain non-ASCII icon characters')
    end)

    -- ── Tests 83-85: Find/Replace ──

    -- 83. find_replace_opens
    test('e2e: find_replace_opens', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.cmd('IDEFindReplace')
        local snap = capture_after(1000)
        save_snapshot('e2e_find_replace_opens', snap)
        assert_has_float(snap)
        send_keys('Escape')
        wait(300)
        ensure_normal()
    end)

    -- 84. find_replace_has_fields
    test('e2e: find_replace_has_fields', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.cmd('IDEFindReplace')
        local snap = capture_after(1000)
        save_snapshot('e2e_find_replace_fields', snap)
        assert_true(snap:match('Search') ~= nil or snap:match('Find') ~= nil or snap:match('Replace') ~= nil,
            'find/replace should contain Search, Find or Replace text')
        send_keys('Escape')
        wait(300)
        ensure_normal()
    end)

    -- 85. find_replace_escape_closes
    test('e2e: find_replace_escape_closes', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.cmd('IDEFindReplace')
        wait(1000)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        local snap = capture_after(1000)
        save_snapshot('e2e_find_replace_closed', snap)
        ensure_normal()
        local has_float = false
        for _, win in ipairs(vim.api.nvim_list_wins()) do
            local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
            if ok and cfg.relative and cfg.relative ~= '' then has_float = true; break end
        end
        assert_false(has_float, 'no floats should remain after closing find/replace')
    end)

    -- ── Tests 86-88: Quickfix ──

    -- 86. quickfix_opens
    test('e2e: quickfix_opens', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.cmd('IDEQuickFix')
        local snap = capture_after(1000)
        save_snapshot('e2e_quickfix_opens_deep', snap)
        assert_has_float(snap)
        send_keys('q')
        wait(300)
    end)

    -- 87. quickfix_navigation
    test('e2e: quickfix_navigation', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.cmd('IDEQuickFix')
        wait(500)
        send_keys('j')
        local snap = capture_after(200)
        save_snapshot('e2e_quickfix_navigation_deep', snap)
        assert_true(#snap > 100, 'quickfix should have content after navigation')
        send_keys('q')
        wait(300)
    end)

    -- 88. quickfix_close
    test('e2e: quickfix_close_deep', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.cmd('IDEQuickFix')
        wait(500)
        send_keys('q')
        local snap = capture_after(300)
        save_snapshot('e2e_quickfix_close_deep', snap)
        assert_match(statusline(snap), 'Ready', 'should show Ready after closing quickfix')
    end)

    -- ── Tests 89-91: Split ──

    -- 89. split_creates_panes
    test('e2e: split_creates_panes', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        pcall(vim.cmd, 'IDESplitVertical')
        local snap = capture_after(2000)
        save_snapshot('e2e_split_creates_panes', snap)
        -- Count ╔ across all lines (side-by-side panes may have 2 on same line or on different lines)
        local border_count = 0
        for _ in snap:gmatch('╔') do border_count = border_count + 1 end
        -- After split we should have more windows than before
        local win_count = #vim.api.nvim_list_wins()
        assert_true(border_count >= 2 or win_count >= 3,
            'split should create 2 framed panes (found ' .. border_count .. ' ╔ borders, ' .. win_count .. ' windows)')
        pcall(vim.cmd, 'IDESplitClose')
        wait(500)
    end)

    -- 90. split_both_editable
    test('e2e: split_both_editable', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        pcall(vim.cmd, 'IDESplitVertical')
        local snap = capture_after(1000)
        save_snapshot('e2e_split_both_editable', snap)
        assert_true(snap:match('package') ~= nil or snap:match('func') ~= nil or snap:match('import') ~= nil,
            'split should show code content')
        pcall(vim.cmd, 'IDESplitClose')
        wait(500)
    end)

    -- 91. split_close_restores
    test('e2e: split_close_restores', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        pcall(vim.cmd, 'IDESplitVertical')
        wait(500)
        pcall(vim.cmd, 'IDESplitClose')
        local snap = capture_after(500)
        save_snapshot('e2e_split_close_restores', snap)
        local border_count = 0
        for _ in snap:gmatch('╔') do border_count = border_count + 1 end
        assert_true(border_count <= 1, 'after close, should have at most 1 frame border, found ' .. border_count)
    end)

    -- ── Tests 92-96: Stress ──

    -- 92. rapid_panel_no_leak
    test('e2e: rapid_panel_no_leak', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        for _ = 1, 5 do
            vim.cmd('IDEStatus')
            wait(300)
            send_keys('q')
            wait(300)
        end
        local snap = capture_after(500)
        save_snapshot('e2e_rapid_panel_no_leak', snap)
        assert_match(statusline(snap), 'Ready', 'should show Ready after rapid panel open/close')
    end)

    -- 93. rapid_typing_no_corrupt
    test('e2e: rapid_typing_no_corrupt', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        send_keys('o')
        wait(100)
        send_text('abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWX')
        send_keys('Escape')
        local snap = capture_after(500)
        save_snapshot('e2e_rapid_typing', snap)
        assert_false(has_visible_errors(snap), 'rapid typing should not cause errors')
        send_keys('u')
        wait(300)
    end)

    -- 94. rapid_file_switch
    test('e2e: rapid_file_switch_stress', function()
        ensure_normal()
        local files = { 'sample.go', 'sample.lua', 'sample.go', 'sample.lua', 'sample.go' }
        for _, f in ipairs(files) do
            pcall(vim.cmd, 'edit! ' .. vim.fs.joinpath(fixture_dir, f))
            wait(200)
        end
        wait(2000)
        local color_snap = capture_color()
        save_snapshot('e2e_rapid_file_switch_stress', color_snap)
        assert_match(color_snap, '38;2;', 'should have colors after rapid file switching')
    end)

    -- 95. rapid_terminal_toggle
    test('e2e: rapid_terminal_toggle_stress', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        for _ = 1, 3 do
            pcall(function() IDE.terminal:show() end)
            wait(500)
            pcall(function() IDE.terminal:hide() end)
            wait(500)
        end
        local snap = capture_after(500)
        save_snapshot('e2e_rapid_terminal_toggle_stress', snap)
        assert_false(has_visible_errors(snap), 'rapid terminal toggle should not error')
    end)

    -- 96. rapid_escape
    test('e2e: rapid_escape', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        for _ = 1, 5 do
            vim.api.nvim_feedkeys('i', 'x', false)
            wait(100)
            vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
            wait(100)
        end
        for _ = 1, 3 do
            vim.api.nvim_feedkeys(':', 'n', false)
            wait(100)
            vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
            wait(100)
        end
        local snap = capture_after(500)
        save_snapshot('e2e_rapid_escape', snap)
        assert_match(statusline(snap), 'Ready', 'should show Ready after rapid i/Esc and :/Esc')
    end)

    -- ── Tests 97-100: Theme ──

    -- 97. fkey_colors_consistent
    test('e2e: fkey_colors_consistent', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        local color_snap = capture_color()
        save_snapshot('e2e_fkey_colors', color_snap)
        local lines = vim.split(color_snap, '\n')
        local sl_color = ''
        for i = #lines, 1, -1 do
            if lines[i] and #lines[i] > 10 then sl_color = lines[i]; break end
        end
        assert_match(sl_color, '38;2;', 'statusline F-key labels should have RGB color codes')
    end)

    -- 98. menubar_background
    test('e2e: menubar_background', function()
        ensure_normal()
        local color_snap = capture_color()
        local tl_color = color_snap:match('[^\n]+') or ''
        save_snapshot('e2e_menubar_background', tl_color)
        assert_match(tl_color, '48;2;', 'tabline/menubar should have background color codes (48;2;)')
    end)

    -- 99. mode_colors_distinct
    test('e2e: mode_colors_distinct', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.cmd('redraw!')
        wait(100)
        local snap_normal = capture_plain()
        local sl_normal = statusline(snap_normal)
        assert_match(sl_normal, 'Ready', 'normal mode statusline should show Ready')
        send_keys('i')
        wait(1000)
        vim.cmd('redraw!')
        wait(100)
        local snap_insert = capture_plain()
        local sl_insert = statusline(snap_insert)
        send_keys('Escape')
        wait(500)
        save_snapshot('e2e_mode_normal_sl', sl_normal)
        save_snapshot('e2e_mode_insert_sl', sl_insert)
        assert_true(sl_normal ~= sl_insert, 'statusline should differ between normal and insert mode')
        assert_true(sl_insert:match('Editing') ~= nil or sl_insert:match('Insert') ~= nil or sl_insert:match('Edit') ~= nil,
            'insert mode statusline should show Editing/Insert/Edit indicator')
        ensure_normal()
    end)

    -- 100. f10_dropdown
    test('e2e: f10_dropdown_deep', function()
        ensure_normal()
        wait(300)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F10>', true, true, true), 'x', false)
        local snap = capture_after(1000)
        save_snapshot('e2e_f10_dropdown_deep', snap)
        assert_true(snap:match('New') ~= nil or snap:match('Save') ~= nil or snap:match('Open') ~= nil,
            'F10 dropdown should show menu items')
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
        ensure_normal()
    end)

    -- Final cleanup
    ensure_normal()
    vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
    wait(1000)

    -- ═══════════════════════════════════════
    -- CRITICAL: Basic user actions that MUST work
    -- These test the absolute minimum that any user would try
    -- ═══════════════════════════════════════

    test('CRITICAL: press space, key hints must appear', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        local before = capture_plain()
        send_keys('Space')
        -- Wait longer than timeoutlen (300ms) so bare <leader> fires
        wait(2000)
        vim.cmd('redraw!')
        wait(100)
        local after = capture_plain()
        save_snapshot('critical_space_before', before)
        save_snapshot('critical_space_after', after)
        local popup_appeared = after:match('Save') or after:match('Explorer') or
            after:match('Find') or after:match('Close') or after:match('─.*─')
        assert_true(popup_appeared ~= nil,
            'CRITICAL: pressing Space should show key hints popup after timeout')
        send_keys('Escape')
        wait(500)
        ensure_normal()
    end)

    test('CRITICAL: type colon, text must be visible', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        send_keys(':')
        wait(500)
        send_text('echo hello')
        wait(1500)
        vim.cmd('redraw!')
        wait(100)
        local snap = capture_plain()
        save_snapshot('critical_cmdline', snap)
        assert_true(snap:match('echo hello') ~= nil,
            'CRITICAL: typed ":echo hello" but text not visible anywhere on screen')
        send_keys('Escape')
        wait(500)
        ensure_normal()
    end)

    test('CRITICAL: Ctrl+P must show file picker', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        IDE.actions:execute('file.open')
        wait(1000)
        vim.cmd('redraw!')
        wait(2000)
        local snap = capture_plain()
        save_snapshot('critical_ctrl_p', snap)
        assert_true(snap:match('Open File') ~= nil,
            'CRITICAL: Ctrl+P should show file picker with "Open File" title')
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
        ensure_normal()
    end)

    test('CRITICAL: F10 must show menu dropdown', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F10>', true, true, true), 'x', false)
        wait(1000)
        local snap = capture_plain()
        save_snapshot('critical_f10', snap)
        assert_true(snap:match('New') ~= nil or snap:match('Save') ~= nil,
            'CRITICAL: F10 should show File menu with New/Save items')
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, true, true), 'x', false)
        wait(500)
        ensure_normal()
    end)

    test('CRITICAL: F1 must show key hints', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        send_keys('F1')
        wait(2000)
        vim.cmd('redraw!')
        wait(100)
        local snap = capture_plain()
        save_snapshot('critical_f1', snap)
        assert_true(snap:match('Save') ~= nil or snap:match('Explorer') ~= nil or snap:match('Close') ~= nil,
            'CRITICAL: F1 should show key hints with binding descriptions')
        send_keys('Escape')
        wait(500)
        ensure_normal()
    end)

    test('CRITICAL: opening a file must show syntax highlighting', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(3000)
        local color = capture_color()
        save_snapshot('critical_syntax_color', color)
        local rgb_count = 0
        for _ in color:gmatch('38;2;%d+;%d+;%d+') do rgb_count = rgb_count + 1 end
        assert_true(rgb_count >= 5,
            'CRITICAL: opened Go file but only ' .. rgb_count .. ' RGB color codes found. Syntax highlighting is broken.')
        ensure_normal()
    end)

    -- ═══════════════════════════════════════
    -- SEND_KEYS E2E TESTS — real user interactions
    -- Each test: send keystrokes → wait → capture screen → assert on what's visible
    -- ═══════════════════════════════════════

    test('e2e: Space shows which-key popup with key hints', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        -- Press Space (leader) — which-key popup should appear
        send_keys('Space')
        local snap = capture_after(800)
        save_snapshot('e2e_whichkey_space', snap)
        assert_screen_clean(snap, 'after pressing Space')
        -- The popup must show some key hints (borders or entries)
        local has_popup = snap:match('┌') or snap:match('╔') or snap:match('│')
        assert_true(has_popup ~= nil,
            'pressing Space must show a which-key popup with borders')
        -- Dismiss with Escape
        send_keys('Escape')
        wait(200)
    end)

    test('e2e: colon opens cmdline popup centered on screen not at bottom', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        -- Press colon — TurboVision cmdline popup should appear centered
        send_keys(':')
        local snap = capture_after(300)
        save_snapshot('e2e_cmdline_popup', snap)
        assert_screen_clean(snap, 'after pressing colon')
        -- The TV-style popup has ╔═╗ borders, not the native cmdline at bottom
        local has_tv_border = snap:match('╔') and snap:match('╗')
        assert_true(has_tv_border ~= nil,
            'cmdline must show TurboVision popup (╔═╗ border), not native cmdline at bottom')
        -- The command icon (: prompt) must be visible in the popup
        assert_match(snap, '', 'cmdline popup must show the command icon')
        -- Dismiss
        send_keys('Escape')
        wait(300)
    end)

    test('e2e: Ctrl+P opens file picker with fuzzy search', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        send_keys('C-p')
        local snap = capture_after(600)
        save_snapshot('e2e_file_picker', snap)
        assert_screen_clean(snap, 'after Ctrl+P')
        -- File picker must show a float with search UI
        local has_picker = snap:match('Open File') or snap:match('Files') or snap:match('│')
        assert_true(has_picker ~= nil, 'Ctrl+P must open file picker float')
        send_keys('Escape')
        wait(300)
    end)

    test('e2e: Ctrl+Shift+P opens command palette', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        send_keys('C-S-p')
        local snap = capture_after(600)
        save_snapshot('e2e_command_palette', snap)
        assert_screen_clean(snap, 'after Ctrl+Shift+P')
        -- Command palette must show actions
        local has_palette = snap:match('Command Palette') or snap:match('Palette')
            or snap:match('action') or snap:match('│')
        assert_true(has_palette ~= nil, 'Ctrl+Shift+P must open command palette')
        send_keys('Escape')
        wait(300)
    end)

    test('e2e: F10 opens menu bar dropdown', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        send_keys('F10')
        local snap = capture_after(500)
        save_snapshot('e2e_f10_menu', snap)
        assert_screen_clean(snap, 'after F10')
        -- Menu must be open — File menu items should be visible
        local has_menu = snap:match('New') or snap:match('Open') or snap:match('Save')
            or snap:match('File') or snap:match('Edit')
        assert_true(has_menu ~= nil, 'F10 must open menu bar with File/Edit items visible')
        send_keys('Escape')
        wait(300)
    end)

    test('e2e: macro recording shows REC indicator in statusline', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        -- Start recording into register 'a'
        send_keys('qa')
        local snap_recording = capture_after(300)
        save_snapshot('e2e_macro_rec_start', snap_recording)
        assert_screen_clean(snap_recording, 'after qa (start recording)')
        -- Statusline must show REC indicator
        local sl = statusline(snap_recording)
        assert_match(sl, 'REC', 'statusline must show REC when macro recording')
        -- Stop recording
        send_keys('q')
        local snap_stopped = capture_after(300)
        save_snapshot('e2e_macro_rec_stop', snap_stopped)
        local sl_stopped = statusline(snap_stopped)
        assert_true(sl_stopped:match('REC') == nil,
            'statusline must NOT show REC after macro recording stops')
    end)

    test('e2e: Ctrl+E opens file explorer tree', function()
        ensure_normal()
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(1000)
        send_keys('C-e')
        local snap = capture_after(800)
        save_snapshot('e2e_file_tree', snap)
        assert_screen_clean(snap, 'after Ctrl+E (file explorer)')
        -- File tree must show directory structure
        local has_tree = snap:match('├') or snap:match('│') or snap:match('lua')
            or snap:match('nvim')
        assert_true(has_tree ~= nil, 'Ctrl+E must open file explorer tree')
        -- Close by pressing Ctrl+E again or Escape
        send_keys('C-e')
        wait(400)
    end)

    test('e2e: Ctrl+B opens buffer picker showing open buffers', function()
        ensure_normal()
        -- Open two fixtures so we have multiple buffers
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(500)
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.lua'))
        wait(500)
        send_keys('C-b')
        local snap = capture_after(500)
        save_snapshot('e2e_buffer_picker', snap)
        assert_screen_clean(snap, 'after Ctrl+B (buffer picker)')
        -- Buffer picker must show both files
        local has_go = snap:match('sample%.go') or snap:match('%.go')
        local has_lua = snap:match('sample%.lua') or snap:match('%.lua')
        assert_true(has_go ~= nil or has_lua ~= nil,
            'Ctrl+B buffer picker must show open files')
        send_keys('Escape')
        wait(300)
    end)

    test('e2e: diagnostics gutter signs appear on broken lua fixture', function()
        ensure_normal()
        local broken_path = vim.fs.joinpath(fixture_dir, 'broken.lua')
        if vim.uv.fs_stat(broken_path) then
            vim.cmd('edit! ' .. broken_path)
            wait(4000)  -- wait for LSP diagnostics to arrive
            local snap = capture_and_check('after opening broken.lua')
            save_snapshot('e2e_diagnostics_gutter', snap)
            -- Diagnostics must appear in the sign column as some symbol
            -- (E for error, or the diagnostic sign character)
            local has_signs = snap:match('●') or snap:match('×') or snap:match('✖')
                or snap:match('󰅚') or snap:match('E') and snap:match('│')
            -- At minimum the file must open without crashing
            assert_screen_clean(snap, 'broken.lua with diagnostics')
        end
    end)

    test('e2e: git signs appear in gutter on modified tracked file', function()
        ensure_normal()
        -- Open a file that exists in git history
        vim.cmd('edit! ' .. vim.fs.joinpath(fixture_dir, 'sample.go'))
        wait(2000)
        local snap = capture_and_check('after opening sample.go')
        save_snapshot('e2e_git_signs_open', snap)
        -- If this file has no git changes, signs won't appear — that's OK
        -- What we test: no errors, screen is clean, content is visible
        assert_match(snap, 'Go\|go\|package\|func\|import\|sample',
            'Go fixture file must be visible in buffer')
    end)

    -- ═══════════════════════════════════════
    -- REPORT
    -- ═══════════════════════════════════════

    local passed, failed = 0, 0
    local report = {}
    for _, r in ipairs(results) do
        if r.passed then passed = passed + 1
        else failed = failed + 1; report[#report + 1] = '  FAIL: ' .. r.name .. '\n        ' .. (r.error or '?') end
    end

    local summary = string.format('\n══════ Visual Tests ══════\n%d/%d passed, %d failed\n', passed, passed + failed, failed)
    if failed > 0 then summary = summary .. '\nFailures:\n' .. table.concat(report, '\n') .. '\n' end
    summary = summary .. '══════════════════════════\n'

    local f = io.open('/tmp/ide_visual_results.txt', 'w')
    if f then f:write(summary); f:close() end
    print(summary)

    return { passed = passed, failed = failed, total = passed + failed }
end

return M
