-- Debug keymaps extension: DAP keybindings and language configurator registration.
-- Replaces legacy debugging.lua.

local Extension = require 'ide.Extension'

local DebugKeymaps = Class('DebugKeymaps', Extension)

function DebugKeymaps:init()
    Extension.init(self, 'DebugKeymaps')
end

function DebugKeymaps:on_register(ctx)
    -- Register language debug configurators
    local function safe_require(mod)
        return function() require(mod)() end
    end

    IDE.debug:register('go', safe_require('ide.extensions.debug_configs.go'))
    IDE.debug:register('python', safe_require('ide.extensions.debug_configs.python'))
    IDE.debug:register({ 'javascript', 'typescript', 'javascriptreact', 'typescriptreact' }, safe_require('ide.extensions.debug_configs.js'))

    -- Key group
    if IDE.keys and IDE.keys.group then
        IDE.keys:group('<leader>d', { desc = 'Debugger', mode = { 'n', 'v' } })
    end

    -- Debug keymaps (action names enable command palette discovery)
    ctx:keymap('n', '<leader>dc', 'debug.continue', { desc = 'Continue/Start debugging' })
    ctx:keymap('n', '<leader>ds', 'debug.stop', { desc = 'Stop debugging' })
    ctx:keymap('n', '<leader>db', 'debug.toggleBreakpoint', { desc = 'Toggle breakpoint' })
    ctx:keymap('n', '<leader>dB', 'debug.conditionalBreakpoint', { desc = 'Conditional breakpoint' })
    ctx:keymap('n', '<leader>do', 'debug.stepOver', { desc = 'Step over' })
    ctx:keymap('n', '<leader>di', 'debug.stepInto', { desc = 'Step into' })
    ctx:keymap('n', '<leader>dO', 'debug.stepOut', { desc = 'Step out' })
    ctx:keymap('n', '<leader>du', 'debug.toggleUI', { desc = 'Toggle DAP UI' })
    ctx:keymap('n', '<leader>dC', 'debug.runToCursor', { desc = 'Run to cursor' })
    ctx:keymap('n', '<leader>dg', 'debug.gotoLine', { desc = 'Go to line (no execute)' })
    ctx:keymap('n', '<leader>dj', 'debug.frameDown', { desc = 'Stack frame down' })
    ctx:keymap('n', '<leader>dk', 'debug.frameUp', { desc = 'Stack frame up' })
    ctx:keymap('n', '<leader>dl', 'debug.runLast', { desc = 'Run last' })
    ctx:keymap('n', '<leader>dP', 'debug.pause', { desc = 'Pause' })
    ctx:keymap('n', '<leader>dR', 'debug.toggleRepl', { desc = 'Toggle REPL' })
    ctx:keymap('n', '<leader>dQ', 'debug.terminate', { desc = 'Terminate' })
    ctx:keymap('n', '<leader>dw', 'debug.inspectSymbol', { desc = 'Inspect symbol' })
    ctx:keymap({ 'n', 'v' }, '<leader>de', 'debug.eval', { desc = 'Evaluate expression' })
end

return DebugKeymaps
