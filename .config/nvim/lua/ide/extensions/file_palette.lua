-- File palette extension: quick file switcher using owned SelectPicker.
-- Shows open buffers + recent files in a TurboVision dialog.

local Extension = require 'ide.Extension'
local Buffer = require 'ide.Buffer'
local Window = require 'ide.Window'

local FilePalette = Class('FilePalette', Extension)

function FilePalette:init()
    Extension.init(self, 'FilePalette')
end

function FilePalette:show()
    local SelectPicker = require 'ide.toolkit.SelectPicker'
    local items = {}
    local seen = {}

    -- Helper: get file icon (#827)
    local function file_icon(path)
        if not (IDE.icons and IDE.icons:is_loaded()) then return '' end
        local ic = IDE.icons:for_file(IDE.fs:basename(path), IDE.fs:extension(path))
        return ic and (ic:char() .. ' ') or ''
    end

    -- Open buffers first (sorted MRU, with icons and modified marker)
    local bufs = IDE.buffers:listed_by_mru()
    local cur_id = Buffer.current():id()
    for _, buf in ipairs(bufs) do
        if buf:is_valid() and buf:path() then
            local path = buf:path()
            local rel = IDE.fs:display_path(path) or path
            local modified = buf:is_modified() and ' [+]' or ''
            local marker = buf:id() == cur_id and '● ' or '  '
            local icon = file_icon(path)
            items[#items + 1] = {
                text = marker .. icon .. rel .. modified,
                hint = buf:filetype() or '',
                value = path,
            }
            seen[path] = true
        end
    end

    -- Recent files — increased cap from 30 to 60, with icons (#827)
    local oldfiles = vim.v.oldfiles or {}
    for _, path in ipairs(oldfiles) do
        if not seen[path] and IDE.fs:is_file(path) then
            local rel = IDE.fs:display_path(path) or path
            local icon = file_icon(path)
            items[#items + 1] = {
                text = '  ' .. icon .. rel,
                hint = IDE.fs:extension(path) or '',
                value = path,
            }
            seen[path] = true
            if #items >= 60 then break end
        end
    end

    SelectPicker({
        title = 'Switch File',
        items = items,
        on_select = function(item)
            Buffer.open(item.value)
        end,
    }):show()
end

function FilePalette:on_register(ctx)
    local ext = self
    ctx:command('Files', function() ext:show() end, { desc = 'Show file palette' })
    ctx:keymap('n', '<F3>', function() IDE.ui.finder:files() end, { desc = 'Find files' })
    ctx:keymap('n', '<leader>b', function() ext:show() end, { desc = 'Switch buffer' })
end

return FilePalette
