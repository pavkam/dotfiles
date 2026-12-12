# Rex UI for Lua extensions

From a shell **inside Rex**, run the interactive [gallery](demo.lua).

```sh
rex do ~/.config/rex/lib/ui/demo.lua
```

Use **←/→** on the tab strip for Jobs, Colors and Files. **Tab** moves into the page. Try filtering jobs, clicking column headings, toggling bold rows and opening the Reset dialog. Files browses the current directory. Opening a file in the gallery only shows its path. Press **Ctrl+R** to refresh files and see the animation at the left end of the footer divider.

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
local app = ui.app{
  body = ui.column{
    ui.status{ left = {{"Targets", "title"}}, right = {{"Local", "accent"}} },
    ui.rule(), targets,
    ui.label{ text = function() return result end, style = "success" },
  },
  focus = targets, search = targets,
  hints = { ui.keys_hint, ui.move_hint, {"↵", "Pick", "success"}, ui.close_hint },
  shortcuts = { {"Enter", "Pick the current target"} },
  counter = function() return targets:counter() end,
}
app:run{ id = "targets-view", app = "rex-targets" }
```

## Shared application layout

Use `ui.app` for each plugin screen. Give it a body and footer content. The application sizes the body, reserves the divider and footer, keeps **F1** first, and draws the counter at the right edge. The same layout handles help, resize, nested pages and refresh feedback.

Set `on_refresh` to handle **Ctrl+R**. The application animates a short sweep along the lower-left divider. The sweep finishes even on fast reads and repeats during longer commands. It takes no extra rows. Very short screens omit the divider and the animation.

```lua
local view = ui.text_view{ text = "" }
local screen = ui.app{
  body = view,
  hints = { { "⌃R", "Refresh", "accent" }, ui.close_hint },
  shortcuts = { { "Ctrl+R", "Refresh working tree status" } },
  on_refresh = function(self, reason)
    local result, err = self:exec({ "git", "--no-optional-locks", "status", "--short" }, { timeout = 3 })
    view.text = result and result.ok and result.stdout or err or "Status unavailable"
  end,
}
screen:refresh("initial")
screen:run()
```

- `screen:refresh()` invokes the same callback as **Ctrl+R**, with reason `"manual"`. Use `self:refresh("auto")` from `on_tick` for periodic refreshes. Return true to redraw after updating data.
- In the callback, use `self:exec(argv, options)` for external commands. It runs the command once and repaints the divider between timed waits. Command timeouts still apply. Input resumes when the callback returns.
- For quiet polling, call `self:pulse()` only when new data arrives. Notes uses this to avoid flashing while the user types.
- A modal or an `on_key` handler that consumes `"refresh"` takes precedence. Return false to let the application handle it.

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
  { "↑ ↓", "Select a build" },
  { section = "Actions" },
  { "Enter", "Show the build log" },
  { "Delete", "Remove the build", style = "danger" },
}
```

Pass this table as `shortcuts` to `ui.app`. In help, type to filter by key, alias, section or description. **Ctrl+U** or **Esc** clears the query. **Tab / Shift+Tab** move between sections when the list scrolls. **F1** returns to the underlying view with its filter intact. The `help_section` theme role controls section headings.

### Type to filter

Set `search = view` on `ui.app` for a list, table, records, tree or file view. The toolkit adds the footer hint, F1 shortcuts and an editable field at the top right while a filter is active. It shares the first row with tabs, a status bar or a file path. Views without a header gain a temporary row above the results. Search handles input before `on_key`. Keep printable characters available for queries, including `/`. Bind actions to control keys or Enter.

For multiple views, pass a function that returns the active collection. Return `nil` while an editor, form or confirmation owns input.

```lua
search = function()
  if not editing then return pages[tabs.index] end
end,
```

**↑/↓** navigate results and **Enter** activates the selection. **←/→** move the cursor in an active filter. The field supports paste, mouse selection, **Ctrl+A**, **Backspace** and undo. **Esc** or **Ctrl+U** clears the filter. The next **Esc** goes back or closes the pane. Refreshing with `:set_items()` retains the current filter. Set `search_text(item)` on the collection to decide which fields match.

For a permanent input with its own submit action, use `ui.search_field(list, { placeholder = "…", select_first = true })` as in the [browser picker](../../plugins/browser/viewer.lua). It connects a standard field to the same collection filter.

### Adapting a live sidebar

- Use `before_frame(app, width, height)` to set hints, header text or visible columns before footer sizing. Use `on_layout(app, width, body_height)` to hide optional details after the footer has taken its space.
- Set `counter = true` when the root widget provides `:counter()`. A wrapped text view counts visible-width lines and updates its position after a resize. For a composite screen, supply a counter function.
- Set `wheel_select = true` on a list or table to move the selection as the wheel scrolls. By default the wheel only scrolls the viewport.
- A table column accepts `min_columns` to hide it and all following columns below a total table width. A formatter receives `(value, item, cell_width, selected)` and may return text or an array of styled spans. A style function receives `(item, value, selected)`. Set `row_bold(item, selected)` on the table to emphasize an entire row while preserving each cell’s colors.
- [Processes](../../plugins/processes/viewer.lua) uses multiline records and a shared CPU chart to keep a process and its details together. [Ports](../../plugins/ports/viewer.lua) combines shared search and an editable table. [Notes](../../plugins/notes/viewer.lua) uses `ui.relaunch` to open a multiline editor below the list. The editor reads the note by ID and the list refreshes independently.

## Choose a control

| Constructor | Options and behavior |
| --- | --- |
| `ui.label` | `text` string or function, `style`, `align` left, center or right |
| `ui.status` | `left` and `right` strings, span arrays or functions. The right side takes priority |
| `ui.rule()` | Horizontal divider, optional `style` |
| `ui.sparkbars(samples, width, height, ceiling)` | Returns a list of chart rows, top first, with eight vertical levels per cell. Pass a fixed ceiling to compare charts. |
| `ui.sparkline(samples, width, ceiling)` | Fixed-width text for a row of nonnegative measurements, oldest first. Omit the ceiling to scale to the visible peak. |
| `ui.progress` | `value` fraction or function, `style`, optional `percent = false` |
| `ui.button` | `label`, `style`, `focus_style`, `on_press(button)`. Enter, Space or click |
| `ui.checkbox` | `label`, `checked`, `on_change(box, checked)` |
| `ui.selector` | Inline choices with `items`, `index`, `on_change(selector, item, index)`, `:select(i)` and `:current()` |
| `ui.field` | Single-line UTF-8 editor with `prefix`, `placeholder`, `value`, `on_change(field, text)`, `on_submit(field, text)`. Ctrl+U clears. `:set(text)` changes the value silently |
| `ui.text_view` | Scrollable wrapped text. Supply a string, a list of paragraphs, or a function returning either. Each paragraph can be a string or `{text, style}`. Wrapped lines keep the paragraph style. For a custom layout, pass `render(value, width)` to return display rows built with `ui.line`. Also supports `style`, `focus_style`, `line_style(line, index)` and `top` |
| `ui.rich_text` | Selectable, read-only text. Supply `paragraphs` as a list of strings or lists of spans, e.g. `{ "Message", { { "+3", "success" }, " lines" } }`. Use `:set_content(paragraphs)` to refresh. `word_wrap = true` wraps at spaces. |
| `ui.editor` | Multiline UTF-8 editor with soft wrapping, undo and click positioning. Pass `value`, `on_change(editor, text)` and `word_wrap = true` to wrap at spaces where possible. `:set(text, cursor)` resets undo and takes a byte offset |
| `ui.document` | Fixed title field, divider and word-wrapped multiline body. Pass `value`, `title_hint`, `placeholder`, `on_change(document, text)` and `on_copy(document, text)`. Use `:set(text)` to open another document |
| `ui.split_document(text)` | Returns the title, body and first line ending. A single line gives an empty body and no separator. Additional line breaks stay in the body |
| `ui.list` | Items may be strings or records with `label`, `icon`, `detail`, `style`, `icon_style`, `detail_style`. Use `format(item, index)` to adapt data |
| `ui.tabs` | Compact tabs above a divider, with `label`, optional `short` and `icon` per item, and `on_change(tabs, item, index)` |
| `ui.records` | List navigation with multiline styled rows from `render(item, width, selected, viewport_height)` |
| `ui.tree` | Nested records with stable IDs, expandable groups and a filter that searches hidden leaves |
| `ui.table` | List navigation with responsive columns, aligned values, per-cell styles and stable sorting |
| `ui.file_view` | Expandable file browser with lazy loading, directory navigation, fuzzy filtering and an optional right-aligned `badge(entry)` returning a styled span |

### Editing text

Click to place the native terminal cursor. Drag to select text in either direction, including across wrapped lines. Selection stays in the field where the drag began. The cursor hides while text is highlighted and returns on a click or when you resume typing.

In `ui.rich_text`, the arrows move the cursor, **Shift+arrows** extend the selection, and **Ctrl+A** selects the document. **Ctrl+C** copies the underlying plain text, including original tabs and line breaks. Soft wrapping and colors only affect display. The mouse wheel and Page Up/Down scroll independently of the selection.

`ui.document` keeps the first line as the title and the remaining text as the body. **↓** from the title enters the body, **↑** on its first visual row returns to the title, and clicking either field places the cursor. Enter inserts a line break only in the body. Moving between fields leaves the stored text unchanged. Selection is local to the active field. Undo follows edit order across both fields.

Both `ui.field` and `ui.editor` use the same selection and undo logic. Hold **Shift** with arrows, Home, End or Page Up/Down to select. **Alt+Shift+←/→** selects by word and **Ctrl+A** selects all. **Ctrl+C** copies, **Ctrl+X** cuts, and **Backspace** or **Delete** removes the selection. Typing or pasting replaces it. **Ctrl+Z** restores both the text and the selection. With no selection, the app keeps its own copy and cut bindings. Command-key equivalents work when the client forwards them.

Set `selection_value = function(app) ... end` on a viewer to enable **Ctrl+C** and **Ctrl+V**. Return the selected item's plain-text value, or nil and an optional empty-state message. Highlighted text in a field takes precedence. The footer shows **⌃C Copy** and **⌃V To pane** when the view has a value to copy. The same callback supplies the value during rendering and on keypress, so it should only read the current selection. **Ctrl+V** copies and sends a Rex paste event to the work pane in the same tab. The sidebar launcher records the opening block in `work_block`, and `ui.relaunch` passes it to child viewers. If it is unavailable, the viewer prefers a sole agent, then a sole shell, and offers a chooser when several destinations fit. The chooser filters by pane label, program name or block ID.

Use `bracketed_paste = true` on the app to paste as one undoable edit. Fields turn pasted line breaks and tabs into spaces. The optional `accept(widget, proposed_value)` callback validates the entire result before changing the value. Pass `shortcuts = ui.edit_shortcuts{ ... }` to include the shared F1 section.

`:selected_text()` returns the highlighted string or nil. `:selection()` returns the start and end byte offsets, with the end excluded. The `text_selection` theme role controls highlighting. To override the clipboard helper, supply `on_copy(widget, text)` returning true on success or false and an error message. A failed copy leaves cut text intact.

### Lists and tables

A click selects a row. **Double-click** runs the same action as **Enter**, including the app’s key handler. This applies to lists, tables, multiline records, trees and the file browser. Both clicks must hit the same item in the same widget within 400 ms. A redraw can replace the underlying object between clicks if its ID stays the same. Typing, dragging, scrolling or clicking elsewhere cancels the pair.

A custom row control can return true from `on_row_click(view, item, row, column)` to consume the click. Processes and Tasks use this for disclosure arrows. Table headers, checkboxes and inline editors already handle their own clicks. For a custom widget, the app passes a fourth argument to `:handle(key, row, column, click)` on mouse presses. Select the item and return `click(self, stable_id)` to use the shared behavior. Forward this argument when wrapping a widget’s handler.

Set `center_empty = true` on a list, table, or record list to center its empty message and filtered “No matches” message in the available rows below any headings. For a shorter label or optional drawing, pass `empty = { text = "No mappings in this session", short = "No mappings", art = { "--[=  =]--" } }`. This form centers the message and drawing together. The drawing appears only when every row fits.

For a multiline list, pass `preview = function(item) return item.body end` to `ui.list`. The default `preview_lines = 2` shows up to two muted, indented rows. Long text wraps, blank lines are skipped, and a click on a preview selects the same item as its title. Call `:set_items(items)` after changing preview text.

Both support `:current()`, `:select(i)`, `:counter()`, `:filter(text)`, and `:set_items(items)`. Use `:select_id(id)` to select a visible item by ID. Selection follows each item's `id` or the result of `id_of(item)` during refresh and sorting. Provide unique stable IDs for recreated records. `search_text(item)` overrides the default case-insensitive substring filter. `on_change(view, item, index)` handles selection movement. Enter calls `on_open(view, item, index)`. Set `open_on_click = true` for single-click activation.

For a checklist set `multiple = true` on a list. Space or a click on the checkbox toggles the current item. `on_toggle(view, item, marked)` receives changes. `:selected_items()` includes marked items hidden by the filter, in source order.

```lua
local grid = ui.table{
  items = { { id = "sync", name = "Sync", state = "Done", ms = 120 } },
  columns = {
    { title = "Name", key = "name", min = 8, weight = 2, align = "left" },
    { title = "State", key = "state", width = 10, align = "center" },
    { title = "Time", key = "ms", width = 9, align = "right",
      style = function(row, value) return value > 100 and "warning" or "success" end,
      format = function(value) return value .. " ms" end },
  },
}
grid:sort(3, true)
```

Set `align` on each column to `"left"` (the default), `"center"` or `"right"`. The heading, formatted values and inline editor share that alignment. The table measures icons and text in terminal cells.

Put important columns first. Narrow panes drop trailing columns. Use `value(item)` instead of `key` for computed values, `tail = true` for paths, and `sortable = false` to skip a column. Click a heading to sort or reverse. Bind `sort_next` and `sort_reverse` to control keys on searchable tables. Ports uses **Ctrl+T** and **Ctrl+B**. The source array stays in its original order.

Call `grid:edit_cell(column_index, field)` with a `ui.field` to edit the selected row in place. The table handles caret placement, mouse selection and keyboard editing. The app keeps an existing filter visible while the cell owns input. Keep the rows stable during the edit, handle Enter and Esc in the controller, then call `grid:edit_cell()` to finish. The controller decides when to commit the value. See [Ports](../../plugins/ports/viewer.lua).

### Tabs, records and trees

Use `ui.tabs` for every plugin that switches pages. Pass strings or items with `label`, `short` and `icon`. Each tab uses its label width plus two cells of padding on each side. The padding shrinks to one cell on narrow screens. The strip leaves an unfilled cell at the pane edge when space permits. Only the active tab uses `tab_background` and `tab_text`. The remaining space and the divider below the tabs do not switch pages.

Place the strip directly above the view. It includes a divider when allocated two rows. Use `search` on the application to keep the same filter display across tabs.

Left and right switch tabs when focused. To keep keyboard focus on the content, forward `tab`, `backtab` and clicks in the strip to `tabs:handle(action, row, column)` from the app’s `on_key`. See the [Files controller](../../plugins/files/browser.lua).

`ui.records` uses the list API. Return an array of rows from `render`, each an array of spans. The widget draws the selection marker and measures the viewport in rows. Use `whole_records = true` to leave a partial record off the bottom. Keep the rendered height within the viewport height passed to `render`. A click anywhere on a record selects it. Double-click or press Enter to open it.

```lua
local branches = ui.tree{
  roots = {
    { id = "local", label = "Local", children = {
      { id = "refs/heads/main", label = "main", detail = "Latest commit" },
    } },
  },
  render = function(node, width, selected)
    return { { { node.label, selected and "selected" or "title" } }, { { node.detail, "muted" } } }
  end,
}
```

Call `tree:set_roots(nodes)` to refresh. Give each node a unique ID. Groups have a `children` array and handle Enter themselves. Leaves use `render`, `search_text` and `on_open`. Filtering lists matching leaves and keeps the expansion state for when the filter clears.

### Files and other directory providers

```lua
local files = assert(ui.file_view{
  source_block = rex.args.source_block,
  on_open = function(view, entry) view.message = entry.path end,
})
```

The default provider uses Rex's terminal `list_dir` method. Pass `path` for a different root and `icons = false` for plain chevrons. A custom `list_dir(path, block_id)` returns `{status="ok", path="/root", entries={{name="src"}, {name="main.lua", file=true}}}` or `nil, reason`. Return fresh entries since the view adds paths, labels and sorts them. Optional fields include `home`, `truncated` and `entry.symlink`.

Set `search = files` on the app to fuzzy-match entries in loaded, expanded folders. **←/→** collapse or expand, **Enter** previews through your callback, **Backspace** goes up or deletes a query character, **Ctrl+U** clears, **Ctrl+R** refreshes. Call `:directory()`, `:current()`, `:load(path)`, `:refresh()`, `:counter()` or `:query()`. Surface `view.message` through the app footer. The [Files plugin](../../plugins/files/browser.lua) maps edit and source actions and supplies its own Leaf and editor callbacks.

## Color and custom drawing

Use shared roles for plugin UI. Rex resolves their ANSI colors against the active terminal palette, including in remote panes. The gallery’s **Colors** tab shows both rows of eight swatches and examples of the roles. Switching the Rex theme updates palette colors without a plugin reload.

| Purpose | Roles |
| --- | --- |
| Text and structure | `text`, `bright`, `muted`, `title`, `heading`, `divider` |
| Interaction | `accent`, `focus`, `active`, `button`, `search`, `match` |
| Status | `success`, `warning`, `danger`, `info`, `special` |
| Selection | `selected`, `selected_muted`, `selection`, `tab_text`, `tab_background`, `text_selection`, `cursor` |

For artwork like file icons, `ui.palette` maps `black`, `red`, `green`, `yellow`, `blue`, `magenta`, `cyan`, `white` and their `bright_` variants to slots 0–15. Use the names as styles or in `fg` and `bg`. Numeric styles are raw ANSI SGR codes. Only numeric `fg` and `bg` fields take palette indexes. Reserve explicit hex colors for user-provided data.

```lua
ui.file_type("◆", "magenta", "toml ini")
local line = ui.line(30, { {"● ", "success"}, {"Ready", "title"}, "  3 tasks" })
local badge = ui.style { fg = "black", bg = "bright_cyan", bold = true }
```

Use `ui.set_theme(overrides)` for shared role overrides. Call `ui.set_theme()` to restore terminal palette defaults. See [theme.lua](theme.lua) for all roles. Use `ui.line` for plain text and colored spans. It sanitizes control bytes, clips before styling and pads the row to the requested cell width. Use `ui.measure` for spans, `ui.width` for plain text. Width is approximate for complex emoji sequences. Editing moves by UTF-8 code point.

A custom widget supplies `widget:draw(width, height, focused)` returning at most that many lines, each exactly the requested cell width. Add `focusable = true` and `widget:handle(action, value, column)` for input. Mouse coordinates are relative to the widget. Return true when something changed. Use `app:frame(width, height)` followed by `app:handle(...)` to test without a terminal.

To show the terminal cursor, return `lines, row, column` from the focused widget's `:draw`. Coordinates are 1-based cells within the widget. For mouse selection, set `draggable = true` and return true from the initial `click` handler. The app sends `drag` events to that widget until release, even outside its bounds.

## Packaging and checks

Run `~/.dotfiles/install.sh --rex-only` on a new machine to link both `lib/ui.lua` and `lib/ui/`. Check with `rex config check`, then run `rex config reload` when the configuration changes. The shared [sidebar launcher](../sidebar.lua) calls `ui.command(viewer_path, args, ctx.server)`. Local viewers receive `rex.args.ui_path`. Remote commands carry the toolkit and viewer source in separate arguments to stay under Linux’s per-argument size limit. The launcher passes the toolkit as a local `ui` variable and restores the viewer’s original `rex.args`. Keep the first line of the example so both work. Add new toolkit modules to the manifest in [ui.lua](../ui.lua).

When **Enter** opens a selected item's contents or details, open the existing viewer in a focused pane directly below the list. Use **Esc** as the sole close shortcut. Keep the parent’s filter, scroll position and selection so closing the child returns to the same item. Enter on a group can still expand or collapse it in place.

Use `ui.relaunch(options)` to build a command for a child pane running the same viewer with new options. The child uses the same source bundle on remote hosts. Files uses this to open a worktree’s file browser, a branch’s Git Log and a commit’s details.

Run the [checks](../../tests/ui.lua) from the dotfiles checkout.

```sh
rex do "$PWD/.config/rex/tests/ui.lua"
rex do "$PWD/.config/rex/tests/plugins.lua"
luajit .config/rex/tests/ui.lua
```
