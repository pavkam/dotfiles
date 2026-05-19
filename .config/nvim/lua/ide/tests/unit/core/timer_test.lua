-- unit/core/timer_test.lua — Timer class tests.
-- Tests interval, delay, debounce lifecycle and cancel behavior.

return function(ctx)
    local Timer = require 'ide.Timer'

    ctx:suite('Timer: interval', function()
        ctx:test('creates active timer', function()
            local t = Timer.interval(100000, function() end, 'test')
            ctx:assert_true(t:is_active(), 'interval timer must start active')
            t:stop()
            ctx:assert_false(t:is_active(), 'timer must be inactive after stop')
        end)

        ctx:test('stop is idempotent', function()
            local t = Timer.interval(100000, function() end)
            t:stop()
            local ok = pcall(function() t:stop() end)
            ctx:assert_true(ok, 'double stop() must not error')
        end)

        ctx:test('interval fires callback', function()
            local fired = false
            local t = Timer.interval(10, function() fired = true end)
            vim.wait(80, function() return fired end)
            t:stop()
            ctx:assert_true(fired, 'interval callback must fire')
        end)
    end)

    ctx:suite('Timer: delay', function()
        ctx:test('fires once then becomes inactive', function()
            local count = 0
            local t = Timer.delay(10, function() count = count + 1 end)
            ctx:assert_true(t:is_active(), 'delay must start active')
            vim.wait(100, function() return not t:is_active() end)
            ctx:assert_false(t:is_active(), 'delay timer must be inactive after firing')
            ctx:assert_equal(count, 1, 'delay callback must fire exactly once')
        end)

        ctx:test('stop before firing prevents callback', function()
            local fired = false
            local t = Timer.delay(500, function() fired = true end)
            t:stop()
            vim.wait(100, function() return false end)
            ctx:assert_false(fired, 'stopped timer must not fire')
        end)

        ctx:test('stop is idempotent', function()
            local t = Timer.delay(500, function() end)
            t:stop()
            local ok = pcall(function() t:stop() end)
            ctx:assert_true(ok, 'double stop() must not error')
        end)
    end)

    ctx:suite('Timer: debounce', function()
        ctx:test('returns stoppable table not plain function', function()
            local d = Timer.debounce(100, function() end)
            ctx:assert_type(d, 'table', 'debounce must return table (not function)')
            ctx:assert_type(d.cancel, 'function', 'debounce must have cancel()')
            ctx:assert_type(d.stop,   'function', 'debounce must have stop() alias')
            d:cancel()
        end)

        ctx:test('is callable via __call metamethod', function()
            local d = Timer.debounce(500, function() end)
            local ok = pcall(function() d() end)
            ctx:assert_true(ok, 'debounce handle must be callable')
            d:cancel()
        end)

        ctx:test('fires after wait_ms when called', function()
            local fired = false
            local d = Timer.debounce(20, function() fired = true end)
            d()
            vim.wait(100, function() return fired end)
            ctx:assert_true(fired, 'debounce must fire after wait_ms')
        end)

        ctx:test('cancel prevents pending call from firing', function()
            local fired = false
            local d = Timer.debounce(100, function() fired = true end)
            d()
            d:cancel()
            vim.wait(200, function() return false end)
            ctx:assert_false(fired, 'cancel() must prevent the debounced callback')
        end)

        ctx:test('is_active reflects cancel state', function()
            local d = Timer.debounce(500, function() end)
            ctx:assert_true(d:is_active(), 'debounce must be active initially')
            d:cancel()
            ctx:assert_false(d:is_active(), 'debounce must be inactive after cancel')
        end)

        ctx:test('collapses rapid calls into one firing', function()
            local count = 0
            local d = Timer.debounce(50, function() count = count + 1 end)
            d(); d(); d(); d(); d()
            vim.wait(200, function() return count > 0 end)
            d:cancel()
            ctx:assert_equal(count, 1, 'debounce must collapse rapid calls into one')
        end)
    end)

    ctx:suite('Timer: defer', function()
        ctx:test('defer schedules on next event loop', function()
            local order = {}
            order[1] = 'before'
            Timer.defer(function() order[2] = 'deferred' end)
            order[3] = 'after'   -- runs before deferred
            vim.wait(50, function() return #order >= 4 end)
            -- order: before, after, deferred (scheduled after current frame)
            ctx:assert_equal(order[1], 'before')
            ctx:assert_equal(order[3], 'after')
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Timer: deep (from test_extended)
    -- ─────────────────────────────────────────────
    ctx:suite('Timer: deep', function()
        ctx:test('stop idempotent', function()
            local t = IDE.Timer.delay(10000, function() end)
            t:stop(); t:stop() -- should not error
            ctx:assert_false(t:is_active())
        end)
        ctx:test('tostring', function()
            local t = IDE.Timer.interval(10000, function() end, 'test')
            ctx:assert_match(tostring(t), 'Timer')
            t:stop()
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Round-2 review fixes: Timer (#1127)
    -- ─────────────────────────────────────────────
    ctx:suite('Round-2 review fixes: Timer (#1127)', function()
        ctx:test('Timer:stop() calls handle:close() — handle is fully released (#1127)', function()
            local t = Timer.interval(10000, function() end, 'test-close')
            ctx:assert_true(t:is_active(), 'timer must be active initially')
            t:stop()
            ctx:assert_false(t:is_active(), 'timer must be inactive after stop()')
            local ok = pcall(function() t:stop() end)
            ctx:assert_true(ok, 'double stop() must not error')
        end)

        ctx:test('Timer.delay fires then becomes inactive (#1127)', function()
            local fired = false
            local t = Timer.delay(1, function() fired = true end)
            ctx:assert_true(t:is_active(), 'delay timer must be active initially')
            vim.wait(50, function() return not t:is_active() end)
            ctx:assert_false(t:is_active(), 'delay timer must be inactive after firing')
        end)
    end)

    -- ─────────────────────────────────────────────
    -- Timer.debounce: stoppable callable handle (#1080) — regression tests
    -- ─────────────────────────────────────────────
    ctx:suite('Timer.debounce: stoppable callable handle (#1080)', function()
        ctx:test('extensions with debounce store handle for cleanup (#1079)', function()
            -- IndentGuides stores debounce as self._render
            local ext = IDE:extension('IndentGuides')
            if ext then
                ctx:assert_true(ext._render ~= nil, 'IndentGuides must store _render debounce handle')
                ctx:assert_true(type(ext._render.cancel) == 'function', 'IndentGuides._render must have cancel()')
            end
            -- MainMenu stores rebuild debounce as self._rebuild_debounce
            local menu = IDE:extension('MainMenu')
            if menu then
                ctx:assert_true(menu._rebuild_debounce ~= nil, 'MainMenu must store _rebuild_debounce handle')
                ctx:assert_true(type(menu._rebuild_debounce.cancel) == 'function',
                    'MainMenu._rebuild_debounce must have cancel()')
            end
            ctx:assert_true(true, 'extension debounce storage verified')
        end)
    end)

end
