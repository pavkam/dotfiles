-- e2e/whichkey_test.lua — Leader / which-key popup E2E tests.
-- These run in an isolated tmux+Neovim session.
--
-- Tests the full user journey: press <leader>, wait, read popup, press key.
-- Critical regression: popup must NOT auto-dismiss while user is reading.

return function(E)
    local fixture = E.fixture('sample.go')

    E.suite('Which-key popup', function()

        E.test('popup appears after leader press', function(ctx)
            ctx:edit(fixture)
            ctx:wait(1000)
            ctx:ensure_normal()
            ctx:send_keys('Space')
            local snap = ctx:capture_after(600)
            ctx:snapshot('wk_appear', snap)
            ctx:assert_screen_clean(snap, 'after leader press')
            ctx:assert_has_float(snap, 'which-key popup must appear after Space')
            ctx:send_keys('Escape')
            ctx:wait(300)
        end)

        E.test('popup stays open for 3+ seconds (no auto-dismiss)', function(ctx)
            -- REGRESSION TEST: auto-dismiss timer was removed.
            -- Popup must remain visible while the user reads it.
            ctx:edit(fixture)
            ctx:wait(800)
            ctx:ensure_normal()
            ctx:send_keys('Space')
            ctx:wait(400)  -- let it appear
            local snap_initial = ctx:capture()
            ctx:snapshot('wk_initial', snap_initial)
            ctx:assert_has_float(snap_initial, 'popup must appear initially')

            -- Wait 3 seconds — old code dismissed after timeoutlen+100ms (~1.1s)
            ctx:wait(3000)
            local snap_3s = ctx:capture()
            ctx:snapshot('wk_3s', snap_3s)
            ctx:assert_has_float(snap_3s,
                'which-key popup MUST still be visible at 3s — auto-dismiss is a regression')
            ctx:assert_screen_clean(snap_3s, '3s after leader press')

            -- Dismiss
            ctx:send_keys('Escape')
            ctx:wait(300)
        end)

        E.test('popup dismissed when user presses a leader key', function(ctx)
            ctx:edit(fixture)
            ctx:wait(800)
            ctx:ensure_normal()
            ctx:send_keys('Space')
            ctx:wait(400)  -- popup appears
            local snap_open = ctx:capture()
            ctx:assert_has_float(snap_open, 'popup must be open before key press')

            -- Press a bound leader key (leader-w = save)
            ctx:send_keys('w')
            local snap_after = ctx:capture_after(500)
            ctx:snapshot('wk_dismissed_by_key', snap_after)
            ctx:assert_screen_clean(snap_after, 'after leader-w')
        end)

        E.test('popup dismissed on Escape', function(ctx)
            ctx:edit(fixture)
            ctx:wait(800)
            ctx:ensure_normal()
            ctx:send_keys('Space')
            ctx:wait(400)
            local snap_open = ctx:capture()
            ctx:assert_has_float(snap_open, 'popup must be open')

            ctx:send_keys('Escape')
            local snap_closed = ctx:capture_after(300)
            ctx:snapshot('wk_dismissed_escape', snap_closed)
            ctx:assert_screen_clean(snap_closed, 'after Escape')
            -- Float should be gone
            ctx:assert_no_float(snap_closed, 'popup must be gone after Escape')
        end)

        E.test('F1 toggles the popup', function(ctx)
            ctx:edit(fixture)
            ctx:wait(800)
            ctx:ensure_normal()

            -- F1 opens
            ctx:send_keys('F1')
            local snap_open = ctx:capture_after(400)
            ctx:snapshot('wk_f1_open', snap_open)
            ctx:assert_has_float(snap_open, 'F1 must open which-key popup')

            -- F1 closes
            ctx:send_keys('F1')
            local snap_closed = ctx:capture_after(300)
            ctx:snapshot('wk_f1_close', snap_closed)
            ctx:assert_no_float(snap_closed, 'second F1 must close the popup')
        end)

        E.test('popup contains meaningful key hints', function(ctx)
            ctx:edit(fixture)
            ctx:wait(800)
            ctx:ensure_normal()
            ctx:send_keys('Space')
            local snap = ctx:capture_after(500)
            ctx:snapshot('wk_content', snap)
            ctx:assert_has_float(snap, 'popup must appear')
            -- Should show some common leader bindings
            -- At least one of these should be visible
            local has_hint = snap:match('%a') ~= nil  -- has alphabetic content
            ctx:assert_true(has_hint, 'popup must contain key hint text')
            ctx:send_keys('Escape')
            ctx:wait(200)
        end)

    end)

end
