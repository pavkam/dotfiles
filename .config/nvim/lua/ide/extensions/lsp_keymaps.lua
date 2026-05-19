-- LSP keymaps extension: capability-gated keybindings for LSP features.
-- Uses buffer-centric API: buf:lsp() for all LSP operations.

local Extension = require 'ide.Extension'
local Buffer = require 'ide.Buffer'
local Window = require 'ide.Window'

local LspKeymaps = Class('LspKeymaps', Extension)

function LspKeymaps:init()
    Extension.init(self, 'LspKeymaps')
    self._registered_bufs = {} -- guard against duplicate registration per buffer (#799)
end

--- Rename with post-rename summary and quickfix population.
--- Intercepts the workspace edit to count changes and list affected files.
---@param buf any # Buffer instance
function LspKeymaps:_rename_with_summary(buf)
    local bufnr = buf:id()
    local word = buf:word_under_cursor()

    IDE.ui:input('Rename', function(new_name)
        if not new_name or new_name == '' or new_name == word then return end

        -- Use the same client's encoding for both params AND apply (#781)
        -- Previously: params used utf-16 fallback, apply used utf-8 fallback — mismatch
        local clients = vim.lsp.get_clients({ bufnr = bufnr, method = 'textDocument/rename' })
        local client = clients[1]
        if not client then return end  -- no rename-capable client
        local encoding = client.offset_encoding or 'utf-16'
        local params = vim.lsp.util.make_position_params(bufnr, encoding)
        params.newName = new_name

        -- Use client:request() instead of deprecated vim.lsp.buf_request (#1098).
        -- buf_request broadcasts to all clients; client:request sends to the specific
        -- client whose encoding we captured.
        client:request('textDocument/rename', params, function(err, result)
            if err then
                local msg = err.message or 'unknown error'
                IDE.ui:error('Rename failed: ' .. msg:gsub('^%l', string.upper))
                return
            end
            if not result then return end

            -- Use the SAME encoding captured before the async request (#781)
            vim.lsp.util.apply_workspace_edit(result, encoding)

            -- Collect changes from both response formats
            local changes = {}
            if result.documentChanges then
                for _, change in ipairs(result.documentChanges) do
                    if change.edits then
                        changes[change.textDocument.uri] = change.edits
                    end
                end
            elseif result.changes then
                changes = result.changes
            end

            -- Build notification and quickfix entries
            local file_count = vim.tbl_count(changes)
            local edit_count = 0
            local qf_items = {}
            local summary_lines = { 'Rename changes:' }

            for uri, edits in pairs(changes) do
                edit_count = edit_count + #edits
                local path = vim.uri_to_fname(uri)
                local display = IDE.fs:display_path(path)

                summary_lines[#summary_lines + 1] = string.format('  %d in %s', #edits, display)

                for _, edit in ipairs(edits) do
                    qf_items[#qf_items + 1] = {
                        filename = path,
                        lnum = (edit.range.start.line or 0) + 1,
                        col = (edit.range.start.character or 0) + 1,
                        text = 'Renamed to: ' .. new_name,
                    }
                end
            end

            -- Populate quickfix with all rename locations
            if #qf_items > 0 then
                IDE.quickfix:set(qf_items, { title = 'Rename: ' .. new_name })
            end

            -- Show summary notification
            if file_count > 0 then
                IDE.ui:info(string.format(
                    'Renamed to "%s": %d edit%s across %d file%s',
                    new_name, edit_count, edit_count == 1 and '' or 's',
                    file_count, file_count == 1 and '' or 's'
                ))
            end
        end)
    end, { default = word })
end

function LspKeymaps:_attach(ctx, client, bufnr)
    local buf = Buffer.get(bufnr)
    local Methods = vim.lsp.protocol.Methods

    local function supports(method)
        return client:supports_method(method)
    end

    local function bind(mode, lhs, rhs, cap, desc)
        -- nil cap means no capability check needed (e.g. diagnostics — always available) (#1119)
        if cap == nil or supports(cap) then
            ctx:keymap(mode, lhs, rhs, { buffer = bufnr, desc = desc })
        end
    end

    -- Navigation — all routed through named IDE actions for command palette discovery (#870)
    -- gD now uses Finder:declarations() via lsp.declaration action (#869)
    bind('n', 'gd', 'lsp.definition',       Methods.textDocument_definition,    'Goto definition')
    bind('n', 'gr', 'lsp.references',       Methods.textDocument_references,    'References')
    bind('n', 'gD', 'lsp.declaration',      Methods.textDocument_declaration,   'Goto declaration')
    bind('n', 'gI', 'lsp.implementation',   Methods.textDocument_implementation,'Goto implementation')
    bind('n', 'gy', 'lsp.typeDefinition',   Methods.textDocument_typeDefinition,'Goto type definition')
    bind('n', 'gp', 'lsp.peekDefinition',   Methods.textDocument_definition,    'Peek definition')

    -- Info
    bind('n', 'K', function() buf:lsp():hover() end, Methods.textDocument_hover, 'Hover')
    -- Diagnostic float needs no capability check — vim.diagnostic is always available.
    -- publishDiagnostics is a server→client notification, not a queryable capability (#795).
    bind('n', '<C-k>', function() buf:lsp():show_diagnostic() end, nil, 'Line diagnostics')
    bind('n', 'gK', function() buf:lsp():signature_help() end, Methods.textDocument_signatureHelp, 'Signature help')
    bind('n', 'gl', function() buf:lsp():run_codelens() end, Methods.textDocument_codeLens, 'Run CodeLens')

    -- Actions
    bind('n', '<M-CR>', function() buf:lsp():code_action() end, Methods.textDocument_codeAction, 'Code actions')
    bind('v', '<M-CR>', function() buf:lsp():code_action() end, Methods.textDocument_codeAction, 'Code actions')

    -- Rename: LSP rename on identifiers (with summary), text replace on other nodes.
    -- F2 matches the shortcut shown in main_menu; C-r is the alternate binding (#871).
    local ext = self
    if supports(Methods.textDocument_rename) then
        local rename_fn = function()
            if buf:ast():node_category() == 'identifier' then
                ext:_rename_with_summary(buf)
            else
                IDE.keys:feed(IDE.text:rename_expression())
            end
        end
        ctx:keymap('n', '<F2>', rename_fn, { buffer = bufnr, desc = 'Rename' })
        ctx:keymap('n', '<C-r>', rename_fn, { buffer = bufnr, desc = 'Rename' })
    end

    -- Document highlight with * and # navigation
    if supports(Methods.textDocument_documentHighlight) then
        ctx:keymap('n', '*', function()
            if not IDE.lsp:jump_reference(1) then Window.current():exec_normal('*') end
        end, { buffer = bufnr, desc = 'Next occurrence' })
        ctx:keymap('n', '#', function()
            if not IDE.lsp:jump_reference(-1) then Window.current():exec_normal('#') end
        end, { buffer = bufnr, desc = 'Prev occurrence' })

        ctx:hook({ 'CursorHold', 'CursorHoldI' }, function()
            buf:lsp():clear_references()
            buf:lsp():highlight_references()
        end, { buffer = bufnr, desc = 'Document highlight' })

        ctx:hook({ 'CursorMoved', 'CursorMovedI', 'BufLeave' }, function()
            buf:lsp():clear_references()
        end, { buffer = bufnr, desc = 'Clear highlight refs' })
    end

    -- Per-buffer feature toggles
    if supports(Methods.textDocument_codeLens) and IDE.config:is_enabled('code_lens_enabled') then
        buf:lsp():enable_codelens(true)
    end

    if supports(Methods.textDocument_inlayHint) then
        buf:lsp():enable_inlay_hints(IDE.config:is_enabled('inlay_hint_enabled'))
    end

    if supports(Methods.textDocument_semanticTokens_full)
        or supports(Methods.textDocument_semanticTokens_full_delta)
        or supports(Methods.textDocument_semanticTokens_range) then
        -- Disable semantic tokens synchronously — no Timer.defer (#1005).
        -- A 100ms defer created a race where another extension or user toggle could
        -- enable tokens within the window, then this deferred call disabled them.
        if not IDE.config:is_enabled('semantic_tokens_enabled') then
            buf:lsp():enable_semantic_tokens(false, client.id)
        end
    end
end

--- Find a visible LSP hover/signature float and scroll it by `delta` lines.
--- Uses IDE Window/Buffer abstractions for float detection and cursor control.


function LspKeymaps:on_register(ctx)
    local ext = self

    ctx:hook('LspAttach', function(evt)
        -- Run _attach() for every client — it is idempotent (#986).
        -- The old guard (only first client) meant second clients' capabilities
        -- (e.g. eslint's codeAction, tsserver's definition) were never registered.
        -- vim.keymap.set() is safe to call multiple times for the same lhs — it
        -- just replaces the existing mapping. _registered_bufs now tracks client IDs
        -- to avoid re-running _attach for the exact same client (e.g. LSP restart).
        local client = IDE.lsp:client_by_id(evt.data.client_id)
        if not client then return end
        local key = evt.buf .. ':' .. evt.data.client_id
        if ext._registered_bufs[key] then return end
        ext._registered_bufs[key] = true
        ext:_attach(ctx, client, evt.buf)
    end, { desc = 'Attach LSP keymaps (per client)' })

    ctx:hook('BufDelete', function(evt)
        -- Clean up all client entries for this buffer
        for key in pairs(ext._registered_bufs) do
            if key:match('^' .. evt.buf .. ':') then
                ext._registered_bufs[key] = nil
            end
        end
    end, { desc = 'Clean up LSP keymap registration tracker' })
end

return LspKeymaps
