-- tests/run.lua — Test suite entry point.
--
-- Categories:
--   unit        — Fast tests running inside Neovim (~10s, no fixtures)
--   integration — Slower tests with fixtures and cross-class interactions
--   e2e         — Isolated tmux sessions, Playwright-like (~minutes, requires tmux)
--   all         — unit + integration (e2e excluded by default due to time)
--
-- :IDETest           → unit + integration
-- :IDETest unit      → unit only
-- :IDETest e2e       → e2e only (requires tmux)
-- :IDETest all       → unit + integration + e2e

local M = {}

local Runner = require 'ide.tests.harness.runner'
local E      = require 'ide.tests.harness.e2e_harness'

local base_dir = vim.fs.joinpath(
    vim.fn.stdpath('config') --[[@as string]],
    'lua', 'ide', 'tests'
)

-- ── Category → subdirectory mapping ─────────────────────────────

local CATEGORIES = {
    unit        = { 'unit/core', 'unit/toolkit' },
    integration = { 'integration' },
    e2e         = { 'e2e' },
}

-- ── Pretty report ────────────────────────────────────────────────

local function format_summary(results, category, elapsed_ms)
    local lines = { string.format('═══════════ %s Tests ═══════════', category:upper()) }
    lines[#lines + 1] = string.format(
        '%d/%d passed, %d failed  [%.1fs]',
        results.passed, results.total, results.failed, (elapsed_ms or 0) / 1000
    )
    if #results.failures > 0 then
        lines[#lines + 1] = '\nFailures:'
        for i, f in ipairs(results.failures) do
            lines[#lines + 1] = string.format('  %d. %s', i, f.name)
            if f.error then
                -- Show first line of error
                local first_line = f.error:match('^([^\n]+)')
                lines[#lines + 1] = '     ' .. (first_line or f.error):sub(1, 120)
            end
        end
    end
    lines[#lines + 1] = '══════════════════════════════════\n'
    return table.concat(lines, '\n')
end

-- ── Run a category ───────────────────────────────────────────────

local function run_unit_or_integration(subdirs, print_progress)
    local all_paths = {}
    for _, sub in ipairs(subdirs) do
        local dir = vim.fs.joinpath(base_dir, sub)
        local paths = Runner.discover(dir)
        for _, p in ipairs(paths) do
            all_paths[#all_paths + 1] = p
        end
    end

    local t0 = vim.uv.now()
    local results = Runner.run_all(all_paths, { print_dots = print_progress })
    local elapsed = vim.uv.now() - t0

    return results, elapsed
end

local function run_e2e(print_progress)
    local dir   = vim.fs.joinpath(base_dir, 'e2e')
    local paths = Runner.discover(dir)
    local total_passed, total_failed = 0, 0
    local all_failures = {}
    local all_results  = {}
    local t0 = vim.uv.now()

    for _, path in ipairs(paths) do
        local r = E.run_file(path)
        total_passed = total_passed + r.passed
        total_failed = total_failed + r.failed
        for _, f in ipairs(r.failures) do all_failures[#all_failures + 1] = f end
        for _, res in ipairs(r.results or {}) do all_results[#all_results + 1] = res end
        if print_progress then io.write(r.failed == 0 and '.' or 'F'); io.flush() end
    end

    local elapsed = vim.uv.now() - t0
    return {
        passed   = total_passed,
        failed   = total_failed,
        total    = total_passed + total_failed,
        failures = all_failures,
        results  = all_results,
    }, elapsed
end

-- ── Public API ───────────────────────────────────────────────────

---@param category? string  'unit'|'integration'|'e2e'|'all'  (default: 'unit+integration')
---@param opts? { quiet?: boolean }
---@return table summary
function M.run(category, opts)
    opts = opts or {}
    category = category or 'default'
    local print_progress = not opts.quiet

    local grand_pass, grand_fail = 0, 0
    local grand_failures = {}
    local full_report    = {}

    local function run_cat(name, subdirs)
        local results, elapsed
        if name == 'e2e' then
            if not vim.env.TMUX then
                vim.notify('E2E tests require a tmux session — skipping.', vim.log.levels.WARN)
                return
            end
            results, elapsed = run_e2e(print_progress)
        else
            results, elapsed = run_unit_or_integration(subdirs, print_progress)
        end
        grand_pass = grand_pass + results.passed
        grand_fail = grand_fail + results.failed
        for _, f in ipairs(results.failures) do grand_failures[#grand_failures + 1] = f end
        full_report[#full_report + 1] = format_summary(results, name, elapsed)
    end

    if category == 'unit' then
        run_cat('unit', CATEGORIES.unit)
    elseif category == 'integration' then
        run_cat('integration', CATEGORIES.integration)
    elseif category == 'e2e' then
        run_cat('e2e', CATEGORIES.e2e)
    elseif category == 'all' then
        run_cat('unit', CATEGORIES.unit)
        run_cat('integration', CATEGORIES.integration)
        run_cat('e2e', CATEGORIES.e2e)
    else
        -- Default: unit + integration (fast, no tmux needed)
        run_cat('unit', CATEGORIES.unit)
        run_cat('integration', CATEGORIES.integration)
    end

    -- Write combined report
    local combined = table.concat(full_report, '\n')
    local f = io.open('/tmp/ide_test_results.txt', 'w')
    if f then f:write(combined); f:close() end
    if print_progress then print('\n' .. combined) end

    return {
        passed   = grand_pass,
        failed   = grand_fail,
        total    = grand_pass + grand_fail,
        failures = grand_failures,
    }
end

return M
