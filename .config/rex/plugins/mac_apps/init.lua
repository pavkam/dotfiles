local mac_apps = {}

function mac_apps.setup(opts)
  local sidebar = opts.sidebar
  local pane = sidebar.new{
    ui = opts.ui, viewer = opts.viewer,
    status = { id = "mac-apps", app = "rex-mac-apps" },
    label = "Mac Apps", ratio = 0.62,
  }
  rex.action{
    name = "open_mac_apps", title = "Mac Apps",
    description = "Control a Mac window or sign in to a remote desktop",
    keywords = "macos screen sharing remote desktop stream window app switcher kitty",
    run = function(ctx)
      local source, blocks = sidebar.source(ctx, "Focus a terminal to open Mac Apps")
      local existing = pane.find(source, blocks)
      if existing then return pane.toggle(ctx, source, existing) end
      return pane.open(ctx, source, {}, { detail = ctx.server or "Local" })
    end,
  }
  rex.bind(opts.key, "open_mac_apps")
end

return mac_apps
