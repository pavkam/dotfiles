-- harness/runner.lua — Core test runner for the IDE test suite.
--
-- Every test file is a Lua module that returns function(ctx).
-- The function calls ctx:suite() / ctx:test() to register tests.
-- This runner creates isolated ctx objects so files can't pollute each other.
--
-- Usage:
--   local R = require 'ide.tests.harness.runner'
--   local results = R.run_file('/path/to/buffer_test.lua')
--   print(results.passed, results.failed)

local Runner = {}

-- ── Assert helpers ────────────────────────────────────────────────

local function fmt(v)
    return type(v) == 'string' and ('"'..v..'"') or tostring(v)
end

local function make_asserts(ctx)
    function ctx:assert_equal(a, b, msg)
        if a ~= b then
            error(string.format('%s: %s ~= %s', msg or 'eq', fmt(a), fmt(b)), 2)
        end
    end

    function ctx:assert_not_equal(a, b, msg)
        if a == b then
            error(string.format('%s: expected different values, got %s', msg or 'neq', fmt(a)), 2)
        end
    end

    function ctx:assert_true(v, msg)
        if not v then error(msg or 'expected true, got '..fmt(v), 2) end
    end

    function ctx:assert_false(v, msg)
        if v then error(msg or 'expected false, got '..fmt(v), 2) end
    end

    function ctx:assert_nil(v, msg)
        if v ~= nil then error(msg or 'expected nil, got '..fmt(v), 2) end
    end

    function ctx:assert_not_nil(v, msg)
        if v == nil then error(msg or 'expected non-nil', 2) end
    end

    function ctx:assert_type(v, t, msg)
        if type(v) ~= t then
            error(string.format('%s: expected type %s, got %s', msg or 'type', t, type(v)), 2)
        end
    end

    function ctx:assert_gt(a, b, msg)
        if not (a > b) then
            error(string.format('%s: %s <= %s', msg or 'gt', fmt(a), fmt(b)), 2)
        end
    end

    function ctx:assert_ge(a, b, msg)
        if not (a >= b) then
            error(string.format('%s: %s < %s', msg or 'ge', fmt(a), fmt(b)), 2)
        end
    end

    function ctx:assert_lt(a, b, msg)
        if not (a < b) then
            error(string.format('%s: %s >= %s', msg or 'lt', fmt(a), fmt(b)), 2)
        end
    end

    function ctx:assert_match(s, pattern, msg)
        if type(s) ~= 'string' then
            error(string.format('%s: expected string, got %s', msg or 'match', type(s)), 2)
        end
        if not s:match(pattern) then
            error(string.format('%s: %q does not match %q', msg or 'match', s:sub(1, 80), pattern), 2)
        end
    end

    function ctx:assert_no_match(s, pattern, msg)
        if type(s) == 'string' and s:match(pattern) then
            error(string.format('%s: %q matched %q (unexpected)', msg or 'no_match', s:sub(1, 80), pattern), 2)
        end
    end

    function ctx:assert_contains(tbl, value, msg)
        for _, v in ipairs(tbl) do
            if v == value then return end
        end
        error(string.format('%s: %s not in table', msg or 'contains', fmt(value)), 2)
    end

    function ctx:assert_table_len(tbl, n, msg)
        local actual = #tbl
        if actual ~= n then
            error(string.format('%s: expected length %d, got %d', msg or 'table_len', n, actual), 2)
        end
    end
end

-- ── Context factory ───────────────────────────────────────────────

--- Create a new isolated test execution context.
--- Test files receive this and call ctx:suite() / ctx:test().
---@return table ctx
function Runner.new_context()
    local ctx = {
        results       = {},
        _suite_stack  = {},
        passed        = 0,
        failed        = 0,
        _captured_errors = {},
    }

    make_asserts(ctx)

    --- Register and immediately run a test.
    ---@param name string
    ---@param fn function
    function ctx:test(name, fn)
        local prefix = table.concat(self._suite_stack, ' / ')
        local full = prefix ~= '' and (prefix .. ' > ' .. name) or name
        local ok, err = pcall(fn)
        local result = { name = full, passed = ok, error = not ok and tostring(err) or nil }
        self.results[#self.results + 1] = result
        if ok then
            self.passed = self.passed + 1
        else
            self.failed = self.failed + 1
        end
    end

    --- Group tests under a named scope (nestable).
    ---@param name string
    ---@param fn function
    function ctx:suite(name, fn)
        self._suite_stack[#self._suite_stack + 1] = name
        fn()
        self._suite_stack[#self._suite_stack] = nil
    end

    --- Capture vim.notify ERROR calls during a block.
    --- Returns captured errors as string list.
    function ctx:capture_errors(fn)
        local captured = {}
        local orig = vim.notify
        vim.notify = function(msg, level)
            if level == vim.log.levels.ERROR then
                captured[#captured + 1] = msg
            end
        end
        local ok, err = pcall(fn)
        vim.notify = orig
        if not ok then error(err, 2) end
        return captured
    end

    --- Assert no ERROR-level notifications were emitted during fn().
    function ctx:assert_no_errors(fn, msg)
        local errors = self:capture_errors(fn)
        if #errors > 0 then
            error((msg or 'unexpected error') .. ': ' .. errors[1], 2)
        end
    end

    --- Return aggregated results table.
    function ctx:summary()
        local failures = {}
        for _, r in ipairs(self.results) do
            if not r.passed then
                local file, line = (r.error or ''):match('([^:]+):(%d+):')
                failures[#failures + 1] = {
                    name  = r.name,
                    error = r.error or '?',
                    file  = file,
                    line  = tonumber(line),
                }
            end
        end
        return {
            passed   = self.passed,
            failed   = self.failed,
            total    = self.passed + self.failed,
            failures = failures,
            results  = self.results,
        }
    end

    return ctx
end

-- ── File runner ───────────────────────────────────────────────────

--- Load and execute a single test file.
--- The file must return a function(ctx) that registers suites/tests.
---@param path string  absolute path to *_test.lua
---@return table summary  { passed, failed, total, failures }
function Runner.run_file(path)
    local ctx = Runner.new_context()
    local fn, load_err = loadfile(path)
    if not fn then
        -- File failed to load — record a single failing test
        ctx.results[1] = {
            name   = 'LOAD: ' .. vim.fn.fnamemodify(path, ':t'),
            passed = false,
            error  = tostring(load_err),
        }
        ctx.failed = 1
        return ctx:summary()
    end
    local ok, run_err = pcall(function()
        local test_fn = fn()   -- execute module, get the function(ctx)
        if type(test_fn) == 'function' then
            test_fn(ctx)       -- run the tests
        end
    end)
    if not ok then
        ctx.results[#ctx.results + 1] = {
            name   = 'RUNTIME: ' .. vim.fn.fnamemodify(path, ':t'),
            passed = false,
            error  = tostring(run_err),
        }
        ctx.failed = ctx.failed + 1
    end
    return ctx:summary()
end

-- ── Discovery ────────────────────────────────────────────────────

--- Discover all *_test.lua files under a directory (recursive).
---@param base_dir string  absolute path to search
---@return string[]  sorted list of absolute paths
function Runner.discover(base_dir)
    local files = {}
    local function scan(dir)
        local entries = vim.fn.glob(dir .. '/**/*_test.lua', false, true)
        for _, f in ipairs(entries) do
            files[#files + 1] = f
        end
    end
    scan(base_dir)
    table.sort(files)
    return files
end

--- Discover files in a specific subdirectory of tests/.
---@param subdir string  e.g. 'unit/core', 'integration', 'e2e'
---@return string[]
function Runner.discover_subdir(subdir)
    local base = vim.fs.joinpath(vim.fn.stdpath('config'), 'lua', 'ide', 'tests')
    return Runner.discover(vim.fs.joinpath(base, subdir))
end

-- ── Aggregate runner ────────────────────────────────────────────

--- Run all files in a list and aggregate results.
---@param paths string[]
---@param opts? { print_dots?: boolean }
---@return table summary
function Runner.run_all(paths, opts)
    opts = opts or {}
    local total_passed, total_failed = 0, 0
    local all_failures = {}
    local all_results = {}

    for _, path in ipairs(paths) do
        local r = Runner.run_file(path)
        total_passed = total_passed + r.passed
        total_failed = total_failed + r.failed
        for _, f in ipairs(r.failures) do
            all_failures[#all_failures + 1] = f
        end
        for _, res in ipairs(r.results) do
            all_results[#all_results + 1] = res
        end
        if opts.print_dots then
            io.write(r.failed == 0 and '.' or 'F')
            io.flush()
        end
    end

    return {
        passed   = total_passed,
        failed   = total_failed,
        total    = total_passed + total_failed,
        failures = all_failures,
        results  = all_results,
    }
end

return Runner
