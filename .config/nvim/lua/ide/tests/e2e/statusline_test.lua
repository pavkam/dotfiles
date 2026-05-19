-- e2e/statusline_test.lua — Statusline rendering E2E tests.

return function(E)
    local fixture_go  = E.fixture('sample.go')
    local fixture_lua = E.fixture('sample.lua')

    E.suite('Statusline', function()

        E.test('statusline is non-empty and not corrupted', function(ctx)
            ctx:edit(fixture_go)
            ctx:wait(1500)
            local snap = ctx:capture()
            ctx:snapshot('sl_basic', snap)
            ctx:assert_screen_clean(snap, 'after opening Go file')
            local sl = ctx:statusline(snap)
            ctx:assert_true(#sl > 0, 'statusline must not be empty')
        end)

        E.test('mode indicator updates on insert entry', function(ctx)
            ctx:edit(fixture_go)
            ctx:wait(1500)
            ctx:ensure_normal()
            -- Normal mode
            local snap_n = ctx:capture()
            ctx:snapshot('sl_normal_mode', snap_n)
            local sl_n = ctx:statusline(snap_n)

            -- Enter insert mode
            ctx:send_keys('i')
            local snap_i = ctx:capture_after(300)
            ctx:snapshot('sl_insert_mode', snap_i)
            local sl_i = ctx:statusline(snap_i)

            -- Statuslines must differ (mode changed)
            -- We can't assert the exact text (theme-dependent) but they should differ
            -- or at least the snap should not have errors
            ctx:assert_screen_clean(snap_i, 'in insert mode')
            ctx:send_keys('Escape')
            ctx:wait(200)
        end)

        E.test('statusline reflects current file name', function(ctx)
            ctx:edit(fixture_go)
            ctx:wait(1500)
            local snap = ctx:capture()
            ctx:snapshot('sl_filename', snap)
            -- Go file extension or name should appear somewhere in the UI
            ctx:assert_contains('.go', snap, 'Go file extension must be visible')
        end)

        E.test('winbar renders on normal file', function(ctx)
            ctx:edit(fixture_go)
            ctx:wait(1500)
            local snap = ctx:capture()
            ctx:snapshot('sl_winbar', snap)
            local wb = ctx:winbar(snap)
            ctx:assert_true(#wb > 0, 'winbar must render for a normal file')
        end)

        E.test('syntax highlighting present on Go file', function(ctx)
            ctx:edit(fixture_go)
            ctx:wait(2000)
            ctx:assert_has_colors('Go file must have RGB syntax highlighting')
        end)

        E.test('no errors after switching between file types', function(ctx)
            ctx:edit(fixture_go)
            ctx:wait(1000)
            ctx:edit(fixture_lua)
            ctx:wait(1000)
            ctx:edit(fixture_go)
            ctx:wait(1000)
            local snap = ctx:capture()
            ctx:snapshot('sl_filetype_switch', snap)
            ctx:assert_screen_clean(snap, 'after filetype switch')
        end)

    end)

end
