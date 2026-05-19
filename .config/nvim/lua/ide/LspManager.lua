-- LspManager: manages all LSP servers as objects.
-- Wraps vim.lsp.config/enable with server registration, capability
-- merging, and attach/detach events.
--
-- Events: 'attach', 'detach'

local EventEmitter = require 'ide.EventEmitter'
local LspServer = require 'ide.LspServer'

local LspManager = Class('LspManager')
Class.include(LspManager, EventEmitter)

function LspManager:init()
    self._servers = {} ---@type table<string, LspServer>
    self._capabilities = nil ---@type table|nil
end

--- Set global capabilities (merged with each server's config).
---@param caps table
---@return LspManager
function LspManager:set_capabilities(caps)
    self._capabilities = caps
    vim.lsp.config('*', {
        capabilities = vim.deepcopy(caps),
        root_markers = { '.git' },
    })
    return self
end

--- Register a server. Does NOT enable it yet.
---@param name string
---@param config table|nil
---@return LspServer
function LspManager:register(name, config)
    local server = LspServer(name, config)
    self._servers[name] = server
    return server
end

--- Register and immediately enable a server.
---@param name string
---@param config table|nil
---@return LspServer
function LspManager:add(name, config)
    return self:register(name, config):enable()
end

--- Get a registered server by name.
---@param name string
---@return LspServer|nil
function LspManager:get(name)
    return self._servers[name]
end

--- Enable all registered servers.
function LspManager:enable_all()
    local names = {}
    for name, server in pairs(self._servers) do
        if next(server._config) then
            vim.lsp.config(name, server._config)
        end
        table.insert(names, name)
        server._enabled = true
    end
    if #names > 0 then
        vim.lsp.enable(names)
    end
end

--- All registered server names.
---@return string[]
function LspManager:server_names()
    return vim.tbl_keys(self._servers)
end

--- All active servers (have running clients).
---@return LspServer[]
function LspManager:active()
    local result = {}
    for _, server in pairs(self._servers) do
        if server:is_active() then
            table.insert(result, server)
        end
    end
    return result
end

--- All clients attached to a buffer.
---@param bufnr integer
---@return vim.lsp.Client[]
function LspManager:clients_for_buffer(bufnr)
    return vim.lsp.get_clients { bufnr = bufnr }
end

--- Configure global diagnostic display (#1039).
--- LSP diagnostic sign priority must be above git signs (10) and mark signs (12).
--- Using priority 20 ensures: marks(12) < git_signs(10)... wait, marks>git. Use 50.
--- Priority order: git_signs=10, marks=12, diagnostics=50 (clearly distinct).
function LspManager:_configure_diagnostics()
    vim.diagnostic.config({
        signs = {
            priority = 50,  -- above git_signs(10) and mark_signs(12)
            text = {
                [vim.diagnostic.severity.ERROR] = '',
                [vim.diagnostic.severity.WARN]  = '',
                [vim.diagnostic.severity.INFO]  = '',
                [vim.diagnostic.severity.HINT]  = '󰌵',
            },
        },
        underline = true,
        virtual_text = false,  -- IDE uses float on demand instead
        update_in_insert = false,
        float = { border = 'rounded', source = true },
    })
end

--- Wire autocommands for LSP lifecycle events.
function LspManager:_wire_events()
    -- Deduplicate IDELspReady: track 'client_id:bufnr' keys that have already fired (#1089).
    -- Buffer re-attach (e.g. :e) triggers LspAttach again, starting a new polling loop.
    local _lsp_ready_sent = {}
    vim.api.nvim_create_autocmd('LspDetach', {
        callback = function(args)
            -- Remove dedup entry when client detaches so re-attach can fire again
            local key = args.data.client_id .. ':' .. args.buf
            _lsp_ready_sent[key] = nil
        end,
    })

    vim.api.nvim_create_autocmd('LspAttach', {
        callback = function(args)
            local client = vim.lsp.get_client_by_id(args.data.client_id)
            if not client then return end
            local server = self._servers[client.name]
            if server then server:emit('attach', client, args.buf) end
            self:emit('attach', client, args.buf)
            -- Fire IDELspAttached User autocmd (#991)
            pcall(vim.api.nvim_exec_autocmds, 'User', {
                pattern = 'IDELspAttached',
                data = { client_id = args.data.client_id, buf = args.buf,
                         name = client.name },
                modeline = false,
            })
            -- Fire IDELspReady once the client is initialized (#903, #911)
            -- LspAttach fires before the initialized handshake completes.
            -- Defer and poll until client.initialized is true (max 5s).
            local Timer = require 'ide.Timer'
            local attempt = 0
            local client_id = args.data.client_id
            local ready_key = client_id .. ':' .. args.buf
            local function check_ready()
                attempt = attempt + 1
                local c = vim.lsp.get_client_by_id(client_id)
                -- Guard: client may have detached during the 5s polling window (#1163).
                if not c then return end
                local still_attached = vim.tbl_contains(
                    vim.lsp.get_clients({ bufnr = args.buf }), c)
                if not still_attached then return end
                -- Guard: only fire IDELspReady once per client:buffer pair (#1089).
                if _lsp_ready_sent[ready_key] then return end
                if c and c.initialized then
                    _lsp_ready_sent[ready_key] = true
                    pcall(vim.api.nvim_exec_autocmds, 'User', {
                        pattern = 'IDELspReady',
                        data = { client_id = client_id, buf = args.buf, name = c.name },
                        modeline = false,
                    })
                elseif attempt < 50 then
                    Timer.delay(100, check_ready)
                else
                    -- Timed out after 5 seconds — emit debug notification so it's visible (#985).
                    local c = vim.lsp.get_client_by_id(args.data.client_id)
                    local name = c and c.name or tostring(args.data.client_id)
                    IDE.ui:debug('IDELspReady timeout: ' .. name .. ' did not initialize in 5s')
                end
            end
            Timer.delay(50, check_ready)
        end,
    })

    -- Fire IDELspProgress when LSP servers send progress notifications (#903)
    vim.api.nvim_create_autocmd('LspProgress', {
        callback = function(args)
            pcall(vim.api.nvim_exec_autocmds, 'User', {
                pattern = 'IDELspProgress',
                data = args.data,
                modeline = false,
            })
        end,
    })

    vim.api.nvim_create_autocmd('LspDetach', {
        callback = function(args)
            local client = vim.lsp.get_client_by_id(args.data.client_id)
            if client then
                local server = self._servers[client.name]
                if server then server:emit('detach', client, args.buf) end
                self:emit('detach', client, args.buf)
                -- Fire IDELspDetached User autocmd (#991)
                pcall(vim.api.nvim_exec_autocmds, 'User', {
                    pattern = 'IDELspDetached',
                    data = { client_id = args.data.client_id, buf = args.buf,
                             name = client.name },
                    modeline = false,
                })
                -- Clear this client's diagnostics for the buffer when it detaches (#992).
                -- Without this, ghost diagnostics persist if the client stops without the
                -- buffer being deleted (e.g., :LspStop, server crash).
                local ns = vim.lsp.diagnostic.get_namespace(args.data.client_id)
                if ns and vim.api.nvim_buf_is_valid(args.buf) then
                    pcall(vim.diagnostic.reset, ns, args.buf)
                end
            end
        end,
    })

    -- Clear LSP diagnostics when a buffer is closed (#797).
    -- Without this, ghost diagnostics linger in the quickfix list after the buffer is gone.
    vim.api.nvim_create_autocmd({ 'BufDelete', 'BufWipeout' }, {
        callback = function(args)
            pcall(vim.diagnostic.reset, nil, args.buf)
        end,
    })
end

--- Iterator over all registered servers.
---@return fun(): string|nil, LspServer|nil
function LspManager:iter()
    return pairs(self._servers)
end

-- LSP actions — wraps vim.lsp.buf.* into clean methods

function LspManager:go_to_definition()
    vim.lsp.buf.definition()
end

function LspManager:rename()
    vim.lsp.buf.rename()
end

function LspManager:code_action()
    vim.lsp.buf.code_action()
end

function LspManager:hover()
    vim.lsp.buf.hover()
end

function LspManager:signature_help()
    vim.lsp.buf.signature_help()
end

--- Go to declaration.
function LspManager:declaration()
    vim.lsp.buf.declaration()
end

--- Run code lens on current line.
function LspManager:run_codelens()
    vim.lsp.codelens.run()
end

--- Highlight references of symbol under cursor.
function LspManager:highlight_references()
    vim.lsp.buf.document_highlight()
end

--- Clear reference highlights.
function LspManager:clear_references()
    vim.lsp.buf.clear_references()
end

--- Jump to the next/prev occurrence of the highlighted token under cursor.
---@param direction integer # 1 for next, -1 for prev
--- Navigate to the next/previous document highlight reference (#1092).
--- Fully async — no vim.wait spinning. Jump happens in the LSP callback via vim.schedule.
---@return boolean # always returns false synchronously; jump is async
function LspManager:jump_reference(direction)
    local forward = direction > 0
    local Window = require 'ide.Window'
    local win = Window.current()
    -- Capture win_id and cursor at request time — may change by callback time.
    local win_id = win:id()
    local buf_id = vim.api.nvim_win_get_buf(win_id)
    local cursor = win:cursor()
    local cur_row, cur_col = cursor.row - 1, cursor.col - 1

    local clients = vim.lsp.get_clients({ bufnr = buf_id })
    if not clients or #clients == 0 then return false end

    local encoding = clients[1].offset_encoding
    local params = vim.lsp.util.make_position_params(win_id, encoding)

    vim.lsp.buf_request(buf_id,
        vim.lsp.protocol.Methods.textDocument_documentHighlight,
        params,
        function(err, result)
            if err or not result or #result == 0 then return end
            local highlights = {}
            for _, h in ipairs(result) do
                highlights[#highlights + 1] = h.range
            end
            table.sort(highlights, function(a, b)
                return a.start.line < b.start.line
                    or (a.start.line == b.start.line and a.start.character < b.start.character)
            end)
            -- Jump in vim.schedule so we're back on the event loop, not in the callback (#1092)
            vim.schedule(function()
                local w = Window.get(win_id)
                if not w or not w:is_valid() then return end
                for i, range in ipairs(highlights) do
                    if range.start.line == cur_row
                        and range.start.character <= cur_col
                        and range['end'].character >= cur_col then
                        local target
                        if forward then
                            target = highlights[i < #highlights and i + 1 or 1]
                        else
                            target = highlights[i > 1 and i - 1 or #highlights]
                        end
                        if target then
                            local Position = require 'ide.Position'
                            w:set_cursor(Position(target.start.line + 1, target.start.character + 1))
                        end
                        return
                    end
                end
            end)
        end)
    return false
end

function LspManager:show_diagnostic()
    vim.diagnostic.open_float()
end

--- Get an LSP client by id.
---@param id integer
---@return vim.lsp.Client|nil
function LspManager:client_by_id(id)
    return vim.lsp.get_client_by_id(id)
end

--- Get all LSP clients matching a server name.
---@param name string
---@return vim.lsp.Client[]
function LspManager:clients_by_name(name)
    return vim.lsp.get_clients({ name = name })
end

--- Enable/disable inlay hints.
---@param enabled boolean
---@param opts { bufnr?: integer }|nil
function LspManager:enable_inlay_hints(enabled, opts)
    vim.lsp.inlay_hint.enable(enabled, opts and { bufnr = opts.bufnr } or nil)
end

--- Enable/disable codelens.
---@param enabled boolean
---@param opts { bufnr?: integer }|nil
function LspManager:enable_codelens(enabled, opts)
    vim.lsp.codelens.enable(enabled, opts and { bufnr = opts.bufnr } or nil)
end

--- Enable/disable semantic tokens.
---@param enabled boolean
---@param opts { bufnr?: integer, client_id?: integer }|nil
function LspManager:enable_semantic_tokens(enabled, opts)
    if opts and (opts.bufnr or opts.client_id) then
        vim.lsp.semantic_tokens.enable(enabled, { bufnr = opts.bufnr, client_id = opts.client_id })
    else
        for _, client in ipairs(vim.lsp.get_clients()) do
            vim.lsp.semantic_tokens.enable(enabled, { bufnr = 0, client_id = client.id })
        end
    end
end

function LspManager:enable_diagnostics(enabled)
    vim.diagnostic.enable(enabled)
end

--- Notify all LSP clients that a file was renamed.
---@param old_path string
---@param new_path string
function LspManager:notify_file_renamed(old_path, new_path)
    local method = 'workspace/willRenameFiles'
    -- Use async client:request() instead of blocking request_sync (#1101).
    -- File rename can happen while many files are open — blocking 1s per client
    -- would freeze the editor (N clients × 1s).
    for _, client in ipairs(vim.lsp.get_clients({ method = method })) do
        local params = {
            files = {{
                oldUri = vim.uri_from_fname(old_path),
                newUri = vim.uri_from_fname(new_path),
            }},
        }
        local enc = client.offset_encoding or 'utf-16'
        client:request(method, params, function(err, result)
            if not err and result then
                vim.schedule(function()
                    vim.lsp.util.apply_workspace_edit(result, enc)
                end)
            end
        end)
    end
end

--- Check if a buffer has a specific LSP capability.
---@param bufnr integer|nil # buffer (nil for current)
---@param method string # LSP method name
---@return boolean
function LspManager:buffer_has_capability(bufnr, method)
    bufnr = bufnr or vim.api.nvim_get_current_buf()
    return #vim.lsp.get_clients({ bufnr = bufnr, method = method }) > 0
end

--- Register a callback for LspAttach events.
---@param callback fun(client: vim.lsp.Client, bufnr: integer)
function LspManager:on_attach(callback)
    local id = vim.api.nvim_create_autocmd('LspAttach', {
        callback = function(evt)
            local client = vim.lsp.get_client_by_id(evt.data.client_id)
            if client then callback(client, evt.buf) end
        end,
    })
    return function() pcall(vim.api.nvim_del_autocmd, id) end
end

--- Get LSP workspace roots for a buffer.
---@param bufnr integer|nil
---@return string[]
function LspManager:roots(bufnr)
    bufnr = bufnr or vim.api.nvim_get_current_buf()
    local roots = {}
    for _, client in ipairs(vim.lsp.get_clients({ bufnr = bufnr })) do
        local ws = client.config.workspace_folders
        local paths = ws and vim.iter(ws):map(function(w) return vim.uri_to_fname(w.uri) end):totable()
            or client.config.root_dir and { client.config.root_dir }
            or {}
        for _, p in ipairs(paths) do
            local r = vim.uv.fs_realpath(p)
            if r and not vim.tbl_contains(roots, r) then
                roots[#roots + 1] = r
            end
        end
    end
    return roots
end

---@return string
function LspManager:__tostring()
    local active = #self:active()
    local total = vim.tbl_count(self._servers)
    return string.format('LspManager(%d/%d active)', active, total)
end

return LspManager
