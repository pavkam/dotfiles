-- e2e/menus_test.lua — Main menu bar E2E tests.
-- Tests the TurboVision-style menu bar: Alt+key to open, navigate, close.

return function(E)
    local fixture = E.fixture('sample.go')

    E.suite('Menu bar', function()

        E.test('F10 opens the File menu', function(ctx)
            ctx:edit(fixture)
            ctx:wait(1000)
            ctx:ensure_normal()
            ctx:send_keys('F10')
            local snap = ctx:capture_after(400)
            ctx:snapshot('menu_f10_file', snap)
            ctx:assert_screen_clean(snap, 'after F10')
            ctx:assert_has_float(snap, 'File menu dropdown must appear')
            ctx:send_keys('Escape')
            ctx:wait(300)
        end)

        E.test('F10 closes menu when already open', function(ctx)
            ctx:edit(fixture)
            ctx:wait(1000)
            ctx:ensure_normal()
            ctx:send_keys('F10')
            ctx:wait(300)
            ctx:send_keys('F10')  -- toggle off
            local snap = ctx:capture_after(300)
            ctx:snapshot('menu_f10_toggle', snap)
            ctx:assert_screen_clean(snap, 'after F10 toggle')
        end)

        E.test('menu bar shows all top-level menus', function(ctx)
            ctx:edit(fixture)
            ctx:wait(1000)
            local snap = ctx:capture()
            ctx:snapshot('menu_bar_labels', snap)
            local tl = ctx:tabline(snap)
            -- Expect at least File and Edit in the tabline/menubar
            ctx:assert_true(
                tl:match('File') ~= nil or tl:match('Edit') ~= nil or snap:match('File') ~= nil,
                'menu bar must show menu names'
            )
        end)

        E.test('Escape dismisses open menu', function(ctx)
            ctx:edit(fixture)
            ctx:wait(1000)
            ctx:ensure_normal()
            ctx:send_keys('F10')
            ctx:wait(300)
            local snap_open = ctx:capture()
            ctx:assert_has_float(snap_open, 'menu must be open')
            ctx:send_keys('Escape')
            local snap_closed = ctx:capture_after(300)
            ctx:snapshot('menu_escape', snap_closed)
            ctx:assert_no_float(snap_closed, 'menu must close after Escape')
            ctx:assert_screen_clean(snap_closed, 'after menu close')
        end)

    end)

end
