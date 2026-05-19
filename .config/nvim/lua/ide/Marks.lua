-- Marks: abstraction over neovim's mark system.
-- Wraps vim mark APIs into a clean OOP interface.

local Marks = Class('Marks')

function Marks:init() end

--- Get the raw mark list for a specific buffer (local marks).
---@param bufnr integer|string # buffer number, or '%' for current
---@return table[] # raw getmarklist() output
function Marks:buf_list(bufnr)
    return vim.fn.getmarklist(bufnr)
end

--- Get the raw global mark list.
---@return table[] # raw getmarklist() output
function Marks:global_list()
    return vim.fn.getmarklist()
end

--- Get all user marks (a-z, A-Z) for a buffer.
---@param bufnr integer|nil # buffer (0 or nil for current)
---@return { mark: string, pos: { row: integer, col: integer }, file: string|nil }[]
function Marks:list(bufnr)
    bufnr = bufnr or 0
    local result = {}
    local marks = vim.fn.getmarklist(bufnr == 0 and '%' or bufnr)

    -- Local marks (a-z) from the buffer's mark list
    for _, m in ipairs(marks) do
        local key = m.mark:sub(2, 2)
        if key:match('^[a-z]$') then
            result[#result + 1] = {
                mark = key,
                pos = { row = m.pos[2], col = m.pos[3] },
                file = m.file,
            }
        end
    end

    -- Global marks (A-Z) from the global list only — buf_list already includes them,
    -- iterating both caused each A-Z mark to appear twice (#1044).
    for _, m in ipairs(vim.fn.getmarklist()) do
        local key = m.mark:sub(2, 2)
        if key:match('^[A-Z]$') then
            result[#result + 1] = {
                mark = key,
                pos = { row = m.pos[2], col = m.pos[3] },
                file = m.file,
            }
        end
    end

    return result
end

--- Get the line number of a mark expression.
---@param mark_expr string # mark expression (e.g. "'[", "'a", "'<")
---@return integer # 1-indexed line number (0 if mark invalid)
function Marks:line(mark_expr)
    return vim.fn.line(mark_expr)
end

function Marks:set(mark)
    assert(#mark == 1 and mark:match('^[a-zA-Z]$'), 'mark must be a-z or A-Z')
    -- Use explicit current buf/win IDs instead of magic 0 (#854, #1040)
    local bufnr = vim.api.nvim_get_current_buf()
    local pos = vim.api.nvim_win_get_cursor(0)
    vim.api.nvim_buf_set_mark(bufnr, mark, pos[1], pos[2], {})
    -- Emit IDEMarksChanged so mark_signs and other consumers update reactively (#1150)
    pcall(vim.api.nvim_exec_autocmds, 'User',
        { pattern = 'IDEMarksChanged', data = { buf = bufnr, mark = mark }, modeline = false })
end

--- Jump to a mark.
---@param mark string
function Marks:jump(mark)
    assert(#mark == 1 and mark:match('^[a-zA-Z]$'), 'mark must be a-z or A-Z')
    -- Use explicit current buf/win IDs (#854, #1041)
    local bufnr = vim.api.nvim_get_current_buf()
    local pos = vim.api.nvim_buf_get_mark(bufnr, mark)
    if pos[1] > 0 then
        vim.api.nvim_win_set_cursor(0, pos)
    end
end

--- Delete a mark.
---@param mark string
function Marks:delete(mark)
    assert(#mark == 1 and mark:match('^[a-zA-Z]$'), 'mark must be a-z or A-Z')
    pcall(vim.cmd.delmarks, mark)
    pcall(vim.api.nvim_exec_autocmds, 'User',
        { pattern = 'IDEMarksChanged', data = { mark = mark }, modeline = false })
end

--- Remove all global marks referencing a specific file.
---@param file string # file path to forget
function Marks:forget(file)
    for _, m in ipairs(vim.fn.getmarklist()) do
        local key = m.mark:sub(2, 2)
        if key:match('^[A-Z]$') and m.file == file then
            pcall(vim.api.nvim_del_mark, key)
        end
    end
end

--- Delete all marks in the current buffer.
function Marks:clear()
    pcall(vim.cmd, 'delmarks a-z')
    pcall(vim.api.nvim_exec_autocmds, 'User',
        { pattern = 'IDEMarksChanged', modeline = false })
end

--- Count of marks in the current buffer.
---@return integer
function Marks:count()
    return #self:list()
end

---@return string
function Marks:__tostring()
    return string.format('Marks(%d)', self:count())
end

return Marks
