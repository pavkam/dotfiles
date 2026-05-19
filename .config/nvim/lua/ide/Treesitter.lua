-- Treesitter: syntax tree abstraction.
-- Wraps vim.treesitter into a clean API for node inspection,
-- scope detection, and text extraction.

local Treesitter = Class('Treesitter')

function Treesitter:init() end

--- Get the treesitter node at the cursor (or a position).
---@param opts { bufnr?: integer, pos?: integer[] }|nil
---@return TSNode|nil
function Treesitter:node_at_cursor(opts)
    opts = opts or {}
    local ok, node = pcall(vim.treesitter.get_node, {
        bufnr = opts.bufnr or 0,
        pos = opts.pos,
    })
    if not ok then
        IDE.ui:debug('Treesitter get_node failed: ' .. tostring(node))
    end
    return ok and node or nil
end

--- Get the type of the node at cursor.
---@return string|nil
function Treesitter:node_type(opts)
    local node = self:node_at_cursor(opts)
    return node and node:type() or nil
end

--- Get the text of the node at cursor.
---@param opts { bufnr?: integer }|nil
---@return string|nil
function Treesitter:node_text(opts)
    opts = opts or {}
    local node = self:node_at_cursor(opts)
    if not node then return nil end
    -- pcall guards against stale tree after rapid edits (#726)
    local ok, text = pcall(vim.treesitter.get_node_text, node, opts.bufnr or 0)
    return ok and text or nil
end

--- Get the text of a specific treesitter node (#726).
---@param node TSNode
---@param bufnr integer|nil # buffer number (default 0)
---@return string|nil
function Treesitter:text_of(node, bufnr)
    -- pcall guards against stale tree — nodes become invalid after edits without re-parse
    local ok, text = pcall(vim.treesitter.get_node_text, node, bufnr or 0)
    return ok and text or nil
end

--- Detect what kind of syntax context the cursor is in.
---@param opts { bufnr?: integer }|nil
---@return 'identifier'|'comment'|'string'|'jsx'|'keyword'|nil
function Treesitter:context(opts)
    local node = self:node_at_cursor(opts)
    if not node then return nil end

    local ntype = node:type()

    if ntype:match('^jsx_') then return 'jsx' end

    local ident_types = {
        identifier = true, field_identifier = true, type_identifier = true,
        property_identifier = true, shorthand_property_identifier = true,
    }
    if ident_types[ntype] then return 'identifier' end

    -- Walk parents for comment/string context
    local current = node
    while current do
        local t = current:type()
        if t == 'comment' or t == 'line_comment' or t == 'block_comment' then
            return 'comment'
        end
        if t == 'string' or t == 'string_content' or t == 'template_string' then
            return 'string'
        end
        current = current:parent()
    end

    return nil
end

--- Get the enclosing scope chain (function, class, method names).
---@param opts { bufnr?: integer }|nil
---@return string[] # ordered from outermost to innermost
function Treesitter:scope_chain(opts)
    opts = opts or {}
    local node = self:node_at_cursor(opts)
    if not node then return {} end

    local scope_types = {
        function_declaration = true, method_declaration = true,
        method_definition = true, function_definition = true,
        arrow_function = true, class_definition = true,
        class_declaration = true, type_declaration = true,
        type_spec = true, interface_declaration = true,
    }

    local parts = {}
    local current = node
    while current do
        if scope_types[current:type()] then
            local name_node = current:field('name')[1]
            if name_node then
                -- pcall guards against stale tree (#726)
                local ok, name = pcall(vim.treesitter.get_node_text, name_node, opts.bufnr or 0)
                if ok and name then parts[#parts + 1] = name end
            end
        end
        current = current:parent()
    end

    -- Reverse to get outermost first
    local result = {}
    for i = #parts, 1, -1 do
        result[#result + 1] = parts[i]
    end
    return result
end

--- Get the enclosing scope as a formatted breadcrumb string.
---@param opts { bufnr?: integer, separator?: string }|nil
---@return string
function Treesitter:breadcrumb(opts)
    opts = opts or {}
    local chain = self:scope_chain(opts)
    return table.concat(chain, opts.separator or ' › ')
end

--- Check if the parser is available for a language in a specific buffer (#724).
--- Previously always used current buffer — useless for background buffer checks.
---@param lang string|nil # language (defaults to buffer's filetype)
---@param bufnr? integer # buffer to check (defaults to current buffer)
---@return boolean
function Treesitter:has_parser(lang, bufnr)
    bufnr = bufnr or vim.api.nvim_get_current_buf()
    local ok = pcall(vim.treesitter.get_parser, bufnr, lang)
    return ok
end

--- Start treesitter highlighting for a buffer.
---@param bufnr integer|nil
---@param lang string|nil
function Treesitter:start(bufnr, lang)
    local ok, err = pcall(vim.treesitter.start, bufnr or 0, lang)
    if not ok then
        IDE.ui:debug('Treesitter start failed for ' .. (lang or 'auto') .. ': ' .. tostring(err))
    end
end

--- Ensure treesitter highlighting is active for a buffer.
--- Only starts highlighting for valid, normal file buffers that have a filetype.
---@param bufnr integer
function Treesitter:ensure_started(bufnr)
    if not vim.api.nvim_buf_is_valid(bufnr) then return end
    local bt = vim.bo[bufnr].buftype
    if bt ~= '' then return end
    local ft = vim.bo[bufnr].filetype
    if not ft or ft == '' then return end
    pcall(vim.treesitter.start, bufnr)
    -- Retry after a short delay — parser may be lazy-loaded and not ready yet.
    -- Emit IDETreesitterReady after retry so reactive consumers know parsing is available (#1084).
    local Timer = require 'ide.Timer'
    Timer.delay(50, function()
        if not vim.api.nvim_buf_is_valid(bufnr) then return end
        pcall(vim.treesitter.start, bufnr)
        pcall(vim.api.nvim_exec_autocmds, 'User',
            { pattern = 'IDETreesitterReady', data = { buf = bufnr, ft = ft }, modeline = false })
    end)
end

--- Stop treesitter highlighting for a buffer.
---@param bufnr integer|nil
function Treesitter:stop(bufnr)
    pcall(vim.treesitter.stop, bufnr or 0)
end

--- Get the range of the enclosing scope node at a position.
--- Returns the start and end rows (0-indexed) of the nearest scope-like node.
---@param bufnr integer
---@param row integer # 0-indexed
---@return integer?, integer? # scope start, scope end (0-indexed)
function Treesitter:scope_range(bufnr, row)
    local ok, node = pcall(vim.treesitter.get_node, { bufnr = bufnr, pos = { row, 0 } })
    if not ok or not node then return nil, nil end

    local scope_types = {
        'function_definition', 'function_declaration', 'method_definition',
        'method_declaration', 'arrow_function', 'if_statement', 'if_expression',
        'for_statement', 'for_in_statement', 'while_statement', 'do_statement',
        'switch_statement', 'match_expression', 'try_statement',
        'class_definition', 'class_declaration', 'struct_type',
        'block', 'chunk', 'table_constructor', 'arguments',
        'func_literal', 'function_item',
        'jsx_element', 'jsx_self_closing_element',
    }

    while node do
        if vim.tbl_contains(scope_types, node:type()) then
            local sr, _, er, _ = node:range()
            if er > sr then return sr, er end
        end
        node = node:parent()
    end
    return nil, nil
end

--- Get a parser for a buffer.
---@param bufnr integer
---@return TSParser|nil
function Treesitter:get_parser(bufnr)
    local ok, parser = pcall(vim.treesitter.get_parser, bufnr)
    if not ok then
        IDE.ui:debug('Treesitter get_parser failed for buffer ' .. bufnr .. ': ' .. tostring(parser))
    end
    return ok and parser or nil
end

--- Get a treesitter query for a language.
---@param lang string
---@param query_name string # e.g. 'textobjects', 'highlights'
---@return vim.treesitter.Query|nil
function Treesitter:query(lang, query_name)
    local ok, query = pcall(vim.treesitter.query.get, lang, query_name)
    if not ok then
        IDE.ui:debug('Treesitter query.get failed for ' .. lang .. '/' .. query_name .. ': ' .. tostring(query))
    end
    return ok and query or nil
end

---@return string
function Treesitter:__tostring()
    return 'Treesitter()'
end

return Treesitter
