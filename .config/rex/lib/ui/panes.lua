local ui = ...

-- All child windows use the same terminal options and placement rules.
local function column_anchor(host, id)
  local view, err = host.session.view{}
  if not view then return nil, err end
  for _, window in ipairs(view.windows) do
    local root, found
    for _, layer in ipairs(window.layers) do
      if layer.kind == "tiled" then root = layer.layout end
      for _, block in ipairs(layer.blocks or {}) do
        if block.block_id == id then found = true end
      end
    end
    if found then
      local anchor = root and (root.block_id or (root.split and root.split.split_id))
      if not anchor then return nil, "Open a tiled pane in this tab before opening a sidebar" end
      return anchor
    end
  end
  return nil, "The calling pane is no longer in a Rex tab"
end

function ui.open_pane(host, opts)
  local anchor = opts.anchor or host.block_id
  local cwd = opts.cwd
  if cwd and ui.display(cwd) ~= cwd then cwd = nil end
  local spec = { focus = opts.focus ~= false, layout = { block = {
    flavor = "com.superlogical.terminal.shell", label = ui.display(opts.label),
    options = { cwd = cwd, interactive = opts.interactive, command = assert(opts.command) },
  } } }
  if opts.bounds then
    local listed, err = host.session.list_blocks{}
    for _, block in ipairs(listed and listed.blocks or {}) do
      if block.block_id == anchor and block.window_id then
        spec.window_id, spec.bounds = block.window_id, opts.bounds
        return host.session.new_layer(spec)
      end
    end
    return nil, err or "Cannot find the calling pane's tab"
  end
  local position = opts.position or "below"
  if position == "column" then
    local id, err = column_anchor(host, anchor)
    if not id then return nil, err end
    anchor = id
  end
  spec.anchor_id, spec.side = anchor, "after"
  spec.direction = position == "below" and "vertical" or "horizontal"
  spec.ratio = opts.ratio or (position == "below" and 0.45 or nil)
  return host.session.new_split(spec)
end

-- Capture the entry file once. A callback can live in any sibling module or
-- be tail-called without turning that module into the child viewer.
function ui:viewer_panes(host)
  local viewer = debug.getinfo(2, "S").source:gsub("^@", "")
  local toolkit = self
  local panes = {}
  function panes.command(args)
    return toolkit.relaunch(args, viewer, host)
  end
  function panes.rename(label)
    return host.session.set_block_label{ block_id = host.block_id, label = ui.display(label) }
  end
  function panes.open(label, args, opts)
    local spec = {}
    for k, v in pairs(opts or {}) do spec[k] = v end
    spec.label, spec.command = label, panes.command(args)
    return ui.open_pane(host, spec)
  end
  return panes
end

function ui.focus_pane(host, id, label)
  if label then host.session.set_block_label{ block_id = id, label = label } end
  return host.session.focus_block{ block_id = id }
end

function ui.close_pane(host, id, session)
  return host.call("block.close", { session_id = session or host.session_id, block_id = id })
end

-- Only close a split this control opened. Preserve ownership on inspection
-- or close errors. External closure resets the toggle on the next check.
function ui.pane_toggle(host, open)
  local control = {}
  function control:check()
    if not self.id then return false end
    local listed, err = host.session.list_blocks{}
    if not listed then return false, err or "Cannot check pane" end
    for _, block in ipairs(listed.blocks) do
      if block.block_id == self.id then return false end
    end
    self.id = nil
    return true
  end
  function control:toggle()
    local _, err = self:check()
    if err then return nil, err end
    if self.id then
      local closed, problem = ui.close_pane(host, self.id)
      if not closed then return nil, problem or "Cannot close pane" end
      self.id = nil
    else
      self.id, err = open()
      if err then return nil, err end
    end
    return true
  end
  return control
end

function ui.zoom_action(host)
  return { label = "Zoom / restore", section = "View", run = function(owner)
    local ok, err = host.session.zoom_block{ block_id = host.block_id }
    if not ok then owner:notify(err or "Cannot zoom this pane", "warning") end
  end }
end

-- Preserve the process and keep the hidden pane attached to its own tab.
function ui.hide_pane(host, id, layer)
  if layer.kind == "tiled" then
    if #layer.blocks == 1 then return nil, "Keep another pane open before hiding this pane" end
    local floating, err = host.session.float_block{ block_id = id, bounds = { 0.5, 0, 0.5, 1 } }
    if not floating then return nil, err end
    layer = floating
  elseif #layer.blocks > 1 then
    return nil, "Move this pane out of the shared floating layer first"
  end
  return host.session.set_layer_state{ layer_id = layer.layer_id, state = "minimized" }
end

function ui.restore_pane(host, anchor, id)
  return host.session.move_block{
    block_id = id, anchor_block_id = anchor, direction = "horizontal", side = "after",
  }
end
