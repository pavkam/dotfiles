-- Shift starts a Visual selection. The vertical mappings below extend it.
vim.opt.keymodel = { 'startsel', 'stopsel' }
vim.opt.whichwrap:append('<,>,[,]')
vim.opt.virtualedit = 'onemore'
vim.opt.clipboard = 'unnamedplus'

local map = vim.keymap.set

-- Walk wrapped screen rows, including within a selection. Counts use buffer lines.
for _, key in ipairs({ '<Up>', 'k' }) do
    map({ 'n', 'x' }, key, "v:count ? 'k' : 'gk'", { expr = true })
end
for _, key in ipairs({ '<Down>', 'j' }) do
    map({ 'n', 'x' }, key, "v:count ? 'j' : 'gj'", { expr = true })
end
map({ 'n', 'x' }, 'gg', "v:count ? 'gg' : 'gg0'", { expr = true })
map({ 'n', 'x' }, 'G', function() vim.cmd('normal! G$') end)
map('n', '<M-Left>', '<C-o>', { desc = 'Previous jump' })
map('n', '<M-Right>', '<C-i>', { desc = 'Next jump' })
map('n', '<M-[>', '<C-o>', { desc = 'Previous jump' })
map('n', '<M-]>', '<C-i>', { desc = 'Next jump' })

map('n', '<C-g>', function()
    if vim.bo.buftype ~= '' then return end
    local last = vim.api.nvim_buf_line_count(0)
    local prompt = ('Go to line (1-%d): '):format(last)
    vim.ui.input({ prompt = prompt, default = tostring(vim.fn.line('.')) }, function(input)
        local line = tonumber(input)
        if line and line % 1 == 0 and line >= 1 and line <= last then
            vim.api.nvim_win_set_cursor(0, { line, 0 })
            vim.cmd('normal! zz')
        end
    end)
end, { desc = 'Go to line' })

-- n always searches forward and N backward, including after a ? search.
map('n', 'n', "v:searchforward ? 'nzv' : 'Nzv'", { expr = true })
map('n', 'N', "v:searchforward ? 'Nzv' : 'nzv'", { expr = true })
map({ 'x', 'o' }, 'n', "v:searchforward ? 'n' : 'N'", { expr = true })
map({ 'x', 'o' }, 'N', "v:searchforward ? 'N' : 'n'", { expr = true })

-- Browse command completions vertically; resume editing the match horizontally.
for arrow, completion in pairs({
    ['<Up>'] = '<C-p>', ['<Down>'] = '<C-n>',
    ['<Left>'] = '<Space><BS><Left>', ['<Right>'] = '<Space><BS><Right>',
}) do
    map('c', arrow, function()
        if vim.fn.wildmenumode() == 1 then return completion end
        return arrow
    end, { expr = true })
end

local function page(direction)
    return function()
        local lines = vim.api.nvim_win_get_height(0) * vim.v.count1
        vim.cmd('normal! ' .. lines .. direction .. 'zz')
    end
end
map({ 'n', 'i' }, '<PageUp>', page('k'))
map({ 'n', 'i' }, '<PageDown>', page('j'))
map('x', '<S-PageUp>', page('k'))
map('x', '<S-PageDown>', page('j'))

map('n', '<Bslash>', 'viw', { desc = 'Select word' })
map('n', '<M-a>', 'ggVG', { desc = 'Select all' })
map('n', '<Tab>', '>>')
map('n', '<S-Tab>', '<<')
map('i', '<Tab>', function()
    local line = vim.api.nvim_get_current_line()
    local col = vim.api.nvim_win_get_cursor(0)[2]
    if line:sub(1, col):match('^%s*$') and line:sub(col + 1):match('%S') then
        return '<C-t>'
    end
    return '<Tab>'
end, { expr = true })
map('i', '<S-Tab>', '<C-d>')
map('x', '<Tab>', '>gv')
map('x', '<S-Tab>', '<gv')
map('x', '>', '>gv')
map('x', '<', '<gv')
map('x', 'J', ":move '>+1<CR>gv=gv")
map('x', 'K', ":move '<-2<CR>gv=gv")

map('x', '<BS>', 'd')
map('x', '<M-x>', 'd')
map('n', '<M-x>', 'dd')
map('i', '<C-BS>', '<C-w>')
for _, key in ipairs({ 'c', 'C' }) do
    map({ 'n', 'x' }, key, '"_' .. key)
end
map('n', 'x', '"_x')
map('n', '<Del>', '"_x')
map('x', 'p', 'P', { desc = 'Paste and keep the copied text' })
map('x', 'P', 'p', { desc = 'Paste and yank the replaced text' })

map('n', '<F12>', 'i')
map('i', '<F12>', '<Esc>')
map('n', '<M-s>', '<Cmd>write<CR>')
map('n', '<C-s>', '<Cmd>write<CR>')
map('i', '<C-s>', '<Esc><Cmd>write<CR>')
map('n', '<C-z>', 'u')
map('n', '<C-y>', '<C-r>')
map('n', 'U', '<C-r>')
