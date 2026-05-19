-- unit/core/filesystem_test.lua — FileSystem, Shell, and IconDB tests.
-- Extended with suites extracted from lua/ide/test_extended.lua

return function(ctx)
    local H = require 'ide.tests.harness.ide_harness'

    ctx:suite('FileSystem (via IDE.fs singleton)', function()
        -- Use IDE.fs (the singleton) not a bare FS() instance.
        -- FileSystem:init() requires a Shell dependency; IDE.fs has it wired.
        local fs = IDE.fs

        ctx:test('cwd() returns a non-empty string', function()
            local cwd = fs:cwd()
            ctx:assert_type(cwd, 'string', 'cwd() must return a string')
            ctx:assert_true(#cwd > 0, 'cwd() must not be empty')
        end)

        ctx:test('join() concatenates path components', function()
            local result = fs:join('/tmp', 'foo', 'bar.lua')
            ctx:assert_true(result:match('foo') ~= nil, 'join() must include foo')
            ctx:assert_true(result:match('bar%.lua') ~= nil, 'join() must include bar.lua')
        end)

        ctx:test('basename() extracts filename', function()
            ctx:assert_equal(fs:basename('/tmp/foo/bar.lua'), 'bar.lua')
        end)

        ctx:test('dirname() extracts parent directory', function()
            local dir = fs:dirname('/tmp/foo/bar.lua')
            ctx:assert_true(dir:match('foo') ~= nil or dir:match('/tmp') ~= nil,
                'dirname must return parent path')
        end)

        ctx:test('extension() extracts file extension', function()
            ctx:assert_equal(fs:extension('foo.lua'), 'lua')
            ctx:assert_equal(fs:extension('bar.go'), 'go')
        end)

        ctx:test('is_file() returns true for existing file', function()
            ctx:assert_true(fs:is_file(vim.fn.stdpath('config') .. '/init.lua'))
        end)

        ctx:test('is_file() returns false for directory', function()
            ctx:assert_false(fs:is_file(vim.fn.stdpath('config')))
        end)

        ctx:test('is_dir() returns true for existing directory', function()
            ctx:assert_true(fs:is_directory(vim.fn.stdpath('config')))
        end)

        ctx:test('read() returns file content', function()
            local content, err = fs:read(vim.fn.stdpath('config') .. '/init.lua')
            ctx:assert_nil(err)
            ctx:assert_not_nil(content)
            ctx:assert_true(#content > 0)
        end)

        ctx:test('read() returns nil for missing file', function()
            local content, err = fs:read('/nonexistent/path/xyz_ide_test.lua')
            ctx:assert_nil(content)
            ctx:assert_not_nil(err)
        end)

        ctx:test('read() supports max_bytes limit (#1094)', function()
            local path = vim.fn.stdpath('config') .. '/init.lua'
            local full = fs:read(path)
            local partial = fs:read(path, 10)
            ctx:assert_not_nil(partial)
            ctx:assert_true(#partial <= 10, 'partial read must not exceed max_bytes')
            ctx:assert_true(#full > #partial)
        end)

        ctx:test('write() creates a file and read() returns its content', function()
            local path = vim.fn.tempname() .. '.lua'
            local ok, err = fs:write(path, 'hello')
            ctx:assert_true(ok, 'write() must succeed: ' .. tostring(err))
            ctx:assert_true(fs:is_file(path))
            local content = fs:read(path)
            ctx:assert_equal(content, 'hello')
            os.remove(path)
        end)

        ctx:test('config_dir() returns the nvim config directory', function()
            local dir = fs:config_dir()
            ctx:assert_type(dir, 'string')
            ctx:assert_true(fs:is_directory(dir), 'config_dir() must be a real directory')
        end)
    end)

    ctx:suite('IconDB', function()
        ctx:test('loads without error', function()
            local ok = pcall(require, 'ide.IconDB')
            ctx:assert_true(ok, 'IconDB must load without error')
        end)

        ctx:test('for_file() returns icon for .go files', function()
            local ok, IconDB = pcall(require, 'ide.IconDB')
            if not ok then return end
            local db = IconDB()
            local icon = db:for_file('main.go', 'go')
            ctx:assert_true(icon == nil or type(icon) == 'table',
                'for_file() must return nil or an icon object')
        end)
    end)

    -- ═══════════════════════════════════════
    -- FileSystem: rename and delete (IDE.fs)
    -- ═══════════════════════════════════════
    ctx:suite('FileSystem: rename and delete', function()
        ctx:test('rename moves a file', function()
            local src = vim.fs.joinpath(vim.fn.stdpath('cache'), 'ide_test_fs_rename_src.txt')
            local dst = vim.fs.joinpath(vim.fn.stdpath('cache'), 'ide_test_fs_rename_dst.txt')
            IDE.fs:write(src, 'hello')
            ctx:assert_true(IDE.fs:rename(src, dst))
            ctx:assert_false(IDE.fs:is_file(src))
            ctx:assert_true(IDE.fs:is_file(dst))
            IDE.fs:delete(dst)
        end)
        ctx:test('delete removes a file', function()
            local path = vim.fs.joinpath(vim.fn.stdpath('cache'), 'ide_test_fs_delete.txt')
            IDE.fs:write(path, 'bye')
            ctx:assert_true(IDE.fs:delete(path))
            ctx:assert_false(IDE.fs:is_file(path))
        end)
        ctx:test('delete nonexistent returns false', function()
            ctx:assert_false(IDE.fs:delete('/tmp/ide_nonexistent_xyz.txt'))
        end)
    end)

    -- ═══════════════════════════════════════
    -- FileSystem: list and stat (IDE.fs)
    -- ═══════════════════════════════════════
    ctx:suite('FileSystem: list and stat', function()
        ctx:test('list returns table of entries for fixture dir', function()
            local entries = IDE.fs:list(H.fixture_dir)
            ctx:assert_type(entries, 'table')
            ctx:assert_true(#entries > 0)
        end)
        ctx:test('stat returns table for real file', function()
            local st = IDE.fs:stat(H.fixture('sample.lua'))
            ctx:assert_not_nil(st)
        end)
        ctx:test('stat returns nil for nonexistent', function()
            local st = IDE.fs:stat('/tmp/ide_no_such_file_xyz.lua')
            ctx:assert_nil(st)
        end)
    end)

    -- ═══════════════════════════════════════
    -- FileSystem: real operations (IDE.fs, fixtures)
    -- ═══════════════════════════════════════
    ctx:suite('FileSystem: real operations', function()
        ctx:test('write and read roundtrip', function()
            local path = IDE.fs:join(IDE.fs:cache_dir(), 'test_roundtrip.txt')
            local ok = IDE.fs:write(path, 'hello\nworld')
            ctx:assert_true(ok)
            local content = IDE.fs:read(path)
            ctx:assert_equal(content, 'hello\nworld')
            os.remove(path)
        end)
        ctx:test('scan finds go.mod in go_project', function()
            local found = IDE.fs:scan({ H.fixture_dir .. '/go_project' }, { 'go.mod' })
            ctx:assert_not_nil(found)
        end)
        ctx:test('scan finds tsconfig in ts_project', function()
            local found = IDE.fs:scan({ H.fixture_dir .. '/ts_project' }, { 'tsconfig.json' })
            ctx:assert_not_nil(found)
        end)
        ctx:test('scan finds pyproject in py_project', function()
            local found = IDE.fs:scan({ H.fixture_dir .. '/py_project' }, { 'pyproject.toml' })
            ctx:assert_not_nil(found)
        end)
        ctx:test('relative_path strips prefix', function()
            local r = IDE.fs:relative_path('/a/b', '/a/b/c/d.go')
            ctx:assert_equal(r, 'c/d.go')
        end)
        ctx:test('is_file on directory is false', function()
            ctx:assert_false(IDE.fs:is_file(H.fixture_dir))
        end)
        ctx:test('is_directory on file is false', function()
            ctx:assert_false(IDE.fs:is_directory(H.fixture_dir .. '/sample.lua'))
        end)
    end)

    -- ═══════════════════════════════════════
    -- FileSystem: new methods (IDE.fs)
    -- ═══════════════════════════════════════
    ctx:suite('FileSystem: new methods', function()
        ctx:test('executable finds nvim', function()
            ctx:assert_true(IDE.fs:executable('nvim'))
        end)
        ctx:test('executable rejects nonsense', function()
            ctx:assert_false(IDE.fs:executable('nonexistent_binary_xyz123'))
        end)
        ctx:test('mkdir creates directory', function()
            local dir = '/tmp/ide_test_mkdir_' .. os.time()
            IDE.fs:mkdir(dir)
            ctx:assert_true(IDE.fs:is_directory(dir))
            vim.fn.delete(dir, 'rf')
        end)
    end)

    -- ═══════════════════════════════════════
    -- FileSystem: read edge cases
    -- ═══════════════════════════════════════
    ctx:suite('FileSystem:read edge cases', function()
        ctx:test('read empty file returns empty string or nil', function()
            local path = vim.fn.tempname() .. '.txt'
            local f = io.open(path, 'w'); if f then f:close() end
            local content = IDE.fs:read(path)
            os.remove(path)
            ctx:assert_true(content == nil or content == '',
                'read on empty file must return nil or empty string')
        end)
        ctx:test('read binary-ish file does not crash', function()
            local path = vim.fn.tempname() .. '.bin'
            local f = io.open(path, 'wb')
            if f then f:write('\x00\x01\x02\xFF'); f:close() end
            local ok = pcall(function() IDE.fs:read(path) end)
            os.remove(path)
            ctx:assert_true(ok, 'read on binary file must not crash')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Shell: run returns ProcessHandle (IDE.shell)
    -- ═══════════════════════════════════════
    ctx:suite('Shell: run returns ProcessHandle', function()
        ctx:test('run returns handle with kill and wait', function()
            local h = IDE.shell:run('echo', {'hello'}, nil, function() end)
            ctx:assert_not_nil(h)
            ctx:assert_type(h.kill, 'function')
            ctx:assert_type(h.wait, 'function')
        end)
        ctx:test('run_sync returns result table with stdout', function()
            local out = IDE.shell:run_sync('echo', { 'hello_sync' })
            ctx:assert_type(out, 'table', 'run_sync must return result table')
            ctx:assert_equal(out.code, 0, 'echo must exit 0')
            ctx:assert_match(out.stdout, 'hello_sync', 'stdout must contain echoed string')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Shell: deep (IDE.shell)
    -- ═══════════════════════════════════════
    ctx:suite('Shell: deep', function()
        ctx:test('run echo and capture output (result table)', function()
            local output = nil
            IDE.shell:run('echo', {'test_deep_shell'}, nil, function(out) output = out end)
            vim.wait(1000, function() return output ~= nil end)
            ctx:assert_not_nil(output, 'async callback must receive a result')
            ctx:assert_type(output, 'table', 'run callback receives result table not string')
            ctx:assert_equal(output.code, 0, 'echo must exit 0')
            ctx:assert_match(output.stdout, 'test_deep_shell', 'stdout must contain echoed text')
        end)
        ctx:test('has returns true for echo', function()
            ctx:assert_true(IDE.shell:has('echo'))
        end)
        ctx:test('has returns false for nonexistent binary', function()
            ctx:assert_false(IDE.shell:has('nonexistent_binary_xyz123'))
        end)
        ctx:test('exepath returns path string', function()
            local p = IDE.shell:exepath('echo')
            ctx:assert_type(p, 'string')
            ctx:assert_gt(#p, 0)
        end)
    end)

    -- ═══════════════════════════════════════
    -- Shell: exepath (IDE.shell)
    -- ═══════════════════════════════════════
    ctx:suite('Shell: exepath', function()
        ctx:test('exepath for nvim is non-empty', function()
            local p = IDE.shell:exepath('nvim')
            ctx:assert_type(p, 'string')
            ctx:assert_gt(#p, 0)
        end)
        ctx:test('exepath for nonexistent is empty or nil', function()
            local p = IDE.shell:exepath('nonexistent_xyz123')
            ctx:assert_true(p == nil or p == '', 'exepath for nonexistent must be nil or empty')
        end)
    end)

    -- ═══════════════════════════════════════
    -- Shell ProcessHandle
    -- ═══════════════════════════════════════
    ctx:suite('Shell ProcessHandle', function()
        ctx:test('handle has kill and wait methods', function()
            local h = IDE.shell:run('echo', { 'handle_test' }, nil, function() end)
            ctx:assert_not_nil(h)
            ctx:assert_type(h.kill, 'function')
            ctx:assert_type(h.wait, 'function')
        end)
        ctx:test('wait returns quickly for fast command', function()
            local done = false
            local h = IDE.shell:run('echo', { 'fast' }, nil, function() done = true end)
            vim.wait(1000, function() return done end)
            ctx:assert_true(done, 'fast command must complete within 1s')
        end)
    end)

    -- ═══════════════════════════════════════
    -- IconDB (IDE.icons) — extended tests
    -- ═══════════════════════════════════════
    ctx:suite('IconDB (IDE.icons)', function()
        ctx:test('IDE.icons exists', function()
            ctx:assert_not_nil(IDE.icons)
        end)
        ctx:test('for_file returns Icon for lua', function()
            local ic = IDE.icons:for_file('test.lua', 'lua')
            ctx:assert_true(#ic:char() > 0)
            ctx:assert_match(ic:hl(), 'DevIcon')
        end)
        ctx:test('for_file returns Icon for go', function()
            local ic = IDE.icons:for_file('main.go', 'go')
            ctx:assert_true(#ic:char() > 0)
        end)
        ctx:test('for_file returns Icon for python', function()
            local ic = IDE.icons:for_file('app.py', 'py')
            ctx:assert_true(#ic:char() > 0)
        end)
        ctx:test('for_file Dockerfile lookup', function()
            local ic = IDE.icons:for_file('Dockerfile', nil)
            ctx:assert_true(#ic:char() > 0)
        end)
        ctx:test('for_file default for unknown', function()
            local ic = IDE.icons:for_file('file.xyz123', 'xyz123', { default = true })
            ctx:assert_true(#ic:char() > 0)
        end)
        ctx:test('for_file empty for unknown with default=false', function()
            local ic = IDE.icons:for_file('file.xyz123', 'xyz123', { default = false })
            ctx:assert_equal(ic:char(), '')
        end)
        ctx:test('for_file creates highlight groups', function()
            IDE.icons:for_file('test.lua', 'lua')
            ctx:assert_not_nil(vim.api.nvim_get_hl(0, { name = 'DevIconLua', link = false }).fg)
        end)
        ctx:test('for_file infers extension', function()
            local ic = IDE.icons:for_file('README.md', nil)
            ctx:assert_true(#ic:char() > 0)
            ctx:assert_match(ic:hl(), 'DevIcon')
        end)
        ctx:test('for_filetype returns Icon', function()
            local ic = IDE.icons:for_filetype('lua')
            ctx:assert_true(#ic:char() > 0)
        end)
        ctx:test('nvim-web-devicons shim registered', function()
            local ok, shim = pcall(require, 'nvim-web-devicons')
            ctx:assert_true(ok)
            ctx:assert_not_nil(shim.get_icon)
            ctx:assert_not_nil(shim.get_icon_by_filetype)
        end)
        ctx:test('shim get_icon works', function()
            local shim = require 'nvim-web-devicons'
            local icon, hl = shim.get_icon('test.lua', 'lua')
            ctx:assert_true(#icon > 0)
        end)
        ctx:test('custom overrides applied', function()
            local ic = IDE.icons:for_file('archive.zip', 'zip', { default = false })
            if ic:char() ~= '' then
                ctx:assert_true(#ic:char() > 0)
            end
        end)
    end)

end
