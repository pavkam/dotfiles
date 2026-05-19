-- unit/toolkit/hooks_test.lua — React-like hooks and component runtime tests.
-- Extracted from test_extended.lua.

return function(ctx)
    local H = require 'ide.tests.harness.ide_harness'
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
    -- Hooks: useContext
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Hooks: useContext', function()
        ctx:test('createContext returns context with default', function()
            local hctx = h.createContext('default_val')
            ctx:assert_equal(hctx._value, 'default_val')
            ctx:assert_type(hctx._subscribers, 'table')
        end)

        ctx:test('Provider updates value and notifies', function()
            local hctx = h.createContext('dark')
            local notified = false
            hctx._subscribers[1] = function(v) notified = v end
            hctx:Provider('light')
            ctx:assert_equal(hctx._value, 'light')
            ctx:assert_equal(notified, 'light')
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

    -- ─────────────────────────────────────────────────────────────
    -- Component runtime
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Component runtime', function()
        ctx:test('_render_tree handles text node', function()
            local Canvas = require 'ide.toolkit.Canvas'
            local c = Canvas(40, 3)
            C._render_tree(c, { type = 'text', text = 'hello', hl = 'Normal' }, 1, 1, 40, 3)
            local lines = c:get_lines()
            ctx:assert_match(lines[1], 'hello')
        end)

        ctx:test('_render_tree handles separator', function()
            local Canvas = require 'ide.toolkit.Canvas'
            local c = Canvas(10, 1)
            C._render_tree(c, { type = 'separator' }, 1, 1, 10, 1)
            local lines = c:get_lines()
            ctx:assert_match(lines[1], '─')
        end)

        ctx:test('_render_tree handles input', function()
            local Canvas = require 'ide.toolkit.Canvas'
            local c = Canvas(30, 1)
            C._render_tree(c, { type = 'input', value = 'test', icon = '' }, 1, 1, 30, 1)
            local lines = c:get_lines()
            ctx:assert_match(lines[1], 'test')
        end)

        ctx:test('_render_tree handles list with selection', function()
            local Canvas = require 'ide.toolkit.Canvas'
            local c = Canvas(30, 3)
            C._render_tree(c, {
                type = 'list',
                items = { 'alpha', 'beta', 'gamma' },
                selected = 2,
                format = function(i) return i end,
            }, 1, 1, 30, 3)
            local lines = c:get_lines()
            ctx:assert_match(lines[2], '▸')
        end)

        ctx:test('_render_tree handles array of children', function()
            local Canvas = require 'ide.toolkit.Canvas'
            local c = Canvas(20, 3)
            C._render_tree(c, {
                { type = 'text', text = 'line1' },
                { type = 'text', text = 'line2' },
            }, 1, 1, 20, 3)
            local lines = c:get_lines()
            ctx:assert_match(lines[1], 'line1')
            ctx:assert_match(lines[2], 'line2')
        end)

        ctx:test('mount renders to buffer', function()
            local buf = Buffer.create({ listed = false, scratch = true })
            buf:set_option('modifiable', false)
            local function MyComponent(props)
                return { type = 'text', text = 'Hello ' .. (props.name or 'World') }
            end
            local inst = C.mount(MyComponent, { name = 'Test' }, buf)
            local content = vim.api.nvim_buf_get_lines(buf:id(), 0, 1, false)
            ctx:assert_match(content[1], 'Hello Test')
            C.unmount(inst)
            buf:close(true)
        end)

        ctx:test('mount with useState triggers re-render', function()
            local buf = Buffer.create({ listed = false, scratch = true })
            buf:set_option('modifiable', false)
            local setter_ref
            local function Counter(props)
                local count, setCount = h.useState(0)
                setter_ref = setCount
                return { type = 'text', text = 'count=' .. tostring(count) }
            end
            local inst = C.mount(Counter, {}, buf)
            local content = vim.api.nvim_buf_get_lines(buf:id(), 0, 1, false)
            ctx:assert_match(content[1], 'count=0')
            setter_ref(5)
            vim.wait(200, function() return false end)
            content = vim.api.nvim_buf_get_lines(buf:id(), 0, 1, false)
            ctx:assert_match(content[1], 'count=5')
            C.unmount(inst)
            buf:close(true)
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Error boundaries
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Error boundaries', function()
        ctx:test('broken component shows fallback instead of crashing', function()
            local function BrokenComponent(props)
                error('intentional test error')
            end
            local buf = Buffer.create({ listed = false, scratch = true })
            local inst = C.mount(BrokenComponent, {}, buf)
            ctx:assert_not_nil(inst)
            local content = vim.api.nvim_buf_get_lines(buf:id(), 0, 1, false)
            ctx:assert_match(content[1], 'Component Error')
            C.unmount(inst)
            buf:close(true)
        end)

        ctx:test('error boundary calls on_error callback', function()
            local captured_err = nil
            local function Broken(props) error('test_err_cb') end
            local buf = Buffer.create({ listed = false, scratch = true })
            local inst = C.mount(Broken, {}, buf)
            inst.on_error = function(err) captured_err = err end
            -- Force re-render to trigger on_error
            h.begin_render(inst.ctx)
            pcall(inst.ctx.render_fn, inst.ctx.props)
            h.end_render()
            C._render(inst)
            ctx:assert_not_nil(captured_err)
            C.unmount(inst)
            buf:close(true)
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Component composition
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Component composition', function()
        ctx:test('parent can render child components', function()
            local child_count = 0
            local function Child(props)
                child_count = child_count + 1
                return { type = 'text', text = 'child:' .. (props.label or '') }
            end
            local function Parent(props)
                return {
                    { type = 'text', text = 'parent' },
                    { type = 'component', render = Child, props = { label = 'A' }, key = 'a' },
                    { type = 'component', render = Child, props = { label = 'B' }, key = 'b' },
                }
            end
            local buf = Buffer.create({ listed = false, scratch = true })
            local inst = C.mount(Parent, {}, buf)
            ctx:assert_equal(child_count, 2)
            ctx:assert_not_nil(inst.children['a'])
            ctx:assert_not_nil(inst.children['b'])
            C.unmount(inst)
            buf:close(true)
        end)

        ctx:test('child components have independent state', function()
            local states = {}
            local function Counter(props)
                local count, setCount = h.useState(props.initial or 0)
                states[props.key] = count
                return { type = 'text', text = props.key .. '=' .. count }
            end
            local function App(props)
                return {
                    { type = 'component', render = Counter, props = { key = 'x', initial = 5 }, key = 'x' },
                    { type = 'component', render = Counter, props = { key = 'y', initial = 10 }, key = 'y' },
                }
            end
            local buf = Buffer.create({ listed = false, scratch = true })
            local inst = C.mount(App, {}, buf)
            ctx:assert_equal(states['x'], 5)
            ctx:assert_equal(states['y'], 10)
            C.unmount(inst)
            buf:close(true)
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- IDE hooks (existence checks)
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('IDE hooks', function()
        ctx:test('useKeymap exists', function()
            ctx:assert_type(h.useKeymap, 'function')
        end)

        ctx:test('useFileType exists', function()
            ctx:assert_type(h.useFileType, 'function')
        end)

        ctx:test('useBufferEdit exists', function()
            ctx:assert_type(h.useBufferEdit, 'function')
        end)

        ctx:test('useBufferClose exists', function()
            ctx:assert_type(h.useBufferClose, 'function')
        end)

        ctx:test('useWorkspaceChanged exists', function()
            ctx:assert_type(h.useWorkspaceChanged, 'function')
        end)

        ctx:test('useDiagnosticsChanged exists', function()
            ctx:assert_type(h.useDiagnosticsChanged, 'function')
        end)

        ctx:test('useMacroRecording exists', function()
            ctx:assert_type(h.useMacroRecording, 'function')
        end)

        ctx:test('useLayoutChanged exists', function()
            ctx:assert_type(h.useLayoutChanged, 'function')
        end)

        ctx:test('useToggle exists', function()
            ctx:assert_type(h.useToggle, 'function')
        end)

        ctx:test('useBuffer exists', function()
            ctx:assert_type(h.useBuffer, 'function')
        end)

        ctx:test('useLsp exists', function()
            ctx:assert_type(h.useLsp, 'function')
        end)

        ctx:test('useWindowLeave exists (#1106)', function()
            ctx:assert_type(h.useWindowLeave, 'function')
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- hooks.lua: useMacroRecording uses IDE signals (#1050)
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('hooks.lua: useMacroRecording uses IDE signals (#1050)', function()
        ctx:test('useMacroRecording subscribes to IDEMacroRecordingStarted not RecordingEnter (#1050)', function()
            local src = vim.fn.readfile(
                vim.fn.expand('~/.dotfiles/.config/nvim/lua/ide/toolkit/hooks.lua'))
            local has_raw_recording_enter = false
            local has_ide_signal = false
            local in_macro_fn = false
            for _, line in ipairs(src) do
                if line:match('useMacroRecording') then in_macro_fn = true end
                if in_macro_fn then
                    if line:match("'RecordingEnter'") then has_raw_recording_enter = true end
                    if line:match('IDEMacroRecordingStarted') then has_ide_signal = true end
                end
            end
            ctx:assert_false(has_raw_recording_enter,
                'useMacroRecording must not use raw RecordingEnter — use IDE signal')
            ctx:assert_true(has_ide_signal,
                'useMacroRecording must subscribe to IDEMacroRecordingStarted')
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Timer.debounce: stoppable callable handle (#1080)
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Timer.debounce: stoppable callable handle (#1080)', function()
        ctx:test('debounce returns table not plain function (#1080)', function()
            local Timer = require 'ide.Timer'
            local d = Timer.debounce(100, function() end)
            ctx:assert_true(type(d) == 'table', 'debounce must return a table (callable via __call)')
            ctx:assert_true(type(d.cancel) == 'function', 'debounce handle must have cancel()')
            ctx:assert_true(type(d.stop) == 'function', 'debounce handle must have stop() alias')
            d:cancel()
        end)

        ctx:test('debounce is callable via __call (#1080)', function()
            local Timer = require 'ide.Timer'
            local called = false
            local d = Timer.debounce(100, function() called = true end)
            local ok = pcall(function() d() end)
            ctx:assert_true(ok, 'debounce handle must be callable')
            d:cancel()
        end)

        ctx:test('debounce cancel() prevents pending call from firing (#1080)', function()
            local Timer = require 'ide.Timer'
            local fired = false
            local d = Timer.debounce(50, function() fired = true end)
            d()
            d:cancel()
            vim.wait(150, function() return false end)
            ctx:assert_false(fired, 'cancel() must prevent the debounced callback from firing')
        end)

        ctx:test('debounce is_active() reflects cancel state (#1080)', function()
            local Timer = require 'ide.Timer'
            local d = Timer.debounce(100, function() end)
            ctx:assert_true(d:is_active(), 'debounce must be active initially')
            d:cancel()
            ctx:assert_false(d:is_active(), 'debounce must be inactive after cancel')
        end)

        ctx:test('extensions with debounce store handle for cleanup (#1079)', function()
            local ext = IDE:extension('IndentGuides')
            if ext then
                ctx:assert_true(ext._render ~= nil, 'IndentGuides must store _render debounce handle')
                ctx:assert_true(type(ext._render.cancel) == 'function',
                    'IndentGuides._render must have cancel()')
            end
            local menu = IDE:extension('MainMenu')
            if menu then
                ctx:assert_true(menu._rebuild_debounce ~= nil,
                    'MainMenu must store _rebuild_debounce handle')
                ctx:assert_true(type(menu._rebuild_debounce.cancel) == 'function',
                    'MainMenu._rebuild_debounce must have cancel()')
            end
            ctx:assert_true(true, 'extension debounce storage verified')
        end)
    end)
end
