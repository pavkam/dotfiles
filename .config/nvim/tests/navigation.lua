-- Run from the checkout: nvim -i NONE -u .config/nvim/init.lua -l .config/nvim/tests/navigation.lua
local api = vim.api
local function press(keys)
    api.nvim_feedkeys(api.nvim_replace_termcodes(keys, true, false, true), 'mx', false)
end

local function expect(label, actual, expected)
    if not vim.deep_equal(actual, expected) then
        error(('%s: expected %s, got %s'):format(label, vim.inspect(expected), vim.inspect(actual)))
    end
end

local width = api.nvim_win_get_width(0)
local height = api.nvim_win_get_height(0)
local lines = { '    start', string.rep('x', width * 4) }
for i = 3, height * 4 do lines[i] = 'line ' .. i end
api.nvim_buf_set_lines(0, 0, -1, false, lines)
api.nvim_win_set_cursor(0, { 2, 0 })

press('<S-Right><Down>')
expect('vertical arrow keeps Visual mode', vim.fn.mode(), 'v')
expect('anchor stays on the first character', vim.fn.getpos('v'), { 0, 2, 1, 0 })
expect('one wrapped row down', api.nvim_win_get_cursor(0), { 2, width + 1 })
press('<Up>')
expect('one wrapped row up', api.nvim_win_get_cursor(0), { 2, 1 })
press('2<Down>')
expect('count moves by buffer lines', api.nvim_win_get_cursor(0), { 4, 1 })
press('<Left>')
expect('horizontal arrow ends selection', vim.fn.mode(), 'n')

press('3G')
expect('G reaches the end even with a count', api.nvim_win_get_cursor(0), { #lines, #lines[#lines] - 1 })
press('gg')
expect('gg reaches the first column before indentation', api.nvim_win_get_cursor(0), { 1, 0 })
press('3gg2<PageDown>')
expect('counted page uses the window height', vim.fn.line('.'), 3 + 2 * height)
press('v<S-PageUp>')
expect('shift-page keeps the anchor', vim.fn.line('v'), 3 + 2 * height)
expect('shift-page moves one full window', vim.fn.line('.'), 3 + height)
print('Navigation checks passed')
