-- Test Runner Extension: runs the IDE test suite.
-- Supports the new structured tests/ directory (unit, integration, e2e categories)
-- and falls back to legacy test.lua / test_extended.lua during migration.
--
-- Commands:
--   :IDETest           → unit + integration (new runner, fast)
--   :IDETest unit      → unit tests only
--   :IDETest integration → integration tests only
--   :IDETest e2e       → E2E tests (requires tmux, starts isolated session)
--   :IDETest all       → unit + integration + e2e
--   :IDETest legacy    → old monolithic runner (test.lua + test_extended.lua)

local Extension = require 'ide.Extension'

local TestRunner = Class('TestRunner', Extension)

function TestRunner:init()
    Extension.init(self, 'TestRunner')
end

-- ── New structured runner ─────────────────────────────────────────

local function tests_dir()
    return IDE.fs:join(IDE.fs:config_dir(), 'lua', 'ide', 'tests')
end

local function has_new_tests()
    local dir = tests_dir()
    -- Check if any *_test.lua files exist under tests/
    local files = vim.fn.glob(dir .. '/**/*_test.lua', false, true)
    return #files > 0
end

--- Run new structured tests by category.
---@param category string  'unit'|'integration'|'e2e'|'all'
---@return { passed:integer, failed:integer, total:integer, failures:table[] }
local function run_new(category)
    -- Clear all cached test modules so we get fresh code
    for k in pairs(package.loaded) do
        if k:match('^ide%.tests%.') then
            package.loaded[k] = nil
        end
    end

    local run = require 'ide.tests.run'
    return run.run(category, { quiet = false })
end

-- ── Legacy runner ─────────────────────────────────────────────────

local function clear_legacy_modules()
    package.loaded['ide.test']          = nil
    package.loaded['ide.test_extended'] = nil
    package.loaded['ide.test_visual']   = nil
end

local function load_fresh_legacy(mod_name)
    package.loaded[mod_name] = nil
    local path = IDE.fs:join(IDE.fs:config_dir(), 'lua', mod_name:gsub('%.', '/') .. '.lua')
    local src, err = IDE.fs:read(path)  -- IDE.fs:read replaces raw io.open (#1166)
    if not src then return nil end
    local chunk, err = load(src, '@' .. path)
    if not chunk then
        IDE.ui:error('Legacy test load failed: ' .. path .. ': ' .. (err or '?'))
        return nil
    end
    local result = chunk()
    package.loaded[mod_name] = result
    return result
end

local function run_legacy()
    clear_legacy_modules()

    IDE.ui:info('Running base tests...', { title = 'IDETest' })
    IDE.ui:redraw()
    local base_mod = load_fresh_legacy('ide.test')
    local base = base_mod and base_mod.run() or { passed = 0, failed = 1, total = 1, failures = {{ name = 'load', error = 'test.lua not found' }} }

    IDE.ui:info(string.format('Base: %d/%d. Running extended tests...', base.passed, base.total), { title = 'IDETest' })
    IDE.ui:redraw()
    local ext_mod = load_fresh_legacy('ide.test_extended')
    local ext = ext_mod and ext_mod.run() or { passed = 0, failed = 1, total = 1, failures = {{ name = 'load', error = 'test_extended.lua not found' }} }

    return {
        passed   = base.passed + ext.passed,
        failed   = base.failed + ext.failed,
        total    = (base.passed + ext.passed) + (base.failed + ext.failed),
        failures = vim.list_extend(base.failures or {}, ext.failures or {}),
    }
end

-- ── Failure picker ────────────────────────────────────────────────

local function show_failure_picker(failures)
    if #failures == 0 then return end
    local Timer = require 'ide.Timer'
    Timer.defer(function()  -- Timer abstraction replaces raw vim.schedule (#1164)
        local SelectPicker = require 'ide.toolkit.SelectPicker'
        local Buffer       = require 'ide.Buffer'
        local Window       = require 'ide.Window'
        local Position     = require 'ide.Position'
        local items = {}
        for _, fail in ipairs(failures) do
            local short_err = (fail.error or ''):match('[^:]+:%d+: (.+)') or (fail.error or ''):sub(1, 60)
            items[#items + 1] = {
                text  = fail.name,
                icon  = ' ',
                hint  = short_err:sub(1, 40),
                value = fail,
            }
        end
        SelectPicker({
            title  = string.format('  %d Test Failures', #items),
            items  = items,
            width  = 0.7,
            height = math.min(#items + 3, 20),
            on_select = function(item)
                if item.value.file and item.value.line then
                    Buffer.open(item.value.file)
                    local win = Window.current()
                    if win then
                        win:set_cursor(Position(item.value.line, 1))
                        win:center_cursor()
                    end
                end
            end,
        }):show()
    end)
end

-- ── Extension registration ────────────────────────────────────────

function TestRunner:on_register(ctx)

    ctx:command('IDETest', function(opts)
        local args = opts.fargs or {}
        local category = args[1]  -- nil | 'unit' | 'integration' | 'e2e' | 'all' | 'legacy'

        local results

        if category == 'legacy' or (not category and not has_new_tests()) then
            -- Use old monolithic runner
            IDE.ui:info('Running legacy test suite...', { title = 'IDETest' })
            IDE.ui:redraw()
            results = run_legacy()
        else
            -- Use new structured runner
            local cat = category or 'default'
            IDE.ui:info(string.format('Running %s tests...', cat), { title = 'IDETest' })
            IDE.ui:redraw()
            local ok, r = pcall(run_new, cat)
            if not ok then
                IDE.ui:error('Test runner error: ' .. tostring(r))
                return
            end
            results = r
        end

        local summary = string.format('%d/%d passed, %d failed',
            results.passed, results.total, results.failed)

        -- Write summary
        IDE.fs:write('/tmp/ide_all_tests.txt', summary .. '\n')  -- IDE.fs:write replaces io.open (#1166)

        if results.failed > 0 then
            IDE.ui:error('Tests: ' .. summary)
            show_failure_picker(results.failures or {})
        else
            IDE.ui:info('Tests: ' .. summary)
        end
    end, {
        desc  = 'Run IDE test suite',
        nargs = '?',
        complete = function()
            return { 'unit', 'integration', 'e2e', 'all', 'legacy' }
        end,
    })

    -- ── Neotest keybindings (project tests) ───────────────────────

    local function ensure_saved()
        local buf = IDE.buffers:current()
        if buf and buf:is_modified() then buf:save() end
        return true
    end

    ctx:keymap('n', '<leader>tr', function()
        local ok, neotest = pcall(require, 'neotest')
        if not ok then return end
        if ensure_saved() then neotest.run.run() end
    end, { desc = 'Run nearest test' })

    ctx:keymap('n', '<leader>tf', function()
        local ok, neotest = pcall(require, 'neotest')
        if not ok then return end
        local path = IDE.buffers:current():path()
        if path then neotest.run.run(path) end
    end, { desc = 'Run file tests' })

    ctx:keymap('n', '<leader>td', function()
        if not ensure_saved() then return end
        local buf = IDE.buffers:current()
        local ft = buf and buf:filetype() or ''
        if ft == 'go' then
            local dok, dap_go = pcall(require, 'dap-go')
            if dok then dap_go.debug_test() end
        else
            local ok, neotest = pcall(require, 'neotest')
            if ok then neotest.run.run { strategy = 'dap', suite = false } end
        end
    end, { desc = 'Debug nearest test' })

    ctx:keymap('n', '<leader>tU', function()
        local ok, neotest = pcall(require, 'neotest')
        if ok then neotest.summary.toggle() end
    end, { desc = 'Toggle test summary panel' })

    ctx:keymap('n', '<leader>to', function()
        local ok, neotest = pcall(require, 'neotest')
        if ok then neotest.output.open() end
    end, { desc = 'Show test output' })

    ctx:keymap('n', '<leader>tw', function()
        local ok, neotest = pcall(require, 'neotest')
        if ok then neotest.watch.toggle() end
    end, { desc = 'Toggle test watching' })

    IDE.keys:group('<leader>t', { desc = 'Testing' })
end

return TestRunner
