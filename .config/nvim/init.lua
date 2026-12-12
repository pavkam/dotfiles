-- Shift starts a Visual selection; releasing Shift on the next motion ends it.
vim.opt.keymodel = { 'startsel', 'stopsel' }
vim.opt.whichwrap:append('<,>,[,]')
vim.opt.virtualedit = 'onemore'
vim.opt.clipboard = 'unnamedplus'

local map = vim.keymap.set

-- Walk wrapped screen rows. A count still addresses whole buffer lines.
-- Leave plain arrows in Visual mode to Neovim's stopsel handling.
map('n', '<Up>', "v:count ? 'k' : 'gk'", { expr = true })
map('n', '<Down>', "v:count ? 'j' : 'gj'", { expr = true })
map({ 'n', 'x' }, 'gg', "v:count ? 'gg' : 'gg0'", { expr = true })
map({ 'n', 'x' }, 'G', 'G$')
map('n', '<M-Left>', '<C-o>', { desc = 'Previous jump' })
map('n', '<M-Right>', '<C-i>', { desc = 'Next jump' })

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
