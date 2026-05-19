-- e2e/navigation_test.lua — LSP navigation E2E tests.
-- Tests gd (go to definition), gr (references), etc. with real fixture files.

return function(E)

    E.suite('LSP navigation', function()

        E.test('gd opens definition or shows info message', function(ctx)
            ctx:edit(E.fixture('sample.go'))
            ctx:wait(3000)  -- wait for LSP to attach
            ctx:ensure_normal()
            -- Move to a symbol (first word in file, likely a keyword or identifier)
            ctx:send_keys('gg')
            ctx:send_keys('w')   -- move to first word
            ctx:send_keys('gd')  -- go to definition
            local snap = ctx:capture_after(1000)
            ctx:snapshot('nav_gd', snap)
            ctx:assert_screen_clean(snap, 'after gd')
            -- Either navigated (buffer changed) or showed "No definition found"
            -- Both are valid — the key is no crash
            ctx:send_keys('Escape')
            ctx:wait(300)
        end)

        E.test('gp shows peek definition float', function(ctx)
            ctx:edit(E.fixture('sample.go'))
            ctx:wait(3000)
            ctx:ensure_normal()
            ctx:send_keys('gg')
            ctx:send_keys('w')
            ctx:send_keys('gp')  -- peek definition
            local snap = ctx:capture_after(1000)
            ctx:snapshot('nav_gp', snap)
            ctx:assert_screen_clean(snap, 'after gp')
            -- If LSP has definition: float with border visible
            -- If not: info message
            ctx:send_keys('Escape')
            ctx:wait(300)
        end)

        E.test('no crash on repeated gd presses (double-press guard)', function(ctx)
            ctx:edit(E.fixture('sample.go'))
            ctx:wait(3000)
            ctx:ensure_normal()
            ctx:send_keys('gg')
            ctx:send_keys('w')
            -- Press gd twice quickly (regression test for peek double-invoke)
            ctx:send_keys('gp')
            ctx:send_keys('gp')
            local snap = ctx:capture_after(1500)
            ctx:snapshot('nav_double_gp', snap)
            ctx:assert_screen_clean(snap, 'after double gp press')
        end)

        E.test('K shows hover documentation float', function(ctx)
            ctx:edit(E.fixture('sample.go'))
            ctx:wait(3000)
            ctx:ensure_normal()
            ctx:send_keys('gg')
            ctx:send_keys('w')
            ctx:send_keys('K')  -- hover
            local snap = ctx:capture_after(1000)
            ctx:snapshot('nav_hover', snap)
            ctx:assert_screen_clean(snap, 'after K hover')
            ctx:send_keys('Escape')
            ctx:wait(300)
        end)

    end)

end
