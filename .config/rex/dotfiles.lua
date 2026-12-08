-- Keep Cmd+K for Rex's session picker.
rex.unbind("shift+cmd+p", "client.palette.toggle")
rex.bind("alt+space", "client.palette.toggle")
rex.bind("ctrl+left", "pane.focus", { direction = "left" })
rex.bind("ctrl+right", "pane.focus", { direction = "right" })

rex.bind("ctrl+space>ctrl+space", "pane.send_key", { key = "ctrl+space" })
rex.bind("ctrl+space>h", "pane.focus", { direction = "left" })
rex.bind("ctrl+space>j", "pane.focus", { direction = "down" })
rex.bind("ctrl+space>k", "pane.focus", { direction = "up" })
rex.bind("ctrl+space>l", "pane.focus", { direction = "right" })
rex.bind("ctrl+space>ctrl+v", "pane.split", { direction = "down" })
rex.bind("ctrl+space>ctrl+h", "pane.split", { direction = "right" })
rex.bind("ctrl+space>shift+r", "pane.split", { direction = "right" })
rex.bind("ctrl+space>r", "client.config.reload")

require("sidebars")
