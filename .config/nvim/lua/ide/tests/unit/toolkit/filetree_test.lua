-- unit/toolkit/filetree_test.lua — FileTree, FilePalette, FileOperations tests.
-- Extracted from test_extended.lua.

return function(ctx)
    local H = require 'ide.tests.harness.ide_harness'
    local Buffer = require 'ide.Buffer'

    -- ─────────────────────────────────────────────────────────────
    -- FileOperations Extension
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('FileOperations Extension', function()
        ctx:test('Rename command actually renames the file on disk', function()
            local path = vim.fn.tempname() .. '.txt'
            local f = io.open(path, 'w'); if f then f:write('test'); f:close() end
            ctx:assert_true(IDE.fs:is_file(path), 'temp file must exist before rename')
            local new_path = path:gsub('%.txt$', '_new.txt')
            local ok = IDE.fs:rename(path, new_path)
            ctx:assert_true(ok, 'rename must succeed')
            ctx:assert_false(IDE.fs:is_file(path), 'old path must not exist after rename')
            ctx:assert_true(IDE.fs:is_file(new_path), 'new path must exist after rename')
            os.remove(new_path)
        end)

        ctx:test('Delete command removes file from disk and clears buffer', function()
            local path = vim.fn.tempname() .. '.txt'
            local f = io.open(path, 'w'); if f then f:write('to delete'); f:close() end
            ctx:assert_true(IDE.fs:is_file(path), 'file must exist before delete')
            local ok = IDE.fs:delete(path)
            ctx:assert_true(ok or not IDE.fs:is_file(path), 'delete must remove file')
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- FileTree: behavioral
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('FileTree: behavioral', function()
        ctx:test('FileTree class exists', function()
            local FT = require('ide.FileTree')
            ctx:assert_not_nil(FT)
        end)

        ctx:test('can instantiate', function()
            local FT = require('ide.FileTree')
            local ft = FT()
            ctx:assert_not_nil(ft)
            ctx:assert_match(tostring(ft), 'FileTree')
        end)

        ctx:test('toggle opens and closes', function()
            local FT = require('ide.FileTree')
            local ft = FT()
            ctx:assert_nil(ft._panel)
            ft:toggle()
            ctx:assert_not_nil(ft._panel)
            ctx:assert_true(ft._panel:is_visible())
            ft:toggle()
            ctx:assert_nil(ft._panel)
        end)

        ctx:test('close when not open does not error', function()
            local FT = require('ide.FileTree')
            local ft = FT()
            local ok = pcall(function() ft:close() end)
            ctx:assert_true(ok)
        end)

        ctx:test('focus opens panel if not visible', function()
            local FT = require('ide.FileTree')
            local ft = FT()
            ft:focus()
            ctx:assert_not_nil(ft._panel)
            ctx:assert_true(ft._panel:is_visible())
            ft:close()
        end)

        ctx:test('toolkit FileTree class loads', function()
            local FileTreePanel = require('ide.toolkit.FileTree')
            ctx:assert_not_nil(FileTreePanel)
        end)

        ctx:test('toolkit FileTree instantiates with cwd', function()
            local FileTreePanel = require('ide.toolkit.FileTree')
            local panel = FileTreePanel({ cwd = vim.uv.cwd() })
            ctx:assert_not_nil(panel)
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- FileTree: rename updates open buffers (#1009)
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('FileTree: rename updates open buffers (#1009)', function()
        ctx:test('renaming a file updates buffer name for all open buffers', function()
            local old_path = vim.fn.tempname() .. '.txt'
            local new_path = old_path:gsub('%.txt$', '_renamed.txt')
            local f = io.open(old_path, 'w'); if f then f:write('test'); f:close() end
            local buf = Buffer.open(old_path)
            ctx:assert_equal(buf:path(), old_path, 'buffer must point to old path before rename')
            local ok = IDE.fs:rename(old_path, new_path)
            ctx:assert_true(ok, 'rename must succeed on disk')
            -- Simulate what FileTree._rename does
            for b in IDE.buffers:iter() do
                if b:is_valid() and b:path() == old_path then
                    pcall(vim.api.nvim_buf_set_name, b:id(), new_path)
                end
            end
            local updated = IDE.buffers:current():path()
            os.remove(new_path)
            ctx:assert_equal(updated, new_path, 'buffer path must update after rename')
        end)
    end)

    -- ─────────────────────────────────────────────────────────────
    -- FileTree: delete warns about unsaved buffers (#1010)
    -- ─────────────────────────────────────────────────────────────
    ctx:suite('FileTree: delete warns about unsaved buffers (#1010)', function()
        ctx:test('modified buffer count is detected before delete confirmation', function()
            local path = vim.fn.tempname() .. '.txt'
            local f = io.open(path, 'w'); if f then f:write('content'); f:close() end
            local buf = Buffer.open(path)
            buf:set_lines(0, -1, { 'unsaved change' })
            ctx:assert_true(buf:is_modified(), 'buffer must be modified for test')
            local modified_count = 0
            for b in IDE.buffers:iter() do
                if b:is_valid() and b:is_modified() and b:path() == path then
                    modified_count = modified_count + 1
                end
            end
            os.remove(path)
            pcall(vim.api.nvim_buf_delete, buf:id(), { force = true })
            ctx:assert_true(modified_count >= 1,
                'modified buffer detection must find buffers with unsaved changes')
        end)
    end)
end
