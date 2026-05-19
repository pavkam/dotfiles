-- BufferLSP: per-buffer LSP client facade.
-- Accessed via buf:lsp(). Wraps all LSP operations scoped to a specific buffer.
-- The buffer owns its LSP relationship — no singleton needed for buffer-scoped ops.

local BufferLSP = Class('BufferLSP')

---@param bufnr integer
function BufferLSP:init(bufnr)
    self._bufnr = bufnr
end

--- Get all LSP clients attached to this buffer.
---@return vim.lsp.Client[]
function BufferLSP:clients()
    return vim.lsp.get_clients({ bufnr = self._bufnr })
end

--- Check if any LSP client is attached.
---@return boolean
function BufferLSP:is_attached()
    return #self:clients() > 0
end

--- Check if a specific capability is available.
---@param method string # LSP method name
---@return boolean
function BufferLSP:has_capability(method)
    return #vim.lsp.get_clients({ bufnr = self._bufnr, method = method }) > 0
end

--- Check if a specific server is attached.
---@param name string
---@return boolean
function BufferLSP:has_server(name)
    return #vim.lsp.get_clients({ name = name, bufnr = self._bufnr }) > 0
end

--- Get client names.
---@return string[]
function BufferLSP:client_names()
    local names = {}
    for _, c in ipairs(self:clients()) do
        names[#names + 1] = c.name
    end
    return names
end

-- Actions (all scoped to this buffer via nvim_buf_call)
-- Guard: nvim_buf_call crashes on closed/invalid buffer (#988)
local function _in_buf(bufnr, fn)
    if not vim.api.nvim_buf_is_valid(bufnr) then return end
    vim.api.nvim_buf_call(bufnr, fn)
end

function BufferLSP:hover()
    _in_buf(self._bufnr, vim.lsp.buf.hover)
end

function BufferLSP:definition()
    _in_buf(self._bufnr, vim.lsp.buf.definition)
end

function BufferLSP:declaration()
    _in_buf(self._bufnr, vim.lsp.buf.declaration)
end

function BufferLSP:references()
    _in_buf(self._bufnr, vim.lsp.buf.references)
end

function BufferLSP:implementation()
    _in_buf(self._bufnr, vim.lsp.buf.implementation)
end

function BufferLSP:type_definition()
    _in_buf(self._bufnr, vim.lsp.buf.type_definition)
end

function BufferLSP:rename()
    _in_buf(self._bufnr, vim.lsp.buf.rename)
end

function BufferLSP:code_action()
    _in_buf(self._bufnr, vim.lsp.buf.code_action)
end

function BufferLSP:signature_help()
    _in_buf(self._bufnr, vim.lsp.buf.signature_help)
end

function BufferLSP:format(opts)
    opts = opts or {}
    vim.lsp.buf.format({ bufnr = self._bufnr, timeout_ms = opts.timeout_ms or 5000 })
end

-- Document highlights

function BufferLSP:highlight_references()
    _in_buf(self._bufnr, vim.lsp.buf.document_highlight)
end

function BufferLSP:clear_references()
    _in_buf(self._bufnr, vim.lsp.buf.clear_references)
end

-- Feature toggles (per-buffer)

function BufferLSP:enable_inlay_hints(enabled)
    vim.lsp.inlay_hint.enable(enabled, { bufnr = self._bufnr })
end

function BufferLSP:enable_codelens(enabled)
    vim.lsp.codelens.enable(enabled, { bufnr = self._bufnr })
end

function BufferLSP:enable_semantic_tokens(enabled, client_id)
    vim.lsp.semantic_tokens.enable(enabled, { bufnr = self._bufnr, client_id = client_id })
end

function BufferLSP:run_codelens()
    -- Run codelens in the context of self._bufnr (#791)
    vim.api.nvim_buf_call(self._bufnr, function()
        vim.lsp.codelens.run()
    end)
end

--- Enable native LSP completion for this buffer.
---@param client_id integer
---@param opts? { autotrigger?: boolean }
function BufferLSP:enable_completion(client_id, opts)
    opts = opts or {}
    -- Pass all options through so callers can provide convert, autotrigger, etc. (#1178)
    local lsp_opts = vim.tbl_extend('force', { autotrigger = true }, opts)
    vim.lsp.completion.enable(true, client_id, self._bufnr, lsp_opts)
end

--- Trigger the completion popup.
function BufferLSP:trigger_completion()
    vim.lsp.completion.trigger()
end

--- Show diagnostic float for this buffer.
function BufferLSP:show_diagnostic()
    vim.diagnostic.open_float({ bufnr = self._bufnr })
end

--- Apply a list of LSP text edits to this buffer (#1168).
--- Wrapper around vim.lsp.util.apply_text_edits with correct encoding.
---@param edits table[]  # list of TextEdit objects
function BufferLSP:apply_text_edits(edits)
    if not edits or #edits == 0 then return end
    local client = self:clients()[1]
    local encoding = client and client.offset_encoding or 'utf-16'
    local ok, err = pcall(vim.lsp.util.apply_text_edits, edits, self._bufnr, encoding)
    if not ok then
        IDE.ui:debug('apply_text_edits failed: ' .. tostring(err))
    end
end

--- Apply an LSP workspace edit to this buffer (#1168).
---@param edit table  # WorkspaceEdit object from LSP response
function BufferLSP:apply_workspace_edit(edit)
    if not edit then return end
    local client = self:clients()[1]
    local encoding = client and client.offset_encoding or 'utf-16'
    vim.lsp.util.apply_workspace_edit(edit, encoding)
end

--- Build LSP position params for the current cursor in this buffer (#1168).
---@return table # textDocument/position params
function BufferLSP:make_position_params()
    local win = vim.api.nvim_get_current_win()
    local client = self:clients()[1]
    local encoding = client and client.offset_encoding or 'utf-16'
    return vim.lsp.util.make_position_params(win, encoding)
end

---@return string
function BufferLSP:__tostring()
    return string.format('BufferLSP(buf=%d, %d clients)', self._bufnr, #self:clients())
end

return BufferLSP
