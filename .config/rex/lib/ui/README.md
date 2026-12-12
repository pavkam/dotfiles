# Rex UI for Lua extensions

From a shell **inside Rex**, run the interactive [gallery](demo.lua).

```sh
rex do ~/.config/rex/lib/ui/demo.lua
```

Use **←/→** on the tab strip for Jobs, Colors and Files. **Tab** moves into the page. Try filtering jobs, clicking column headings, switching on Truecolor and opening the Reset dialog. Files browses the current directory. Opening a file in the gallery only shows its path.

## Build a viewer

Save this as a Lua file and run it with `rex do /path/to/viewer.lua` in a new pane. The first line also works with the sidebar launcher. For a custom configuration directory, pass `ui_path=/absolute/path/to/lib/ui.lua` or use the launcher.

```lua
local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
local result = "Choose a target"
local targets = ui.list{
  items = {
    { id = "main", label = "Main", icon = "●", icon_style = "success", detail = "Ready" },
    { id = "next", label = "Preview", icon = "●", icon_style = "warning", detail = "Building" },
  },
  on_open = function(_, item) result = "Picked " .. item.label end,
}
local filter = ui.field{
  prefix = "⌕ ", placeholder = "Filter targets",
  on_change = function(_, text) targets:filter(text) end,
}
local app = ui.app{
  body = ui.column{
    ui.status{ left = {{"Targets", "title"}}, right = {{"Local", "accent"}} },
    ui.row{ height = 1, gap = 1, filter, ui.button{
      width = 10, label = "Clear",
      on_press = function() filter:set("") targets:filter("") end,
    }},
    ui.rule(), targets,
    ui.label{ text = function() return result end, style = "success" },
  },
  focus = targets,
  hints = { ui.keys_hint, {"Tab", "Focus", "accent"}, {"↵", "Pick", "success"}, ui.close_hint },
  shortcuts = { {"Tab / Shift+Tab", "Change focus"}, {"Enter", "Pick the current target"} },
  counter = function() return targets:counter() end,
}
app:run{ id = "targets-view", app = "rex-targets" }
```

## Compose the screen

- `ui.column{...}` stacks children and `ui.row{...}` places them side by side. Set `gap` in cells. A column reads each child's `height`, a row reads its `width`. Unsized children share the rest using positive `weight` values, default 1. Give a row of buttons `height = 1`.
- Single-line controls default to one row. Lists, tables, file views and text viewers expand. A child with `hidden = true` takes no space. A function can compute visibility. Disabled controls are skipped during focus changes.
- Create widgets once. The constructor turns the options table into the widget. Update its properties or call its methods between frames. Indexes and mouse coordinates start at 1.
- The app handles terminal setup, resize, changed-line rendering, mouse routing and focus. **Tab / Shift+Tab** move focus. **Esc** returns from help, dismisses a nested page or exits the root app.
- Use `hints` for a wrapped footer, `counter` for its right edge and `message` for a temporary warning. Each accepts a value or a function of the app. Set `shortcuts` to key and description pairs for the scrollable **F1** guide. Apps with a guide keep **F1** first, including during status messages.
- Add raw key mappings in `keys`, for example `keys = { ["\18"] = "refresh" }`. `on_key(app, action, value, column)` runs before normal dispatch outside help. Return true to consume it. `value` holds typed text or the mouse row. Ignore idle events unless you need them.
- `on_tick(app, now)` runs about once a second on the active page. Return true to redraw. Keep handlers quick. `app:push(another_app)` and `app:pop()` preserve underlying state. `app:confirm(question, callback)` starts on Cancel and calls the callback only after OK.

### Shortcut guides

Use a title and section markers to group related commands. Existing key and description pairs work unchanged.

```lua
local shortcuts = {
  title = "Builds",
  { section = "Navigation" },
  { "↑ ↓", "Select a build", alias = "k j" },
  { section = "Actions" },
  { "Enter", "Show the build log" },
  { "Delete", "Remove the build", style = "danger" },
}
```

Pass this table as `shortcuts` to `ui.app`. In help, **/** or a click on Search filters by key, alias, section or description. **Ctrl+U** clears the query. **Tab / Shift+Tab** move between sections when the list scrolls. **F1** or **Esc** returns to the underlying view without sending the search text to the plugin. The `help_section` theme role controls section headings.

### Adapting a live sidebar

- Use `before_frame(app, width, height)` to set hints, header text or visible columns before footer sizing. Use `on_layout(app, width, body_height)` to hide optional details after the footer has taken its space.
- Set `counter = true` when the root widget provides `:counter()`. A wrapped text view counts visible-width lines and updates its position after a resize. For a composite screen, supply a counter function.
- Set `wheel_select = true` on a list or table to move the selection as the wheel scrolls. By default the wheel only scrolls the viewport.
- A table column accepts `min_columns` to hide it and all following columns below a total table width. A formatter receives `(value, item, cell_width)`. A style function receives `(item, value, selected)`.
- [Processes](../../plugins/processes/viewer.lua) keeps hierarchical order by disabling sorting. [Ports](../../plugins/ports/viewer.lua) combines a selector, fields and a sortable table. [Notes](../../plugins/notes/viewer.lua) switches between a list and a multiline editor while tracking the note by ID.

## Choose a control

| Constructor | Options and behavior |
| --- | --- |
| `ui.label` | `text` string or function, `style`, `align` left, center or right |
| `ui.status` | `left` and `right` strings, span arrays or functions. The right side takes priority |
| `ui.rule()` | Horizontal divider, optional `style` |
| `ui.progress` | `value` fraction or function, `style`, optional `percent = false` |
| `ui.button` | `label`, `style`, `focus_style`, `on_press(button)`. Enter, Space or click |
| `ui.checkbox` | `label`, `checked`, `on_change(box, checked)` |
| `ui.selector` | Horizontal choices or tabs with `items`, `index`, `on_change(selector, item, index)`, `:select(i)` and `:current()` |
| `ui.field` | Single-line UTF-8 editor with `prefix`, `placeholder`, `value`, `on_change(field, text)`, `on_submit(field, text)`. Ctrl+U clears. `:set(text)` changes the value silently |
| `ui.text_view` | Scrollable wrapped `text` string or function, `style`, `focus_style`, `top` |
| `ui.editor` | Multiline UTF-8 editor with soft wrapping, undo and click positioning. Pass `value`, `on_change(editor, text)` and `word_wrap = true` to wrap at spaces where possible. `:set(text, cursor)` resets undo and takes a byte offset |
| `ui.document` | Fixed title field, divider and word-wrapped multiline body. Pass `value`, `title_hint`, `placeholder`, `on_change(document, text)` and `on_copy(document, text)`. Use `:set(text)` to open another document |
| `ui.split_document(text)` | Returns the title, body and first line ending. A single line gives an empty body and no separator. Additional line breaks stay in the body |
| `ui.list` | Items may be strings or records with `label`, `icon`, `detail`, `style`, `icon_style`, `detail_style`. Use `format(item, index)` to adapt data |
| `ui.table` | List navigation with responsive columns, aligned values, per-cell styles and stable sorting |
| `ui.file_view` | Expandable file browser with lazy loading, directory navigation and fuzzy filtering |

### Editing text

Click to place the native terminal cursor. Drag to select text in either direction, including across wrapped lines. Selection stays in the field where the drag began. The cursor hides while text is highlighted and returns on a click or when you resume typing.

`ui.document` keeps the first line as the title and the remaining text as the body. **↓** from the title enters the body, **↑** on its first visual row returns to the title, and clicking either field places the cursor. Enter inserts a line break only in the body. Moving between fields leaves the stored text unchanged. Selection is local to the active field. Undo follows edit order across both fields.

Both `ui.field` and `ui.editor` use the same selection and undo logic. Hold **Shift** with arrows, Home, End or Page Up/Down to select. **Alt+Shift+←/→** selects by word and **Ctrl+A** selects all. **Ctrl+C** copies, **Ctrl+X** cuts, and **Backspace** or **Delete** removes the selection. Typing or pasting replaces it. **Ctrl+Z** restores both the text and the selection. With no selection, the app keeps its own copy and cut bindings. Command-key equivalents work when the client forwards them.

Use `bracketed_paste = true` on the app to paste as one undoable edit. Fields turn pasted line breaks and tabs into spaces. The optional `accept(widget, proposed_value)` callback validates the entire result before changing the value. Pass `shortcuts = ui.edit_shortcuts{ ... }` to include the shared F1 section.

`:selected_text()` returns the highlighted string or nil. `:selection()` returns the start and end byte offsets, with the end excluded. The `text_selection` theme role controls highlighting. To override the clipboard helper, supply `on_copy(widget, text)` returning true on success or false and an error message. A failed copy leaves cut text intact.

### Lists and tables

For a multiline list, pass `preview = function(item) return item.body end` to `ui.list`. The default `preview_lines = 2` shows up to two muted, indented rows. Long text wraps, blank lines are skipped, and a click on a preview selects the same item as its title. Call `:set_items(items)` after changing preview text.

Both support `:current()`, `:select(i)`, `:counter()`, `:filter(text)`, and `:set_items(items)`. Use `:select_id(id)` to select a visible item by ID. Selection follows each item's `id` or the result of `id_of(item)` during refresh and sorting. Provide unique stable IDs for recreated records. `search_text(item)` overrides the default case-insensitive substring filter. `on_change(view, item, index)` handles selection movement. Enter calls `on_open(view, item, index)`. Set `open_on_click = true` for single-click activation.

For a checklist set `multiple = true` on a list. Space or a click on the checkbox toggles the current item. `on_toggle(view, item, marked)` receives changes. `:selected_items()` includes marked items hidden by the filter, in source order.

```lua
local grid = ui.table{
  items = { { id = "sync", name = "Sync", ms = 120 } },
  columns = {
    { title = "Name", key = "name", min = 8, weight = 2 },
    { title = "Time", key = "ms", width = 9, align = "right",
      style = function(row, value) return value > 100 and "warning" or "success" end,
      format = function(value) return value .. " ms" end },
  },
}
grid:sort(2, true)
```

Put important columns first. Narrow panes drop trailing columns. Use `value(item)` instead of `key` for computed values, `tail = true` for paths, and `sortable = false` to skip a column. Click a heading to sort or reverse. **s** cycles sort columns and **S** reverses the sort. The source array stays in its original order.

### Files and other directory providers

```lua
local files = assert(ui.file_view{
  source_block = rex.args.source_block,
  on_open = function(view, entry) view.message = entry.path end,
})
```

The default provider uses Rex's terminal `list_dir` method. Pass `path` for a different root and `icons = false` for plain chevrons. A custom `list_dir(path, block_id)` returns `{status="ok", path="/root", entries={{name="src"}, {name="main.lua", file=true}}}` or `nil, reason`. Return fresh entries since the view adds paths, labels and sorts them. Optional fields include `home`, `truncated` and `entry.symlink`.

Type to fuzzy-match entries in loaded, expanded folders. **←/→** collapse or expand, **Enter** previews through your callback, **Backspace** goes up or deletes a query character, **Ctrl+U** clears, **Ctrl+R** refreshes. Call `:directory()`, `:current()`, `:load(path)`, `:refresh()`, `:counter()` or `:query()`. Surface `view.message` through the app footer. The [Files plugin](../../plugins/files/browser.lua) maps edit and source actions and supplies its own Leaf and editor callbacks.

## Color and custom drawing

Styles can be semantic names, numeric ANSI SGR codes, SGR strings like `"1;36"`, foreground hex colors or tables. In tables, `fg` and `bg` accept palette indexes 0–255 or hex colors. Attributes include `bold`, `dim`, `underline` and `reverse`.

```lua
ui.set_theme{
  accent = "#45caff",
  selection = { bg = 24 },
  selected = { fg = "#ffffff", bold = true },
}
ui.file_type("◆", "special", "toml ini")
local line = ui.line(30, { {"● ", "success"}, {"Ready", "title"}, "  3 tasks" })
```

Call `ui.set_theme()` to restore terminal palette defaults. See [theme.lua](theme.lua) for all roles. Use `ui.line` for plain text and colored spans. It sanitizes control bytes, clips before styling and pads the row to the requested cell width. Use `ui.measure` for spans, `ui.width` for plain text. Width is approximate for complex emoji sequences. Editing moves by UTF-8 code point.

A custom widget supplies `widget:draw(width, height, focused)` returning at most that many lines, each exactly the requested cell width. Add `focusable = true` and `widget:handle(action, value, column)` for input. Mouse coordinates are relative to the widget. Return true when something changed. Use `app:frame(width, height)` followed by `app:handle(...)` to test without a terminal.

To show the terminal cursor, return `lines, row, column` from the focused widget's `:draw`. Coordinates are 1-based cells within the widget. For mouse selection, set `draggable = true` and return true from the initial `click` handler. The app sends `drag` events to that widget until release, even outside its bounds.

## Packaging and checks

Run `~/.dotfiles/install.sh --rex-only` on a new machine to link both `lib/ui.lua` and `lib/ui/`. Check with `rex config check`, then run `rex config reload` when the configuration changes. The shared [sidebar launcher](../sidebar.lua) calls `ui.command(viewer_path, args, ctx.server)`. Local viewers receive `rex.args.ui_path`. Remote viewers receive the toolkit as a local `ui` variable bundled with their source. Keep the first line of the example so both work. Add new toolkit modules to the manifest in [ui.lua](../ui.lua).

Run the [checks](../../tests/ui.lua) from the dotfiles checkout.

```sh
rex do "$PWD/.config/rex/tests/ui.lua"
rex do "$PWD/.config/rex/tests/plugins.lua"
luajit .config/rex/tests/ui.lua
```
