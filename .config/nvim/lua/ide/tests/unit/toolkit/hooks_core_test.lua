-- unit/toolkit/hooks_core_test.lua — Core React-like hooks tests.
-- Covers: useState, useMemo, useCallback, useRef, useEffect, useLayoutEffect,
-- useReducer, _deps_equal, batch().
-- Split from hooks_test.lua.

return function(ctx)
    local h = require 'ide.toolkit.hooks'
    local C = require 'ide.toolkit.component'
    local Buffer = require 'ide.Buffer'

    -- ─────────────────────────────────────────────────────────────
    -- Hooks: useState
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Hooks: useState', function()
        ctx:test('returns initial value', function()
            local hctx = h.create_context(function() end, {})
            h.begin_render(hctx)
            local val, _ = h.useState(42)
            h.end_render()
            ctx:assert_equal(val, 42)
        end)

        ctx:test('setter updates value on next render', function()
            local hctx = h.create_context(function() end, {})
            local setter
            h.begin_render(hctx)
            _, setter = h.useState(0)
            h.end_render()

            setter(10)

            h.begin_render(hctx)
            local val, _ = h.useState(0)
            h.end_render()
            ctx:assert_equal(val, 10)
        end)

        ctx:test('setter with function updater', function()
            local hctx = h.create_context(function() end, {})
            local setter
            h.begin_render(hctx)
            _, setter = h.useState(5)
            h.end_render()

            setter(function(prev) return prev + 1 end)

            h.begin_render(hctx)
            local val, _ = h.useState(5)
            h.end_render()
            ctx:assert_equal(val, 6)
        end)

        ctx:test('marks context dirty on change', function()
            local dirty_called = false
            local hctx = h.create_context(function() end, {}, function() dirty_called = true end)
            h.begin_render(hctx)
            local _, setter = h.useState(0)
            h.end_render()
            hctx.dirty = false
            setter(1)
            ctx:assert_true(hctx.dirty)
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Hooks: useMemo
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Hooks: useMemo', function()
        ctx:test('computes value', function()
            local hctx = h.create_context(function() end, {})
            h.begin_render(hctx)
            local val = h.useMemo(function() return 2 + 2 end, {})
            h.end_render()
            ctx:assert_equal(val, 4)
        end)

        ctx:test('caches when deps unchanged', function()
            local hctx = h.create_context(function() end, {})
            local call_count = 0
            local compute = function() call_count = call_count + 1; return call_count end

            h.begin_render(hctx)
            h.useState(0) -- need a state hook first
            local v1 = h.useMemo(compute, { 'a' })
            h.end_render()

            h.begin_render(hctx)
            h.useState(0)
            local v2 = h.useMemo(compute, { 'a' })
            h.end_render()

            ctx:assert_equal(v1, v2)
            ctx:assert_equal(call_count, 1)
        end)

        ctx:test('recomputes when deps change', function()
            local hctx = h.create_context(function() end, {})
            local call_count = 0

            h.begin_render(hctx)
            h.useMemo(function() call_count = call_count + 1 end, { 'a' })
            h.end_render()

            -- Change deps
            hctx.hooks[1].deps = { 'b' }

            h.begin_render(hctx)
            h.useMemo(function() call_count = call_count + 1 end, { 'c' })
            h.end_render()

            ctx:assert_equal(call_count, 2)
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Hooks: useRef
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Hooks: useRef', function()
        ctx:test('returns ref object', function()
            local hctx = h.create_context(function() end, {})
            h.begin_render(hctx)
            local ref = h.useRef(nil)
            h.end_render()
            ctx:assert_type(ref, 'table')
            ctx:assert_true(ref.current == nil)
        end)

        ctx:test('persists across renders', function()
            local hctx = h.create_context(function() end, {})
            h.begin_render(hctx)
            local ref = h.useRef(0)
            h.end_render()
            ref.current = 42

            h.begin_render(hctx)
            local ref2 = h.useRef(0)
            h.end_render()
            ctx:assert_equal(ref2.current, 42)
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Hooks: useEffect
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Hooks: useEffect', function()
        ctx:test('runs effect after render', function()
            local ran = false
            local hctx = h.create_context(function() end, {})
            h.begin_render(hctx)
            h.useEffect(function() ran = true end, {})
            h.end_render()
            h.run_effects(hctx)
            ctx:assert_true(ran)
        end)

        ctx:test('cleanup runs before next effect', function()
            local log = {}
            local hctx = h.create_context(function() end, {})
            h.begin_render(hctx)
            h.useEffect(function()
                log[#log + 1] = 'effect1'
                return function() log[#log + 1] = 'cleanup1' end
            end, {})
            h.end_render()
            h.run_effects(hctx)

            -- Force re-run by changing deps
            for _, effect in ipairs(hctx.effects) do effect.pending = true end
            h.run_effects(hctx)
            ctx:assert_true(vim.tbl_contains(log, 'cleanup1'))
        end)

        ctx:test('cleanup runs on unmount', function()
            local cleaned = false
            local hctx = h.create_context(function() end, {})
            h.begin_render(hctx)
            h.useEffect(function()
                return function() cleaned = true end
            end, {})
            h.end_render()
            h.run_effects(hctx)
            h.cleanup(hctx)
            ctx:assert_true(cleaned)
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Hooks: deps_equal
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Hooks: deps_equal', function()
        ctx:test('equal arrays', function()
            ctx:assert_true(h._deps_equal({ 1, 'a' }, { 1, 'a' }))
        end)

        ctx:test('unequal arrays', function()
            ctx:assert_false(h._deps_equal({ 1 }, { 2 }))
        end)

        ctx:test('different lengths', function()
            ctx:assert_false(h._deps_equal({ 1 }, { 1, 2 }))
        end)

        ctx:test('nil deps', function()
            ctx:assert_false(h._deps_equal(nil, {}))
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Hooks: useReducer
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Hooks: useReducer', function()
        ctx:test('initializes with initial state', function()
            local last_state
            local function reducer(state, action) return state + action end
            local function Comp(props)
                local state, dispatch = h.useReducer(reducer, 10)
                last_state = state
                props._dispatch = dispatch
                return { type = 'text', text = 'state=' .. state }
            end
            local buf = Buffer.create({ listed = false, scratch = true })
            local inst = C.mount(Comp, {}, buf)
            ctx:assert_equal(last_state, 10)
            C.unmount(inst)
            buf:close(true)
        end)

        ctx:test('dispatch updates state', function()
            local dispatch_ref
            local last_state
            local function reducer(state, action)
                if action == 'inc' then return state + 1
                elseif action == 'dec' then return state - 1
                else return state end
            end
            local function Comp(props)
                local state, dispatch = h.useReducer(reducer, 0)
                last_state = state
                dispatch_ref = dispatch
                return { type = 'text', text = 'v=' .. state }
            end
            local buf = Buffer.create({ listed = false, scratch = true })
            local inst = C.mount(Comp, {}, buf)
            ctx:assert_equal(last_state, 0)
            dispatch_ref('inc')
            vim.wait(200, function() return false end)
            ctx:assert_equal(last_state, 1)
            C.unmount(inst)
            buf:close(true)
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Hooks: useLayoutEffect
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Hooks: useLayoutEffect', function()
        ctx:test('runs synchronously during render', function()
            local ran = false
            local function Comp(props)
                h.useLayoutEffect(function()
                    ran = true
                end, {})
                return { type = 'text', text = 'layout' }
            end
            local buf = Buffer.create({ listed = false, scratch = true })
            local inst = C.mount(Comp, {}, buf)
            ctx:assert_equal(ran, true)
            C.unmount(inst)
            buf:close(true)
        end)

        ctx:test('cleanup runs on unmount', function()
            local cleaned = false
            local function Comp(props)
                h.useLayoutEffect(function()
                    return function() cleaned = true end
                end, {})
                return { type = 'text', text = 'x' }
            end
            local buf = Buffer.create({ listed = false, scratch = true })
            local inst = C.mount(Comp, {}, buf)
            ctx:assert_equal(cleaned, false)
            C.unmount(inst)
            ctx:assert_equal(cleaned, true)
            buf:close(true)
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Hooks: batch
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Hooks: batch', function()
        ctx:test('groups multiple setState into single re-render', function()
            local render_count = 0
            local set_a, set_b
            local function Comp(props)
                render_count = render_count + 1
                local a, sa = h.useState(0)
                local b, sb = h.useState(0)
                set_a = sa
                set_b = sb
                return { type = 'text', text = a .. ',' .. b }
            end
            local buf = Buffer.create({ listed = false, scratch = true })
            local inst = C.mount(Comp, {}, buf)
            ctx:assert_equal(render_count, 1)
            h.batch(function()
                set_a(10)
                set_b(20)
            end)
            -- Only one re-render should be scheduled (not two)
            ctx:assert_equal(render_count, 1)
            C.unmount(inst)
            buf:close(true)
        end)
    end)
end
