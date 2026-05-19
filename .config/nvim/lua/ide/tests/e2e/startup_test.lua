-- e2e/startup_test.lua — Clean startup E2E tests.
-- Verifies Neovim starts without errors, UI renders correctly,
-- and all extensions load in time.

return function(E)

    E.suite('Startup', function()

        E.test('no errors on clean startup', function(ctx)
            -- Just started — wait for full initialization
            ctx:wait(3000)
            local snap = ctx:capture()
            ctx:snapshot('startup_initial', snap)
            ctx:assert_screen_clean(snap, 'after startup')
        end)

        E.test('statusline renders on startup', function(ctx)
            ctx:wait(3000)
            local snap = ctx:capture()
            ctx:snapshot('startup_statusline', snap)
            local sl = ctx:statusline(snap)
            ctx:assert_true(#sl > 0, 'statusline must not be empty after startup')
        end)

        E.test('tabline / menubar renders on startup', function(ctx)
            ctx:wait(3000)
            local snap = ctx:capture()
            ctx:snapshot('startup_tabline', snap)
            local tl = ctx:tabline(snap)
            ctx:assert_true(#tl > 0, 'tabline / menubar must not be empty after startup')
        end)

        E.test('no leaked command text in buffer on startup', function(ctx)
            ctx:wait(3000)
            local snap = ctx:capture()
            ctx:snapshot('startup_nocorruption', snap)
            -- Buffer corruption: :lua or :IDETest leaked into buffer content
            ctx:assert_not_contains(':lua ', snap, 'no command text should leak into buffer')
            ctx:assert_not_contains(':IDETest', snap, 'no IDETest command should be visible')
        end)

        E.test('opening a Go file produces no errors', function(ctx)
            ctx:wait(2000)
            ctx:edit(E.fixture('sample.go'), 2000)
            local snap = ctx:capture()
            ctx:snapshot('startup_go_file', snap)
            ctx:assert_screen_clean(snap, 'after opening sample.go')
            ctx:assert_contains('.go', snap, 'filename must be visible in statusline/winbar')
        end)

        E.test('syntax highlighting active on Go file', function(ctx)
            ctx:wait(2000)
            ctx:edit(E.fixture('sample.go'), 2000)
            ctx:assert_has_colors('syntax highlighting must be active on Go file')
        end)

        E.test('rapid file switching leaves no artifacts', function(ctx)
            ctx:wait(2000)
            ctx:edit(E.fixture('sample.go'), 800)
            ctx:edit(E.fixture('sample.lua'), 800)
            ctx:edit(E.fixture('sample.tsx'), 800)
            ctx:edit(E.fixture('sample.go'), 800)
            local snap = ctx:capture()
            ctx:snapshot('startup_rapid_switch', snap)
            ctx:assert_screen_clean(snap, 'after rapid file switching')
        end)

    end)

end
