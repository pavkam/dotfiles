local browser = {}

function browser.setup(opts)
  local sidebar = opts.sidebar
  local picker = sidebar.new{
    ui = opts.ui, viewer = opts.root .. "/viewer.lua",
    status = { id = "browser-picker", app = "rex-browser" },
    label = "🌐 Open URL", ratio = 0.5,
  }

  -- Keep hidden pages attached to their Rex tab so closing the tab also closes them.
  local label = "🌐 Browser"
  local function find_browser(window_id)
    local state = assert(rex.session.view{})
    for _, window in ipairs(state.windows) do
      if window.window_id == window_id then
        for _, layer in ipairs(window.layers) do
          for _, block in ipairs(layer.blocks or {}) do
            local title = block.label or ""
            if (title == "media-browser-rex" or title == label or title:find(label .. " · ", 1, true) == 1)
              and sidebar.is_terminal(block) then return block.block_id, layer end
          end
        end
      end
    end
  end

  local function hide(target, layer)
    if layer.kind == "tiled" then
      if #layer.blocks == 1 then error("Keep another pane open before hiding the browser", 0) end
      layer = assert(rex.session.float_block{ block_id = target, bounds = { 0.5, 0, 0.5, 1 } })
    elseif #layer.blocks > 1 then
      error("Move the browser out of the shared floating layer first", 0)
    end
    return assert(rex.session.set_layer_state{ layer_id = layer.layer_id, state = "minimized" })
  end

  local function run(ctx, toggle, url)
    local source, blocks = sidebar.source(ctx, "Focus a terminal to open the browser")
    local current = picker.find(source, blocks)
    if current then
      if toggle then return picker.close(ctx, source, current) end
      if current == source.block_id then return { block_id = current } end
      return picker.toggle(ctx, source, current)
    end

    local target, layer = find_browser(source.window_id)
    if target and layer.state == "minimized" then
      local result = assert(rex.session.move_block{
        block_id = target, anchor_block_id = source.block_id, direction = "horizontal", side = "after",
      })
      if toggle then return result end
    elseif target and toggle then
      return hide(target, layer)
    end
    return picker.open(ctx, source, {
      label = label, target = target, url = url,
    }, { detail = ctx.server or source.label or "Local" })
  end

  rex.action{
    name = "toggle_browser", title = "Toggle Terminal Browser",
    description = "Show or hide this tab's browser, keeping its pages open",
    keywords = "web browser url localhost",
    run = function(ctx) return run(ctx, true) end,
  }
  rex.action{
    name = "browser_url", title = "Terminal Browser · Open URL",
    description = "Enter a web address or choose a pinned or recent URL",
    keywords = "browser web localhost history bookmarks favorites",
    args = { url = "string?" },
    run = function(ctx, args) return run(ctx, false, args and args.url) end,
  }
  rex.bind(opts.key, "toggle_browser")
  rex.bind(opts.url_key, "browser_url")
end

return browser
