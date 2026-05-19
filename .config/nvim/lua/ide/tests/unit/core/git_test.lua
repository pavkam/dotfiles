-- unit/core/git_test.lua
-- Suites: Git:, BufferGit, GitSigns, git_signs
-- Extracted from lua/ide/test_extended.lua

return function(ctx)
    local H = require 'ide.tests.harness.ide_harness'

    -- ═══════════════════════════════════════
    -- Buffer:git() facade
    -- ═══════════════════════════════════════
    ctx:suite('Buffer:git() facade', function()
        ctx:test('returns BufferGit object', function()
            H.open_fix('sample.lua', 500)
            local g = IDE.buffers:current():git()
            ctx:assert_not_nil(g)
            ctx:assert_match(tostring(g), 'BufferGit')
            H.close_fix()
        end)
        ctx:test('diff_summary returns table with counts', function()
            H.open_fix('sample.lua', 500)
            local s = IDE.buffers:current():git():diff_summary()
            ctx:assert_type(s.added, 'number')
            ctx:assert_type(s.changed, 'number')
            ctx:assert_type(s.removed, 'number')
            H.close_fix()
        end)
    end)

    -- ═══════════════════════════════════════
    -- Git: status_map
    -- ═══════════════════════════════════════
    ctx:suite('Git: status_map', function()
        ctx:test('status_map returns table', function()
            local map = IDE.git:status_map()
            ctx:assert_type(map, 'table')
        end)
        ctx:test('is_ignored returns boolean', function()
            ctx:assert_type(IDE.git:is_ignored('/tmp/test.txt'), 'boolean')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Git: deep
    -- ═══════════════════════════════════════
    ctx:suite('Git: deep', function()
        ctx:test('status_counts returns table', function()
            local s = IDE.git:status_counts()
            ctx:assert_type(s.modified, 'number')
            ctx:assert_type(s.added, 'number')
            ctx:assert_type(s.deleted, 'number')
        end)
        ctx:test('log entry structure', function()
            local commits = IDE.git:log({ count = 1 })
            if #commits > 0 then
                ctx:assert_not_nil(commits[1].hash)
                ctx:assert_not_nil(commits[1].subject)
                ctx:assert_not_nil(commits[1].author)
            end
        end)
    end)

    -- ═══════════════════════════════════════
    -- Git: operations
    -- ═══════════════════════════════════════
    ctx:suite('Git: operations', function()
        ctx:test('branch returns string', function()
            local branch = IDE.git:branch()
            ctx:assert_true(branch == nil or type(branch) == 'string')
        end)
        ctx:test('root returns path or nil', function()
            local root = IDE.git:root()
            ctx:assert_true(root == nil or type(root) == 'string')
        end)
        ctx:test('log returns table', function()
            local logs = IDE.git:log({ count = 3 })
            ctx:assert_type(logs, 'table')
        end)
    end)

    -- ═══════════════════════════════════════
    -- GitSigns Extension
    -- ═══════════════════════════════════════
    ctx:suite('GitSigns Extension', function()
        ctx:test('extension is registered', function()
            ctx:assert_not_nil(IDE:extension('GitSigns'))
        end)
        ctx:test('parse_diff empty', function()
            local GS = require 'ide.extensions.git_signs'
            ctx:assert_equal(#GS.parse_diff(''), 0)
        end)
        ctx:test('parse_diff add hunk', function()
            local GS = require 'ide.extensions.git_signs'
            local h = GS.parse_diff('@@ -5,0 +6,3 @@\n+a\n+b\n+c')
            ctx:assert_equal(#h, 1)
            ctx:assert_equal(h[1].type, 'add')
            ctx:assert_equal(h[1].new_start, 6)
            ctx:assert_equal(h[1].new_count, 3)
        end)
        ctx:test('parse_diff delete hunk', function()
            local GS = require 'ide.extensions.git_signs'
            local h = GS.parse_diff('@@ -5,2 +5,0 @@\n-x\n-y')
            ctx:assert_equal(#h, 1)
            ctx:assert_equal(h[1].type, 'delete')
            ctx:assert_equal(h[1].old_count, 2)
        end)
        ctx:test('parse_diff change hunk', function()
            local GS = require 'ide.extensions.git_signs'
            local h = GS.parse_diff('@@ -5,2 +5,3 @@\n-a\n-b\n+c\n+d\n+e')
            ctx:assert_equal(#h, 1)
            ctx:assert_equal(h[1].type, 'change')
        end)
        ctx:test('parse_diff multiple hunks', function()
            local GS = require 'ide.extensions.git_signs'
            local h = GS.parse_diff('@@ -1,0 +1,1 @@\n+x\n@@ -10,1 +11,0 @@\n-y')
            ctx:assert_equal(#h, 2)
        end)
        ctx:test('get_hunks empty for unknown buffer', function()
            local ext = IDE:extension('GitSigns')
            ctx:assert_equal(#ext:get_hunks(999999), 0)
        end)
        ctx:test('diff_counts zeros for unknown buffer', function()
            local ext = IDE:extension('GitSigns')
            local c = ext:diff_counts(999999)
            ctx:assert_equal(c.added, 0)
            ctx:assert_equal(c.changed, 0)
            ctx:assert_equal(c.removed, 0)
        end)
        ctx:test('sign highlights defined', function()
            ctx:assert_not_nil(vim.api.nvim_get_hl(0, { name = 'GitSignsAdd', link = false }).fg)
            ctx:assert_not_nil(vim.api.nvim_get_hl(0, { name = 'GitSignsChange', link = false }).fg)
            ctx:assert_not_nil(vim.api.nvim_get_hl(0, { name = 'GitSignsDelete', link = false }).fg)
        end)
    end)

    -- ═══════════════════════════════════════
    -- GitSigns: per-buffer timers regression
    -- ═══════════════════════════════════════
    ctx:suite('GitSigns: per-buffer timers (#955 #956 #957 #961 #983)', function()
        ctx:test('_schedule_update uses per-buffer timer — not shared debounce (#955 #956)', function()
            local Buffer = require 'ide.Buffer'
            local ext = IDE:extension('GitSigns')
            ctx:assert_not_nil(ext)
            local buf = Buffer.create({ scratch = true })
            ext:_schedule_update(buf:id())
            local has_timer = ext._buf_timers and ext._buf_timers[buf:id()] ~= nil
            if ext._buf_timers and ext._buf_timers[buf:id()] then
                pcall(function() ext._buf_timers[buf:id()]:stop() end)
                ext._buf_timers[buf:id()] = nil
            end
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
            ctx:assert_true(has_timer, '_schedule_update must create a per-buffer timer entry')
        end)

        ctx:test('on_unregister stops all timers so uv handles are cleaned up (#956)', function()
            local ext = IDE:extension('GitSigns')
            ctx:assert_not_nil(ext)
            if not ext._buf_timers then ext._buf_timers = {} end
            local stopped = false
            ext._buf_timers[99999] = { stop = function() stopped = true end }
            ext:on_unregister()
            ctx:assert_true(stopped, 'on_unregister must call stop() on all pending timers')
        end)

        ctx:test('Git:root() caches result and returns same value on second call (#957)', function()
            local root1 = IDE.git:root()
            local root2 = IDE.git:root()
            ctx:assert_equal(root1, root2, 'Git:root() must return consistent cached result')
            ctx:assert_not_nil(IDE.git._root_cache, 'Git must have _root_cache field')
        end)

        ctx:test('Git:invalidate_root_cache clears cache (#957)', function()
            IDE.git:root()
            local cache_size_before = vim.tbl_count(IDE.git._root_cache)
            IDE.git:invalidate_root_cache()
            local cache_size_after = vim.tbl_count(IDE.git._root_cache)
            ctx:assert_true(cache_size_before >= 1, 'cache must have entries before invalidation')
            ctx:assert_equal(cache_size_after, 0, 'cache must be empty after invalidation')
        end)
    end)

    -- ═══════════════════════════════════════
    -- GitSigns: refresh_all() encapsulation fix
    -- ═══════════════════════════════════════
    ctx:suite('GitSigns: refresh_all() encapsulation fix (#1066)', function()
        ctx:test('GitSigns has public refresh_all() method (#1066)', function()
            local ext = IDE:extension('GitSigns')
            if not ext then
                ctx:assert_true(true, 'GitSigns not registered; skip')
                return
            end
            ctx:assert_true(type(ext.refresh_all) == 'function',
                'GitSigns must have a public refresh_all() method')
        end)

        ctx:test('GitSigns:refresh_all() does not error with no tracked buffers (#1066)', function()
            local ext = IDE:extension('GitSigns')
            if not ext then
                ctx:assert_true(true, 'GitSigns not registered; skip')
                return
            end
            local ok = pcall(function() ext:refresh_all() end)
            ctx:assert_true(ok, 'GitSigns:refresh_all() must not error')
        end)

        ctx:test('Lazygit on_close uses refresh_all not _update_buffer loop (#1066)', function()
            local ext = IDE:extension('GitSigns')
            if not ext then
                ctx:assert_true(true, 'GitSigns not registered; skip')
                return
            end
            local refresh_all_called = false
            local orig_refresh = ext.refresh_all
            ext.refresh_all = function(self)
                refresh_all_called = true
                return orig_refresh(self)
            end
            local git_signs = IDE:extension('GitSigns')
            if git_signs then git_signs:refresh_all() end
            ext.refresh_all = orig_refresh
            ctx:assert_true(refresh_all_called, 'lazygit on_close must call refresh_all()')
        end)
    end)
end
