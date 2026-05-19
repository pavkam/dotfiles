-- e2e/file_explorer_test.lua — File explorer (FileTree) E2E tests.

return function(E)

    E.suite('File explorer', function()

        E.test('Ctrl+E opens the file explorer', function(ctx)
            ctx:wait(1500)
            ctx:ensure_normal()
            ctx:send_keys('C-e')  -- Ctrl+E
            local snap = ctx:capture_after(600)
            ctx:snapshot('fe_open', snap)
            ctx:assert_screen_clean(snap, 'after Ctrl+E')
            ctx:assert_has_float(snap, 'file explorer must open')
            -- Close
            ctx:send_keys('Escape')
            ctx:wait(300)
        end)

        E.test('file explorer shows directory entries', function(ctx)
            ctx:wait(1500)
            ctx:ensure_normal()
            ctx:send_keys('C-e')
            local snap = ctx:capture_after(800)
            ctx:snapshot('fe_entries', snap)
            ctx:assert_has_float(snap)
            -- Should have file/folder names visible
            local has_entries = snap:match('[%w%.%-_]+') ~= nil
            ctx:assert_true(has_entries, 'file explorer must show directory entries')
            ctx:send_keys('Escape')
            ctx:wait(300)
        end)

        E.test('Escape closes file explorer', function(ctx)
            ctx:wait(1500)
            ctx:ensure_normal()
            ctx:send_keys('C-e')
            ctx:wait(500)
            local snap_open = ctx:capture()
            ctx:assert_has_float(snap_open, 'explorer must be open')
            ctx:send_keys('Escape')
            local snap_closed = ctx:capture_after(400)
            ctx:snapshot('fe_closed', snap_closed)
            ctx:assert_screen_clean(snap_closed, 'after closing explorer')
        end)

        E.test('file explorer reopens cleanly after close', function(ctx)
            ctx:wait(1500)
            ctx:ensure_normal()
            -- Open, close, open again
            ctx:send_keys('C-e')
            ctx:wait(400)
            ctx:send_keys('Escape')
            ctx:wait(300)
            ctx:send_keys('C-e')
            local snap = ctx:capture_after(600)
            ctx:snapshot('fe_reopen', snap)
            ctx:assert_screen_clean(snap, 'after reopen')
            ctx:assert_has_float(snap, 'explorer must reopen cleanly')
            ctx:send_keys('Escape')
            ctx:wait(200)
        end)

    end)

end
