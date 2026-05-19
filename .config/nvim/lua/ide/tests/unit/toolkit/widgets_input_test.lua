-- unit/toolkit/widgets_input_test.lua — Input/interactive widget tests.
-- Covers: InputField, Button, Checkbox, RadioGroup, ListBox, FuzzyScorer.
-- Split from widgets_test.lua.

return function(ctx)
    -- ─────────────────────────────────────────────────────────────
    -- InputField toolkit
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('InputField toolkit', function()
        ctx:test('create buffer', function()
            local IF = require 'ide.toolkit.InputField'
            local field = IF({ prompt = '> ' })
            local buf = field:create_buffer()
            ctx:assert_not_nil(buf)
            ctx:assert_true(buf:is_valid())
            field:destroy()
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- FuzzyScorer
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('FuzzyScorer', function()
        ctx:test('is_available returns boolean', function()
            local FS = require 'ide.FuzzyScorer'
            local scorer = FS()
            ctx:assert_type(scorer:is_available(), 'boolean')
            scorer:destroy()
        end)

        ctx:test('score returns positive for match', function()
            local FS = require 'ide.FuzzyScorer'
            local scorer = FS()
            local s = scorer:score('init.lua', 'inl')
            ctx:assert_true(s > 0)
            scorer:destroy()
        end)

        ctx:test('score returns 0 for no match', function()
            local FS = require 'ide.FuzzyScorer'
            local scorer = FS()
            if not scorer:is_available() then scorer:destroy(); return end
            local s = scorer:score('init.lua', 'xyz')
            ctx:assert_equal(s, 0)
            scorer:destroy()
        end)

        ctx:test('positions returns match indices', function()
            local FS = require 'ide.FuzzyScorer'
            local scorer = FS()
            if not scorer:is_available() then scorer:destroy(); return end
            local pos = scorer:positions('init.lua', 'inl')
            ctx:assert_not_nil(pos)
            ctx:assert_true(#pos > 0)
            scorer:destroy()
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Checkbox: basic
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Checkbox: basic', function()
        ctx:test('creates with defaults', function()
            local CB = require 'ide.toolkit.Checkbox'
            local cb = CB({ label = '&Test' })
            ctx:assert_false(cb:checked())
            ctx:assert_equal(cb:label(), '&Test')
        end)

        ctx:test('toggle changes state', function()
            local CB = require 'ide.toolkit.Checkbox'
            local cb = CB({ label = 'Test', checked = false })
            cb:on_activate()
            ctx:assert_true(cb:checked())
            cb:on_activate()
            ctx:assert_false(cb:checked())
        end)

        ctx:test('on_change callback fires', function()
            local CB = require 'ide.toolkit.Checkbox'
            local received = nil
            local cb = CB({ label = 'Test', on_change = function(v) received = v end })
            cb:on_activate()
            ctx:assert_true(received)
        end)

        ctx:test('render shows box', function()
            local CB = require 'ide.toolkit.Checkbox'
            local cb = CB({ label = 'Test', checked = true })
            local text, hls = cb:render()
            ctx:assert_match(text, '%[x%]')
            ctx:assert_gt(#hls, 0)
        end)

        ctx:test('render unchecked', function()
            local CB = require 'ide.toolkit.Checkbox'
            local cb = CB({ label = 'Test', checked = false })
            local text = cb:render()
            ctx:assert_match(text, '%[ %]')
        end)

        ctx:test('focusable', function()
            local CB = require 'ide.toolkit.Checkbox'
            local cb = CB({ label = 'Test' })
            ctx:assert_true(cb:focusable())
        end)

        ctx:test('tostring', function()
            local CB = require 'ide.toolkit.Checkbox'
            local cb = CB({ label = 'Test', checked = true })
            ctx:assert_match(tostring(cb), 'Checkbox')
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- RadioGroup: basic
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('RadioGroup: basic', function()
        ctx:test('creates with options', function()
            local RG = require 'ide.toolkit.RadioGroup'
            local rg = RG({ options = {
                { label = '&Dark', value = 'dark' },
                { label = '&Light', value = 'light' },
            }})
            ctx:assert_equal(rg:selected(), 1)
            ctx:assert_equal(rg:selected_value(), 'dark')
        end)

        ctx:test('set_selected changes selection', function()
            local RG = require 'ide.toolkit.RadioGroup'
            local rg = RG({ options = {
                { label = 'A', value = 1 },
                { label = 'B', value = 2 },
            }})
            rg:set_selected(2)
            ctx:assert_equal(rg:selected(), 2)
            ctx:assert_equal(rg:selected_value(), 2)
        end)

        ctx:test('navigate wraps around', function()
            local RG = require 'ide.toolkit.RadioGroup'
            local rg = RG({ options = {
                { label = 'A', value = 1 },
                { label = 'B', value = 2 },
            }})
            rg:navigate(1)
            ctx:assert_equal(rg:selected(), 2)
            rg:navigate(1)
            ctx:assert_equal(rg:selected(), 1)
        end)

        ctx:test('render shows bullets', function()
            local RG = require 'ide.toolkit.RadioGroup'
            local rg = RG({ options = {
                { label = 'A', value = 1 },
                { label = 'B', value = 2 },
            }, layout = 'horizontal' })
            local text = rg:render()
            ctx:assert_match(text, 'A')
            ctx:assert_match(text, 'B')
        end)

        ctx:test('focusable', function()
            local RG = require 'ide.toolkit.RadioGroup'
            local rg = RG({ options = {} })
            ctx:assert_true(rg:focusable())
        end)

        ctx:test('tostring', function()
            local RG = require 'ide.toolkit.RadioGroup'
            local rg = RG({ options = { { label = 'X', value = 1 } } })
            ctx:assert_match(tostring(rg), 'RadioGroup')
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- Button: basic
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('Button: basic', function()
        ctx:test('creates with label', function()
            local B = require 'ide.toolkit.Button'
            local btn = B({ label = '&OK' })
            ctx:assert_equal(btn:label(), '&OK')
        end)

        ctx:test('activate calls action', function()
            local B = require 'ide.toolkit.Button'
            local called = false
            local btn = B({ label = 'OK', action = function() called = true end })
            btn:on_activate()
            ctx:assert_true(called)
        end)

        ctx:test('render shows brackets', function()
            local B = require 'ide.toolkit.Button'
            local btn = B({ label = 'OK' })
            local text = btn:render()
            ctx:assert_match(text, '%[ OK %]')
        end)

        ctx:test('focusable', function()
            local B = require 'ide.toolkit.Button'
            local btn = B({ label = 'OK' })
            ctx:assert_true(btn:focusable())
        end)

        ctx:test('tostring', function()
            local B = require 'ide.toolkit.Button'
            local btn = B({ label = 'OK' })
            ctx:assert_match(tostring(btn), 'Button')
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- ListBox: basic
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('ListBox: basic', function()
        ctx:test('creates with items', function()
            local LB = require 'ide.toolkit.ListBox'
            local lb = LB({ items = {
                { text = 'Item 1' },
                { text = 'Item 2' },
            }})
            ctx:assert_equal(lb:count(), 2)
            ctx:assert_equal(lb:selected(), 1)
        end)

        ctx:test('move navigates', function()
            local LB = require 'ide.toolkit.ListBox'
            local lb = LB({ items = {
                { text = 'A' },
                { text = 'B' },
                { text = 'C' },
            }})
            lb:move(1)
            ctx:assert_equal(lb:selected(), 2)
            lb:move(1)
            ctx:assert_equal(lb:selected(), 3)
        end)

        ctx:test('move wraps', function()
            local LB = require 'ide.toolkit.ListBox'
            local lb = LB({ items = {
                { text = 'A' },
                { text = 'B' },
            }})
            lb:move(-1)
            ctx:assert_equal(lb:selected(), 2)
        end)

        ctx:test('set_items resets', function()
            local LB = require 'ide.toolkit.ListBox'
            local lb = LB({ items = { { text = 'A' } } })
            lb:set_items({ { text = 'X' }, { text = 'Y' } })
            ctx:assert_equal(lb:count(), 2)
            ctx:assert_equal(lb:selected(), 1)
        end)

        ctx:test('render empty', function()
            local LB = require 'ide.toolkit.ListBox'
            local lb = LB({ items = {} })
            local text = lb:render()
            ctx:assert_match(text, 'empty')
        end)

        ctx:test('render items', function()
            local LB = require 'ide.toolkit.ListBox'
            local lb = LB({ items = { { text = 'Hello' } } })
            local text = lb:render()
            ctx:assert_match(text, 'Hello')
        end)

        ctx:test('focusable', function()
            local LB = require 'ide.toolkit.ListBox'
            local lb = LB({ items = {} })
            ctx:assert_true(lb:focusable())
        end)

        ctx:test('tostring', function()
            local LB = require 'ide.toolkit.ListBox'
            local lb = LB({ items = { { text = 'A' } } })
            ctx:assert_match(tostring(lb), 'ListBox')
        end)
    end)
end
