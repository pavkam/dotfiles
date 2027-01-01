# Rex UI for Lua extensions

From a shell **inside Rex**, run the interactive [gallery](demo.lua).

```sh
rex do ~/.config/rex/lib/ui/demo.lua
```

Use **←/→** on the tab strip for Jobs, Colors, Files, Motion and Split. **Tab** moves into the page. Try filtering jobs, clicking column headings, toggling bold rows and opening the Reset dialog. Files browses the current directory. Opening a file in the gallery only shows its path. Press **Ctrl+R** to refresh files and see the animation on the footer divider.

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
  hints = { ui.move_hint, {"↵", "Pick", "success"}, ui.close_hint },
  shortcuts = { {"Enter", "Pick the current target"} },
  counter = function() return targets:counter() end,
}
app:run{ id = "targets-view", app = "rex-targets" }
```

## Shared application layout

Use `ui.app` for each plugin screen. Give it a body and footer content. The application sizes the body, reserves the divider and footer, puts **⌃P Actions** first, and draws the counter at the right edge. The same layout handles resize, nested pages and refresh feedback.

Use named function keys in the app’s keymap, such as `keys = { F2 = "save", F4 = "edit" }`. The toolkit decodes legacy and Kitty terminal sequences. F1 and Ctrl+P open Actions, Ctrl+D invokes Details where available, F2 saves, F3 views, F4 edits, F5 runs and F6 builds or generates. Use Ctrl+H for hidden files, Tab/Shift+Tab for tabs, arrows for navigation, Enter to open and Esc to dismiss.

Use `footer_order = ui.action_order{ "Ctrl+D", "F5" }` to append page actions to the standard shortcuts. For a page with a specific set of commands, set `footer_order` to a list of keys in display order, starting with `"Ctrl+P"`. Only matching hints appear in the bar. Other commands remain available in Actions. Give each action its full name and set `short` on hints or `footer_short` on tab checkboxes for the bar. For example, `{ "Ctrl+M", "Show merged", short = "Merged", action = "merged", checked = true }` displays **Show merged** in Actions and **Merged** in the bar at every width. Already compact names can serve both. Include `"Ctrl+C"` and `"Ctrl+V"` on pages with `selection_value` to show **Copy** and **Send**. The default Send command is **Send to work pane**. Diff readers set `send_with_ctrl_p` and use **F1** for Actions and **Ctrl+P** for Send in the bar. **Ctrl+V** remains an alias.

**Ctrl+R** reads the [queries](#queries) of the page again and calls `on_refresh`, if it has one. If the view binds that key to another action, Refresh stays in Actions without a shortcut. Set `refresh = false` in `ui.action_order` to position the new action explicitly. Keep inactive tab data and selections intact. The shared update indicator is a short sweep along the divider above the footer. The sweep finishes even on fast reads and repeats during longer commands. Very short screens omit the divider and the animation.

```lua
local view = ui.text_view{ text = "" }
local changes = ui.component({}, {
  focusable = true,
  handle = function(_, ...) return view:handle(...) end,
  build = function()
    local q = ui.query{
      key = { "git", "status" }, every = 5,
      fetch = function(exec)
        local result, err = exec({ "git", "--no-optional-locks", "status", "--short" }, { timeout = 3 })
        if not result or not result.ok then return nil, err or "Cannot read the working tree" end
        return result.stdout
      end,
    }
    if q.status == "loading" then return ui.column{ ui.loading_label() } end
    view.text = q.data == "" and "No changes" or q.data or ""
    return ui.column{ ui.label{ text = q.error, style = "danger", hidden = not q.error }, view }, view
  end,
})
local screen = ui.app{
  body = changes,
  hints = { ui.refresh_hint, ui.close_hint },
  shortcuts = { { "Ctrl+R", "Refresh working tree status" } },
}
screen:run()
```

The page opens at once. The [query](#queries) reads after the first frame, again every five seconds and on **Ctrl+R**, and keeps the last answer on screen meanwhile.

## Data

Everything that a view reads, writes or searches goes through one of these. None of them holds up the input loop, and the [divider](#work-and-the-divider) moves while they run.

| To… | Use |
|---|---|
| show data in a component | `ui.query(def)` while it draws, see [Queries](#queries) |
| keep data in a page, such as the rows of a list | `page:observe(name, def, on_change)`, see [Queries](#queries) |
| write | `page:mutation(def)`, see [Mutations](#mutations) |
| write with a question or progress | `run(work, …)` of a dialog, see [Keep work in the dialog](#keep-work-in-the-dialog) |
| search more than the view holds | `source_search` with `fetch`, see [Source search](#source-search) |
| search all rows that the view holds | `source_search` with `rows`, or only [the filter](#type-to-filter) |
| look something up once, such as a folder before it opens | `page:effect(key, run, opts)`, see below |

- Run every command through the `exec` that the function gets. It suspends the function until the command ends. `rex.exec` holds up the input loop.
- For the Python backend, call `backend.run(backend.through(target, exec), plugin, args, opts)`, or `backend.request(target, plugin, args, opts)(exec)`. See [Backend](../../docs/backend.md).
- Put everything that changes the answer into the key of a query, also the machine. Name the keys that a write changes in `invalidates`.

`page:effect(key, function(exec) … end, opts)` runs a chain of commands that nothing has to keep. A new one with the same key replaces it, and `page:cancel_named(key)` or closing the page ends it. So never write in it. Return false when nothing has to be drawn. `opts.on_error(reason)` gets an error that was thrown, and `opts.delay` waits that many seconds first.

`on_refresh(app, reason, exec)` is for what **Ctrl+R** has to do besides reading the queries again. It runs as an effect too, and a new refresh replaces the one that runs. `app:refresh()` does the same as **Ctrl+R**, with the reason `"manual"`. When you detect a change yourself, call `app:pulse()` to show it on the divider.

### Queries

Data that a component binds to comes from a query: a keyed value with one fetch, one cached answer and any number of readers. The code is in [query.lua](query.lua). Draw what you know at once and let the answer update it.

```lua
-- agent_row{ agent = { name = "inbox-dev", block = id }, folder = "/srv/inbox" }
local function agent_row(opts)
  return ui.component(opts, {
    height = 1,
    build = function(self)
      local folder = self.folder
      local branch = ui.query{
        key = { "git", "branch", folder }, stale = 5, every = 30,
        fetch = function(exec)
          local result, err = exec({ "git", "-C", folder, "branch", "--show-current" }, { timeout = 3 })
          if not result or not result.ok then return nil, err or "Cannot read the branch" end
          return result.stdout:match("%S+") or "No branch"
        end,
      }
      return ui.row{
        ui.label{ spans = { ui.agent(self.agent, { style = "title" }) } },
        ui.label{ text = branch.data or branch.error or "…", width = 24, align = "right",
          style = branch.error and "warning" or "muted" },
      }
    end,
  })
end
```

The row is built from components that load by themselves. [`ui.agent`](#agents) finds the harness icon with a query of its own, so the row only asks for the branch.

- Call `ui.query(def)` anywhere inside a frame: `draw`, a cell or row renderer, a label's `text` function, `before_frame`. It never runs a command. The fetch starts after the paint, and the page redraws when the data changes. The same holds for `page:observe` before `app:run`: the first frame is on screen before any tick, refresh or read starts.
- The page observes the query for as long as each frame asks for it. When nothing asks any more, a running fetch is cancelled and the answer stays cached. A renderer that keeps its own lines must still ask on every draw. Outside a frame the call returns what is cached and observes nothing.
- A page model uses `page:observe(name, def, on_change)`. It lasts until the page closes, `page:unobserve(name)` or a new def under that name. `on_change(data, result)` runs when the data or the error changed. `page:observed(name)` returns the current result. An empty list shows its loading line until the first answer.

| Result | Meaning |
|---|---|
| `data` | The last good value, kept through refreshes and errors. `false` is a value, `nil` means none yet |
| `error` | The last failure as text, cleared by the next success |
| `status` | `"loading"` (no data, no error), `"ready"` or `"failed"` (there may still be data) |
| `fetching`, `stale` | A fetch is scheduled or running; the data is outdated, by age, a change or a failed refresh. A component that reads one is redrawn when a fetch starts or ends, and one that reads `stale` also when the answer passes its age |
| `updated` | `os.time()` of the last success |
| `placeholder`, `previous` | The data is a stand-in |

| Definition | Meaning |
|---|---|
| `key` | A string, or a list of strings, numbers, booleans and lists. Include everything that changes the answer, such as the host |
| `fetch(exec, context)` | Returns the data, or nil and an error. `exec` suspends as in an effect. A thrown error or a bare nil is a failure. `context` has `key`, `host`, the present `data` and `wait()` |
| `stale` | Seconds an answer counts as fresh (0). A stale one is shown and read again when a component mounts |
| `every` | Refresh interval, with `idle_every`, `hidden_every` and `idle_after` as in [Auto-refresh](#auto-refresh). Failures double it, up to five minutes |
| `keep` | Seconds an answer nobody observes stays cached (300). With 0 it is dropped at once |
| `retry` | Extra attempts before a failure shows, after 1 s, 2 s, 4 s … (0) |
| `recover` | Without `every`: seconds after which a query that has failed is read again, doubled with each failure up to five minutes. A good answer ends it. A function gets the error and returns nil for one that is not worth repeating, such as a refused sign-in |
| `enabled = false` | Show the cache, never fetch |
| `refresh = false` | Drawn queries only: no reason to offer **Refresh**, as for the icon beside a name. **Ctrl+R** still reads it |
| `select(data)` | The part this reader needs. Prefer one batched key for many rows |
| `placeholder` | Shown until the first answer, never cached |
| `pulse = false` | `observe` only: a changed answer of a poll leaves the divider still |
| `previous = true` | `observe` only: keep the old key's data until the new key answers |

Readers of one key share one fetch, and at most six fetches run together. A replaced or cancelled fetch never publishes. Only the visible page refreshes on its interval. A covered page or another tab catches up when it is shown. The `on_change` of a tab waits until then too. **Ctrl+R** reads everything the page observes again, together with `on_refresh`. A page with a query offers **Refresh** in the footer and in Actions by itself, whether the page observes it or a component draws it. `ui.refetch(page, name)` reads one named query of it again.

Code with its own pace, such as a file watcher, uses `ui.refetch(page, name, { quiet = true })`. It counts as a poll, joins a read that is on its way and leaves alone what the page may not read. `ui.read_state(page, name)` returns `reading` and `ended`, the time of the last answer or failure by `os.clock()`, and asks for no redraw. Both work on names that the page observes, so neither adds anything to the cache. The entries of the cache are private.

Call `context.wait()` before a request that the other side holds open until there is news. From then on the fetch is not work, takes none of the six places and leaves `fetching` false. **Ctrl+R** or an `invalidate` replaces it at once. Use it with `every = 0` and `idle_every = 0`, and give the command a `timeout` above the longest wait.

`ui.queries(page.host)` is the cache. `:get(key)` reads it, `:set(key, value)` stores a value known to be right, such as the reply to a save, and takes a function of the old value too. `:invalidate({ "tasks" })` marks `{ "tasks", 12 }` and every other key that starts so as outdated. Open pages read those again at once, also when an older read is still running. The cache belongs to one viewer process. Other Rex panes have their own.

### Mutations

A write that needs no progress dialog is a mutation. For a dialog with progress, see [Keep work in the dialog](#keep-work-in-the-dialog).

```lua
local save = page:mutation{
  scope = "tasks",
  run = function(exec, input) return write_task(exec, input) end, -- an answer, or nil and an error
  invalidates = { { "tasks" } },                                 -- or function(data, input)
  on_success = function(data, input) page:notify("Saved", "success") end,
}
save:run{ id = 12, title = "New title" }
```

- `run` has to answer. `false` counts, a bare nil is a failure, as for a fetch.
- Writes with the same `scope` run one at a time in the order they were requested. Without a scope, each mutation has its own order.
- A write is never repeated and never cancelled by navigation, a refresh or a closed page. `save.pending`, `save.error` and `save.data` describe the latest state.
- `invalidates` applies after a failure as well, since part of the write may have happened.
- Without `on_error` the visible page shows the error as a notice, even when the page that asked is gone.
- `on_success` runs even if the page that asked has closed, and a notice on that page is then not seen. A dialog that closes at once should notify the page beneath it.
- There are no optimistic values. Show `save.pending`, and `:set` the reply in `on_success` when a new read would take long.
- A command without a `timeout` gets 60 s, in a query too, so a hung write can't hold a closing viewer.
- A viewer that is closed during a write keeps drawing "Saving…" and closes when the write ends. If it fails, the viewer stays open with the error. For a mutation that saves nothing, such as a launch, set `closing = "Opening board…"` to say what runs.

### Work and the divider

`page:work()` lists everything under way on the page and on the pages and dialogs above and below it: queries, source searches, mutations, effects, operations and `busy`. The divider moves while there is any. When a dialog has no divider, the one on the page behind it moves. Next to a notice, only the spinner at the right end shows.

- First loads, refreshes and writes show at once. A scheduled poll shows after 0.15 s, and pulses the divider when it brings a change.
- A long poll or a subscription that only waits for news is not work. Make it a query and call `context.wait()` in its fetch, as described under [Queries](#queries).
- For a sampler of your own, set `busy = function() return sampler.readers end`.
- In tests, `page:poll_work(now)` runs one pass with your clock, and a fake `host` has a cache of its own. See [ui_query.lua](../../tests/ui_query.lua).

### Component effects

Use a query for data. An effect is only for one-off work that belongs to one widget and is worth no cache, such as measuring the selected folder.

Keep rendering local. Supply a widget with data, an optional dependency and a read that publishes the next value. The toolkit schedules the first read after drawing and cancels pending work when the dependency changes, the component is hidden or disabled, or its page closes. A repaint with the same dependency keeps the current read. This also applies inside cards.

```lua
local summary = ui.label{
  text = "Loading…",
  effect_key = function() return selected_folder end,
  debounce = 0.1,
  effect = function(node, exec, folder, page)
    local result, err = exec({ "du", "-sh", folder }, { timeout = 20 })
    node.text = result and result.ok and result.stdout:match("%S+") or err or "Unavailable"
  end,
}
```

Use a stable value for `effect_key`. Keep intermediate results local until the last read completes. A completed effect redraws the page unless it returns false. Data shared across pages belongs in a query.

## Motion and feedback

### Animation

The application animates changes to visibility, availability, checked state, status and rendered rows in the body. Tabs, `ui.status`, `ui.section`, `ui.rule`, a file view's path and the footer stay steady across the full width of a pane. The new text and hit targets take effect immediately. The highlight fades over `ui.motion.base`. First layout and resize stay still. Set `transitions = false` on a custom header and on a widget or page that provides its own feedback. Reduced motion disables these transitions.

Keep custom animation in the toolkit. A widget that moves defines `overlay(lines, now, box)`. After each layout the app hands it a fresh copy of the lines its `draw` returned. The overlay edits them in place for time `now` (`os.clock()` seconds) and returns true while it is still moving. The app rebuilds only the rows that changed, from the cached frame, without calling `draw` or any data callback. Keep an overlay under 2 ms at 180x48.

While the divider sweep or any overlay is moving, `app:animating()` is true and the run loop draws at 30 fps (`ui.frame_seconds`): it polls the terminal, sleeps to the next frame deadline, drains queued keys and sends one `"idle"` event per frame. When everything settles it blocks on input again, so an idle app does no frame work. The pane size is checked every 50 ms, so a resize re-layouts within about 100 ms.

### Motion

`lib/ui/motion.lua` holds the shared timing so plugins stop hand-rolling it. Times are `os.clock()` seconds, the clock overlays receive.

- `ui.motion` duration tokens: `fast` 0.12 (navigation), `base` 0.2, `slow` 0.35 (fills), `glow` 1.2 (change highlights), `toast` 3.5. Use ease-out for entrances and linear only for spinners.
- `ui.ease.linear`, `out_cubic`, `in_out_cubic`, `out_back` and `out_expo` map 0..1 to 0..1 and clamp their input.
- `ui.tween{ from, to, duration, ease, on_done }` has `:value(now)`, `:settled(now)` and `:retarget(to, now)`, which continues from the current value without a jump. `on_done` runs once.
- `ui.spring(value, half_life)` smooths toward `:set(target)`, closing half the distance every `half_life` seconds. Use it for counters and live readings.
- `ui.ramp(roles, steps)` returns cached span styles that step through theme roles (default `focus → accent → info → muted → divider`), so fades follow the terminal palette over SSH. Two `#rrggbb` ends blend on truecolor terminals. A theme change rebuilds ramps.
- `ui.spinner(kind)` (`braille`, `dots`, `line`) picks `:frame(now)` from the wall clock, so dropped frames never slow it.
- `app:play(item)` counts a tween, spring or anything with `settled(now)` as motion until it settles. Read its value in an overlay; set `item.redraw = true` only when `draw` reads it, which relayouts every frame.
- Reduced motion: `REX_UI_MOTION=off` or `ui.set_motion(false)` makes tweens and springs return their targets and spinners hold a still glyph. Screenshots and tests can force it.

```lua
local width = ui.tween{ from = 0, to = 1, duration = ui.motion.slow }
function bar:overlay(lines, now, box)
  ui.place(lines, ui.label{ spans = ui.progress_spans(box.w, width:value(now)) }, 1, 1, box.w)
  return not width:settled(now)
end
-- On new data: app:play(width:retarget(new_value, os.clock()))
```

The Motion tab in [demo.lua](demo.lua) shows each easing, the spinners, a spring counter and the default ramp; Enter replays them.

### Loading states

- A component that is bound to a query returns `ui.loading_label()` while `q.status == "loading"`: one still, muted line. Nothing in the content area moves; the divider spinner already says work is under way. A refresh keeps the last data on screen.
- `ui.loader{ label = "Loading…" }` is the same line as a whole body, for a page that reads without a query. Swap it for the real view when the data arrives.
- To show loading only in the footer, use `ui.loader{ label = "" }` or set `loading_label = ""` on a list or table. Tables keep their column headings.
- A list, table or tree with no rows draws the same line under its real headings while a query that the page observes has no answer yet, or while `view.loading` is true. `set_items` ends it, also with no rows.
- A grouped list that is filled from several reads gives each group `loading`, a value or a function. While it holds, the group shows the line under its heading, also with `hide_empty_groups`, and the list never claims to be empty. Call `set_items` after each answer.
- While there is [work](#work-and-the-divider), the divider shows a spinner at its right end; the sweep crosses the whole divider with an eased six-cell head.
- Reduced motion holds the spinner on a fixed glyph.

### Navigation motion

- Tabs: switching tabs slides an accent segment along the rule from the old tab to the new one over `ui.motion.fast`. The rule is unchanged at rest, and a resize mid-slide drops the slide.
- Lists, tables and single-line trees ease the viewport over `ui.motion.fast` on Page Up/Down, Home/End and wheel jumps of more than one row. The selection and `view.top` (and so mouse hits) land at the final position at once; only the drawn rows move. Single-row moves never animate.
- To animate cells over finished rows, give the component an `overlay(self, lines, now, box)` that puts a node there with `ui.place(lines, node, x, y, width, height)`. It never makes a row wider.
- Both turn off with reduced motion. Tests that compare frames right after a tab switch or page jump should call `ui.set_motion(false)` for that comparison.

### Eased fills and rolling counters

- `ui.progress`, `ui.meter` and `ui.gauge` ease by default. Set `animate = false` to skip easing. They animate their fill toward each new value over `ui.motion.slow` with eighth-block cells; the label follows the fill. `ui.progress_spans(width, fraction, style, key)` does the same for custom rows when given a stable key.
- `ui.animate_value(key, target, { monotonic = false })` returns the eased value for any number. The key is the widget, or a name for a value without one. A widget holds its value itself, so nothing stays when it goes. The first value shows as is, so static screens never animate. A step backwards, such as a reset to 0 after a transfer, jumps unless `monotonic = false`.
- `ui.rolling(key, number, fmt)` rolls a counter toward each new number in either direction; `fmt` is a `string.format` pattern or a function.
- The app redraws every frame while any value is easing and stops when they settle. Reduced motion jumps straight to targets.

### Change highlight

Set `highlight_changes = true` on a list, table, tree or records view, or pass a `signature(item)` function that returns a string. Each `set_items` compares rows by ID with every row seen before, and new or changed rows fade from a teal glow to the row's own colours over `ui.motion.glow` (12 steps on truecolor, 5 on 256 colours, 2 on 16). The tint is an overlay on the cached frame, so the glow costs no relayout. The selected row keeps its selection colours.

- The first rows a view receives are the baseline. Filtering, sorting and folding a tree never glow; wrap other view-only rebuilds in `view:quietly(view.set_items, items)`.
- `view:changed_rows()` lists the IDs still glowing, for a "3 new" badge. Removed rows simply disappear.
- The default signature joins a table's cell texts, or a list item's label and detail. Pass a function for records and trees whose rows render more than that.
- Reduced motion turns the highlight off.

### Auto-refresh

Data refreshes with `every` on its [query](#queries). For periodic work that is no read of data, declare a cadence instead of counting seconds in `on_tick`:

```lua
ui.app{ ..., auto_refresh = { every = 2, run = function(app, reason) return check_watcher(app) end } }
```

- `run(app, "auto")` defaults to `on_refresh`. Return true only when data changed; the divider then pulses once.
- It never overlaps a running refresh, and waits until 0.5 s (`defer`) after the last key so input never queues behind a read.
- After `idle_after` (60) seconds without input the interval becomes `idle_every`, or `every × idle_factor` (5). While the pane's window is not the one its session shows, it is `hidden_every` (30); visibility is checked every 5 s, and every second while hidden. A key or regaining visibility after a backoff refreshes at once.
- The run loop checks it on every pass, so fractional intervals work. `ui.refresh_interval(app, clock)` returns the interval in force and `"active"`, `"idle"` or `"hidden"`.
- A modal or an `on_key` handler that consumes `"refresh"` takes precedence. Return false to let the application handle it.

### Motion and live data checklist

Every plugin view should get these from the toolkit rather than its own code:

- **First load:** `ui.loading_label()` while a query has no answer yet, or an empty list, which shows the same line by itself. "Loading…" shows only on a view's first read; refreshes keep what was on screen.
- **Live lists and tables:** `highlight_changes = true` or a signature of the fields the row displays, so new and changed rows glow once. Key rows by string IDs (`id_of`).
- **Data:** the calls under [Data](#data), for reads, writes and searches.
- **Polling:** `every` on a query. Never fetch from `on_tick`. Use it only for clock-driven text such as "5m ago".
- **Commands:** in the `fetch` of a query or the `run` of a mutation, never a blocking `rex.exec` in a key handler or tick. The divider spins while one runs.
- **Counts and meters:** `ui.progress`, `ui.meter`, `ui.gauge` and `ui.rolling` for numbers that move. Show "Scanning…" or "Loading…" instead of a zero before the first result.
- **Actions:** every key that does something answers with `app:notify` (success, error with the recovery key, or progress).
- **Navigation:** tabs, page scrolling and refresh animate by themselves. Don't add motion that loops forever, except content that is itself live.
- **Check it:** `screens.py <plugin> --burst 30 --burst-key <key>` for each motion (open, Tab, PgDn, Ctrl+R, a data change), and `REX_UI_MOTION=off` for the still frames tests compare.

### Action feedback

Confirm an action in the pane that started it with `app:notify(text, options)`. The notice uses the divider above the footer. When there is no room for a divider, it shares the footer with **⌃P Actions**.

```lua
app:notify("Copied ~/.dotfiles/install.sh", "success")
app:notify("Cannot read Git data · ⌃R to retry", "error")
app:notify("Copying 3 files", { kind = "progress" })
app:notify("Moved 2 files to Trash", { kind = "success",
  action = { key = "Ctrl+Z", label = "Undo", run = function(page) restore() end } })
```

- `kind` is `success` ✓, `info` ℹ, `warning` ⚠, `error` ✗ or `progress` with a spinner. Each uses the role of the same name, with `danger` for errors and `accent` for progress.
- Success and info notices expire after 4 seconds, warnings after 6, and errors don't time out. Pass `ttl` in seconds to change this, or `ttl = false` to keep a notice until it is replaced.
- The next key dismisses any notice except progress, so the hints come back once the user moves on. A progress notice stays until another notice replaces it. Call `app:notify(nil)` to clear it.
- An `action` adds its key and label after the text, for example `· ⌃Z Undo`. The key works while the notice shows. Name a control key as `Ctrl+Z`.
- Write the text as the outcome, with counts, for example "Copied 3 files". End an error with the recovery step.
- The run loop calls `app:expire_notice(now)`, which expires the notice and advances the spinner. `app.notice_moving` is true while a progress notice animates.

### Empty states

Tell the user what to do next when a list, table, tree or group has nothing to show. Set `empty` on the collection, or on a `ui.grouped_list` group, to a string or to a table:

```lua
empty = { title = "No pinned addresses", key = "F2", hint = "Pin selected" }
```

- The title is drawn muted. The key and hint go on the next line, or after the title for a group heading. Add more steps as `actions = { { "↵", "Open" }, { "Esc", "Clear filter" } }`. Steps that don't fit are left off whole. `short` replaces a title that is too wide, and `art` still works with `center_empty`.
- A filter with no hits reads "No matches for “query”" with **Esc Clear filter**. To offer a better next step, pass a function `empty(view, query)` that returns the state. Esc is appended when it is missing. [Terminal Browser](../../plugins/browser/viewer.lua) offers to open the typed text.
- Start with a plain verb, keep it under 60 characters, and don't blame the user. `ui.empty_state(spec, query, view)` returns the resolved state for custom drawing.

## Pane sizes

### Wide panes

`ui.breakpoint(w, h)` names the pane width: `xs` below 60 columns, `m` up to 119, `l` from 120 and `xl` from 200. Its second and third results are `short` (under 16 rows) and `tall` (40 rows or more). Set `compact_max` on `ui.app` to override the last compact column for that pane. For example, Files uses `compact_max = 50`, so normal layout starts at 51. The app sets `app.size` before `before_frame` and `on_layout` run, with `name`, `short`, `tall`, `width`, `height` and `size:at_least("l")`.

Set `on_details = function(app, item) ... end` to open a dedicated reader for the selected row. The toolkit handles **Ctrl+D**, the Details hint, the Actions entry and the current search result. Files uses this form on every tab and keeps the primary list full width.

Use `ui.split` for optional inline details. Share a checkbox from `ui.details_toggle` between the footer and split. The toolkit binds **Ctrl+D** while the control is available. The default is off. Hiding the split cancels pending selection updates. Use `on_hide` to cancel any active detail read.

`ui.preferences(plugin)` stores one boolean per key under `${XDG_STATE_HOME:-~/.local/state}/rex/toggles/<plugin>` on the viewer host. Bind a checkbox after defining its change handler and before the first load. `prefs:bind(control, key)` defaults to the control’s action name. Use distinct keys for independent tabs. Restoration sets `checked` without firing the handler. Use `prefs:get(key, default)` and `prefs:set(key, value)` for toggles drawn without a checkbox. A choice holds at once and is written in the background, in order. The page on screen says when that fails, so callers have nothing to check. For isolated tests, pass a temporary root or `false` as the second argument to `ui.preferences` for in-memory settings.

```lua
local prefs = ui.preferences("notes")
local details = ui.details_toggle(prefs)
local preview = ui.rich_text{ paragraphs = {} }
local body = ui.split{
  master = notes, detail = preview, toggle = details,
  ratio = 0.42, min_master = 40, min_detail = 30, breakpoint = "l",
  collapse = "below",            -- or "hidden" to keep Enter opening a child pane
  detail_height = 12,            -- rows when stacked; a function(split, height) also works
  on_select = function(split, item) preview:set_content(describe(item)) end,
}
local page = ui.app{
  body = body, focus = notes,
  option_strip = ui.option_strip{ details }, -- or include details in the active tab’s options
}
```

- From the breakpoint up, the panes sit side by side with a one-cell rule in the `border` role and a gutter cell. The master takes `ratio` of the width, but never less than `min_master` or so much that the detail gets fewer than `min_detail` cells.
- Set `min_side_height` to drop the detail in short panes even when they are wide.
- Below the breakpoint, `collapse = "below"` stacks the detail under the master behind a horizontal rule. `"hidden"` drops it, and short panes drop it too. Read `split.mode` (`side`, `below` or `hidden`) when drawing.
- `on_select` runs right away for the first selection. While the selection keeps moving it waits until the selection has rested for 120 ms (`debounce`), so arrow-key scrolling stays smooth. The timer requests a redraw when it settles. For syntax-highlighted previews, set `cache_rows = true` on `ui.rich_text` to reuse rendered lines while moving through the list. For a preview that has to be read, let the detail draw a [query](#queries) with the selected item in its key.
- **Tab / Shift+Tab** move focus between focusable widgets in either pane. The master keeps its filter, selection and scroll position, and the mouse reaches both panes.
- Any container can do the same: give it `arrange(self, w, h, app)`. The layout calls it with the container's box size before placing children. The **Split** tab in the [gallery](demo.lua) shows the split at any pane size.

### Compact panes

Phones show Rex panes about 46 to 50 columns wide, and a keyboard can leave 20 rows. `ui.compact(w)` is true below 60 columns by default (breakpoint `xs`). Design that size as its own layout, not a squeezed desktop one:

- **One line per row.** Drop second lines, bylines, ID numbers and meters from rows; a mark and its colour carry the status, and a bare count (`12/14`) replaces a bar.
- **Progressive detail.** A stacked preview shows the full title, one status line and as much description as fits, in no more than about 30% of the height. Comments, history and the rest wait behind Enter.
- **Full width for text.** Use headings over values, not a label column beside them.
- **Tabs** with `compact = ui.compact` show the active label beside the other icons in mobile view. Without icons, a `‹ Label ›` pager switches tabs.
- `ui.compact()` without an argument asks about the pane the app last drew, so a widget in a narrow column of a wide pane (a side preview, a two-column document) keeps its desktop layout. Decide compact per pane, not per column.
- Check new screens at 48x44 and 46x20 (`tests/screens.py <plugin> --text-only --sizes 48x44,46x20`) as well as the wide sizes.

## Compose the screen

- `ui.column{...}` stacks children and `ui.row{...}` places them side by side. Set `gap` in cells. A column reads each child's `height`, a row reads its `width`. Unsized children share the rest using positive `weight` values, default 1. Give a row of buttons `height = 1`.
- Single-line controls default to one row. Lists, tables, file views and text viewers expand. A child with `hidden = true` takes no space. A function can compute visibility. Disabled controls are skipped during focus changes.
- Create widgets once. The constructor turns the options table into the widget. Update its properties or call its methods between frames. Indexes and mouse coordinates start at 1.
- The app handles terminal setup, resize, changed-line rendering, mouse routing and focus. **Tab / Shift+Tab** move focus. **Esc** closes Actions, dismisses a nested page or exits the root app.
- Use `hints` for a wrapped footer, `counter` for its right edge and `message` for a temporary warning. Each accepts a value or a function of the app. Set `shortcuts` to key and description pairs for **Actions**.
- Add raw key mappings in `keys`, for example `keys = { ["\18"] = "refresh" }`. `on_key(app, action, value, column)` runs before normal dispatch on the active page. Return true to consume it. `value` holds typed text or the mouse row. Ignore idle events unless you need them.
- `on_tick(app, now)` runs about once a second on the active page. Return true to redraw. Keep handlers quick. `app:push(another_app)` and `app:pop()` preserve underlying state.

### Leaves and components

Two kinds of widget make up every screen. A **leaf** turns content into cells: `ui.label`, `ui.cells`, `ui.spacer`, `ui.fill` and `ui.segments` in [text.lua](text.lua). It sanitizes, clips, colours and pads its own rectangle. A **component** builds a tree of leaves and other components and never writes a row, an escape code or padding itself.

```lua
local function person(opts)
  return ui.component(opts, {
    height = 1,
    build = function(self, width, height, focus)
      return ui.row{
        ui.label{ text = self.name, style = focus and "focus" or "text" },
        ui.label{ text = self.state, style = "muted", align = "right", width = 12 },
      }
    end,
  })
end
```

- `build(self, width, height, focus)` returns the tree for this frame. Return the child that holds the keyboard focus as a second value, and its caret and focus colours follow.
- `placed(self, boxes, width, height)` runs after the layout with the `x`, `y`, `w`, `h` and `node` of every child. Take mouse targets from these boxes, so that they match the drawing.
- Content is plain text or a list of spans, `{ text, style }`. A span with a `width`, and optionally `align`, is a column: it is cut or padded to that many cells. `fill` repeats a glyph over the free cells in place of blanks: `{ "", "divider", width = 12, fill = "─" }` is a rule. Use these instead of padding or repeating text yourself. Row renderers, such as `render` of `ui.records`, `ui.rows` and `ui.activity_feed`, return spans or a node. `ui.content(value, props)` turns either into a node.
- A component keeps child widgets that hold state, such as a field, and builds the rest anew in each frame.
- An overlay draws a node over finished rows with `ui.place(lines, node, x, y, width, height)`.

Use `ui.metric_spans(metrics, width, icons)` for a status row of totals. Each
entry supplies `icon`, `style`, `value`, and optionally `label` and `short`.
When the labels no longer fit, the icons identify the values. With icons
disabled, supply short unit names for the compact view.

Place `ui.summary()` after the list in a column. Set its `hidden` flag when space is tight. During layout, call `summary:set(width, available_height, totals, selection)` with the height available to the list and summary together. It stacks the two span arrays when needed. Use `counter = false` on the app when the summary also covers search results.

Use `ui.file_summary(entry, width, icons)` for the selected item in a Files
status row. It uses the same icon and color as the listing and shortens long
names to keep the file size or item type visible. Copy the original path.

Use `ui.path_spans(text, normal, highlight)` to highlight embedded paths and
recognized file names in a title. It preserves the original text, including
punctuation, and defaults to the accent color for paths.

### Forms and dialogs

Use `app:prompt` for one editable value and `app:confirm` for a decision. Use
`ui.form_field` in a larger form. Keep the same hierarchy in each plugin.

- **Title** names the action in bold in the top border. Set `card_title` and
  optionally `card_detail` on a card. The right-aligned count gets room before
  the title is clipped. Borderless forms keep a compact heading when it fits.
- **Label** names the value in a few words, such as “Destination directory”.
  Keep it above the input in the accent color, even after the user starts typing.
  Reserve the right edge for a short hint or lookup status.
- **Field** is the shaded row with a `›` marker. A muted placeholder shows an
  example or accepted format. It disappears when the field has a value.
- **Suggestions** appear immediately under the field. Keep focus and the
  caret in the editor. Highlight one result and show up to four at a time.
- **Supporting text** sits below the suggestions. Connect a context row to
  the field with a slim `│` spacer and a `╰─` branch. Use an accent icon, a
  muted label and two spaces before the value, as in `↗ From  /project/src`.
  Preserve the end of long paths. Keep instructions brief. Prompts wrap
  validation and save errors above the buttons and keep the field editable.
  Editing the value clears the error. While a dialog is open, transitions apply
  only to its contents. Resizing refreshes the dimmed background.
- **Actions** sit together on the right after one empty row. Put Cancel first
  and use a specific verb for the primary action. On very short screens the
  editor and controls take priority over spacing and supporting text.

```lua
app:prompt{
  title = "Open directory", verb = "&Open",
  label = "Destination directory", placeholder = "Path or ssh://host/path",
  help = { { icon = "↗", label = "From", value = source.path } },
  complete = ui.path_completion{ base = source, directories = true },
  validate = resolve_directory, accepted = open_pane,
}
```

#### Transfers

Use `ui.transfer_dialog(owner, opts)` for a source list and destination field.
Pass `title`, `verb`, `source`, `items` and `run(work, value)`. Each item has a
`name` relative to the shared source path and an optional `directory` flag.
The dialog shows the item count in the border, folds the list above the field
at 50 columns, and tracks completion on each row. `inspect(list, item, index)`
can show the exact paths. Use `source_detail` and `detail` for pane identifiers.

Set `value` and `read_only = true` to lock a chosen destination and start on
Cancel. For typed paths, supply `complete` from `ui.path_completion`. The same
dialog replaces completion with progress, locks the field and primary button
and keeps Cancel active. Use `work.exec` for yielding subprocesses, `work:step`
for counts, `work:log` for each outcome and `work.cancelled` at safe boundaries.
The plugin owns validation, transfer, cleanup and recovery. Return a summary
and optional list of errors, or `nil, message` to correct an invalid path.

#### Choosing a folder

`ui.pick_folder(owner, opts)` opens a card with the folders around `path`, which
starts selected in its parent. **→** and **←** expand and collapse, **Backspace**
goes up, typing filters, **Ctrl+H** shows hidden folders and **Enter** takes the
selected one. It reads the machine the viewer runs on.

```lua
ui.pick_folder(app, {
  title = "Open a folder's board", verb = "Open", path = current,
  source_block = rex.block_id, accepted = open_board,
})
```

`validate(path)` can return another path, or `nil, message` to keep the dialog
open. The dialog shows at once and reads its folders in the background, so
**Esc** always works. It starts at home when `path` cannot be read, and says why
with **Ctrl+R** to retry when neither can. `ui.file_view{ folders = true }` is the
same folders-only tree for a custom layout.

`ui.file_view` reads each folder through a query of the page that draws it. A
folder shows "Loading…" on its row until its first answer, and the reason when it
cannot be read. Old rows stay. For the folders of another place supply `listing`:

```lua
local listing = {
  key = { "files", "folders", machine }, -- the view adds the path and folders-only
  recover = 2, -- optional, as for a query: reads a folder that failed again by itself
  fetch = function(exec, path, folders)  -- waits only through exec; "" is the default folder
    return { status = "ok", path = resolved, home = home, entries = { { name = "src" }, { name = "a.txt", file = true } } }
    -- or: return nil, reason
  end,
}
```

`view:set_listing(listing, path)` moves the view to another place.
`ui.queries(host):invalidate(prefix)` reads the open folders of a place again after
a write.

#### Dialog sizes

`app:prompt`, `app:confirm`, `app:palette` and `ui.item_prompt` accept the same
four optional limits. They include the border and padding. Set minimums in
cells and maximums in cells or as percentages of the enclosing Rex pane.

```lua
app:prompt{
  title = "New file", label = "File name", accepted = create_file,
  min_width = 50, min_height = 12, max_width = 100, max_height = "70%",
}
```

On resize, each percentage rounds down to whole cells. The minimum wins if a
percentage falls below it. The pane itself is always the hard limit. Standard
dialogs use the configured maximum width and grow vertically with content.
For a custom `app:card(page, layout, opts)`, the layout callback receives
`page, max_width, max_height, min_width, min_height` in cells and returns the
outer width, content rows and whether to draw a border.

#### Field behavior

The optional `value` starts selected. `help` accepts a string or a list of strings
and label/value pairs. Enter or the primary button runs `validate(text)`. Return
the parsed value or `nil, message` to keep the form open. `accepted(value)` runs
after dismissal. When looking the value up takes commands, pass
`read(exec, text)` in place of `validate`. The form stays open and usable until it
returns, and typing or Esc drops the read. Esc cancels. With completion, use ↑/↓ to choose a match, Tab
or a click to insert it, and Shift+Tab to reach the buttons. When the matches
can't be read, Tab looks again and leaves the text as it is. Ctrl+Z undoes a
completion. Ordinary fields keep Tab for focus traversal.

For an inline form, add `local field = ui.form_field{ label = ..., complete = ... }`
to a column, focus `field.input`, and forward `on_key(page, ...)` to
`field:handle(page, ...)`. Read `field.input.value` on submission. A provider
`complete(text)` returns rows it knows at once, `{ { value = "...", label = "..." } }`,
or `nil, message`. When rows take a command, return a [query](#queries) whose data
are the rows. Labels are optional. The field asks 140 ms after typing, and other
text or closing drops the read. Rows of an earlier answer are offered at once and
replaced in place, with the highlight on the same row. When a new read fails they
stay, marked "Not up to date". Tab asks at once and takes the first row of a new
answer. It never takes an old row that was not on screen yet.

`ui.path_completion{ base = { path = dir, host = authority }, directories = true }`
resolves relative paths on the base host. Omit `host` for local paths and
`directories` to include files. Pass `hosts` for additional SSH aliases and
`where(location)` to reuse the pane's SSH options. The viewer reads OpenSSH
aliases locally. An explicit `ssh://host/` starts path lookup on that host.

`app:confirm(question, accepted, { verb = "Delete", danger = true, detail = lines })`
wraps the question and scrolls longer details with arrows, page keys or the
wheel. A list can also supply the question followed by its details. Cancel
starts focused. Esc cancels. Alt plus the marked letter or a click runs the
verb when both buttons fit. Reserve `danger` for destructive actions.

### Keep work in the dialog

For long operations, pass `run(work, value)` to `app:prompt` in place of the
validation and acceptance callbacks. Validate before writing. Return
`nil, message` to let the user correct the field. Return `summary, errors`
when finished, with a list of messages for any failures. Errors stay in the
card for review. Success briefly shows the final meter and returns focus.

Use `work.exec(argv, options)` for each subprocess. Rex polls it while the
dialog remains responsive. Call `work:step(label, done, total)` to update
the meter and `work:log(item, failed)` for each completed item. The field
and primary button are disabled while working. **■ Cancel** and **Esc** set
`work.cancelled`. Check it before starting each step and before publishing
a result. Let outstanding writes finish safely and clean up staging files.

For a batch, use `ui.item_prompt(owner, opts)`. Supply `title`, `verb`, `source_label`,
`source`, `items`, the destination field options (`label`, `value`, `placeholder`,
`complete`) and `run(work, value)`. Give each item a one-based `id` in processing
order and a `label`. Optional `icon`, `icon_style` and `style` set the glyph
and colors. Page keys and the wheel scroll long lists without moving focus
from the field. The count below the list tracks offscreen items.
After each item, advance `work:step`
before calling `work:log` so the result marks the corresponding row. For a
fixed destination, set `read_only` and supply `inspect(list, item)` to review
paths. Cancel starts focused in that case. The source list stacks above the
field at `compact_max` columns or less (default 50).

Custom cards use `app:card(page, layout)` and `ui.operation()`. Add the
operation to the body before the buttons, reserve `work:rows(width)` rows and
route keys through `work:handle(key)` while visible. Start with
`work:start(owner, page, cancel, primary, input, run)`. Pass nil for a
read-only review without an editor.

Return errors as they are. The operation escapes them on the screen, gives them
the free rows and scrolls the rest with the arrows, page keys, wheel and
scrollbar. **Ctrl+C** copies the summary and the errors in full, without the
line breaks of the screen.

Set `invalidates` on a prompt, `ui.item_prompt`, `ui.transfer_dialog` or
`ui.operation` to the query keys the work changes, or to a function that
returns them. They are read again after success, failure and cancellation.
An operation keeps going while another page covers its dialog, and closes the
dialog only once it is on top again. While it runs, `app:pop()` and closing the
viewer only ask it to stop, as Cancel does. The dialog and the viewer close when
the work has cleaned up, and stay when its result has errors or a reason. If the
viewer has to shut down, it waits for the running step and the cleanup, and leaves
errors on the terminal through `ui.sys.report`. So `run` must check
`work.cancelled` before each step that changes something and clean up after it.

`app:confirm(question, nil, { verb = …, run = function(work) … end })` does its
work in the dialog of the question. Returning nil and a reason shows the reason
there, and the question cannot be accepted again. Without `run` it closes first
and calls the function given.

When a question depends on something that can change, pass `check(exec)` to
`app:confirm`, `ui.item_prompt` or `ui.transfer_dialog`. The dialog opens at once
with "Checking…", and its action stays disabled until the check returns. For
`app:confirm` it returns the lines that replace `detail`, for the others `true`.
After nil and a reason the reason is shown and the action stays disabled. Keep
what the check found and let `run` refuse anything else. An item of
`ui.item_prompt` or `ui.transfer_dialog` can have `note()`, which returns text and
a style for its right end.

The operation and Tasks share `ui.activity_feed{ heading = fn, render = fn }`.
`heading(self, width)` returns the options of `ui.heading` or a node, and
`render(event, width)` the spans or the node of one row. Call `feed:update(scope, events)` with an oldest-first snapshot of
events with increasing IDs. Allow a row for the heading. New rows rise from
the bottom with a brief glow. Switching scope resets the animation, and
reduced motion displays updates immediately.

### Accelerators

The shared `accelerator` role draws the marked character in bold, underlined bright yellow on the surrounding background. A selected tab keeps its own text and background colours and marks the letter with bold and underline. Prompts and confirmations reserve **Alt+C** for Cancel and use the next available letter for conflicting verbs, such as **Alt+R** for Create.

Mark a letter or digit in a button, checkbox, selector choice or tab label with `&`. For example, `label = "P&rocesses"` underlines the **r**, and **Alt+R** selects Processes from anywhere on the active page. Use `&&` for a literal ampersand, as in `"Save && &close"`. Plain letters still reach the active editor or filter.

Choose a unique accelerator per page. The full label defines the key at every pane width. A plain `short` caption underlines the same letter when present. Options belong to their current tab, and a dialog owns its own accelerators. To show a marked label elsewhere as plain text, use the first result of `ui.caption(label)`.

### Command palette

**F1**, **Ctrl+P** or a click on **⌃P Actions** opens a searchable card of the active page's commands, grouped by section, each with its key on the right. The card uses up to half the pane height, including borders and footer. One blank line separates groups. Headings, gaps and commands scroll together between the fixed prompt and footer. **Tab** and **Shift+Tab** jump between groups. A proportional scrollbar appears on overflow, with one blank cell between the list and the track. Both cells return to the list when it fits. Drag its thumb or click the track to reposition the list. Use the same behavior with `ui.grouped_list{ continuous = true, scrollbar = true, ... }` or set `scrollbar = true` on a plain single-line list. Group shortcuts by purpose. Use Tabs, Navigate, Selection, Search, Rex or Panes for the shared gestures and keep plugin actions in their own sections. **F10** is an alias. Set `palette_title` to name the card and `palette_enabled = false` during a modal edit or confirmation. Type to filter by label, key, alias, section or description, **Enter** runs, **Esc** clears the query and then closes. Use a short verb or phrase for each row. For shortcuts that need an explanation, use `{ "F5", "Open the board on the new host.", short = "Switch board" }`. One blank row separates the list from the help text. The card shows up to two italic lines of help for the current selection and searches the full text. Recently used commands lead an empty query. Call `app:palette{ title = "Actions" }` to open it from your own key.

Commands come from `actions = { { label = "&Archive", key = "Alt+A", section = "Files", run = fn | action = "archive", enabled = fn, reason = "Needs a remote" } }` (a list or a function of the app), then from footer hints whose key is bound to an action, then from `shortcuts` entries that carry `action`. Disabled commands stay listed, dimmed, with their reason. Give an action a `description` when its label needs an explanation below the list. Use `menu_only = true` on a bound hint to include it only in the palette. Other shortcut entries describe the matching command or appear as reference rows for gestures and navigation.

### Footer hints

A hint is `{ key, label, ink }`. Regular keys use `key`. For toggles, set `checked` to a boolean on the hint or action. The shared `ui.shortcut_style` colors the key green when on and amber when off in both the footer and Actions. Omit state dots. An explicit command with the same `action` as a hint inherits its state. Reserve `"danger"` for destructive keys. The formatter `ui.key_label` shows `Ctrl+X` as `⌃X`, `Enter` as `↵`, `⎋` as `Esc`, and `Alt+X` as `⌥X` on macOS only, in footers and in Actions. Set `ui.mac` to override the platform guess.

Keep the footer focused on navigation and core commands. It orders available hints as **⌃P Actions**, **Tab**, **/**, arrows, **Enter**, **Esc** and core commands. Function keys within the core commands sort numerically. Use `actions` for secondary commands. Their key bindings stay active.

Set `navigation_hints = false` on a page to hide routine navigation reminders in its footer, including during search and in Actions. The standard view, move and tree hints carry `navigation = true`. Apply the same flag to custom reminders. Bindings and shortcut descriptions remain available. Pushed pages inherit `navigation_hints` and `compact_max` unless they override them.

Set `priority` from 1 (essential) to 3 (optional). The footer drops the highest number first, the later hint on a tie. Essential hints can take a third row. The footer prioritizes **⌃P Actions**, **Esc Close** and **⌃R Refresh**. A narrow row can show just the key beside the counter. Root screens add **Esc Close** unless a hint already uses Esc. Refresh appears when the page supports it, including during source searches. Set `close_hint = false` on an app whose Esc does something else.

Use plain captions in the footer, for example `{ "F2", "Save", "success", action = "save" }`. Press **F2** or click the hint to save. Footer actions and toggles ignore accelerator markers in legacy captions. Hints without an action display their text literally.

### Shortcut descriptions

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

Pass this table as `shortcuts` to `ui.app`. In Actions, **Tab / Shift+Tab** move between groups. **Ctrl+U** or **Esc** clears the query. With an empty query, **Esc** returns to the underlying view with its filter intact. The selected row shows the shortcut and its description below the list.

### Type to filter

Set `search = view` on `ui.app` for a list, table, records, tree or file view. The toolkit adds the footer hint, shortcuts in Actions and an editable field at the top right while a filter is active. It shares the first row with tabs, a status bar or a file path. Views without a header gain a temporary row above the results. Search handles input before `on_key`. Bind actions to control keys or Enter. When the active view has a provider, a typed `/` switches the current list into source search with the current filter as its initial query. On a list with shortcuts and no provider, **/** reveals the empty local filter. Pasted slashes, slashes in the source field, and slashes in text editors are literal.

**↑/↓** navigate results and **Enter** activates the selection. **←/→** move the cursor in an active filter. The field supports paste, mouse selection, **Ctrl+A**, **Backspace** and undo. Set `filter_select_all = false` on a page that reserves **Ctrl+A** for a command even while filtering. **Esc** or **Ctrl+U** clears the filter. The next **Esc** goes back or closes the pane. Refreshing with `:set_items()` retains the current filter. Set `search_text(item)` on the collection to decide which fields match.

For a permanent input with its own submit action, use `ui.search_field(list, { placeholder = "…", select_first = true })` as in the [browser picker](../../plugins/browser/viewer.lua). It connects a standard field to the same collection filter.

### Source search

Set `view.source_search` to a provider or a function returning one for the current selection. A picker with its own input can use `app.source_search`, set `view` to the results collection and `input` to its header field, and return nil while editing an address. The shared field searches after 250 ms without edits. Results appear in the current collection's space, alongside its tabs and controls. Enter opens the selected result, Ctrl+R retries a read, and Esc cancels it and restores the local filter and selection. When a retry fails, its earlier results stay in use with the reason. After new text, or `app.source:schedule()` for an option that changes what is searched, a failure clears them. Return the same item fields that the normal view draws. Search reuses its row formatter, icons, colors, previews and table columns. Tree matches use the leaf renderer without ancestor guides. A record renderer receives `(item, width, selected, height, flat)`, with `flat` true for source matches. A custom layout can implement `view:source_results(opts)` to create its own results widget with independent selection and scroll state. Supply `copy(item)` for the clipboard value, or `label(item)` for a plain text label. Use a stable `id` on paged results. A row that comes again with a later page or a retry takes the place of the older one, and the selected row stays selected.

```lua
view.source_search = {
  title = "Address history",
  label = function(item) return item.url end,
  open = function(item) open_url(item.url) end,
  fetch = function(exec, query, cursor)
    return ui.search_json(exec, { "python3", history_path, "search" }, { stdin = query, timeout = 4 }, rex)
  end,
}
```

- `fetch(exec, query, cursor)` runs as a [query](#queries) of the page, so each command it runs through `exec` suspends it. Return `{ items, problem, next }`, or nil and an error. Set `problem` when some rows could not be read, and `next` when there are more. The next page is read with that as `cursor`.
- Every read is a new question. Its answer is never shared, kept or read again by itself. New text, Esc and another tab cancel it. An answer that arrives under a dialog is shown when the dialog closes.
- `scope()` returns what the search is about besides the text, as a query key, such as the host and the folder. When it changes, the old rows can't be opened, copied or continued, Enter says `moved`, and the search starts again. It is called on every pass, so it only looks at values that are at hand.
- `ui.search_json(exec, argv, options, rex)` runs a command that prints `{items, next_cursor, error}` as JSON and returns what `fetch` returns. `argv` can also be a `backend.request`.

A list that the viewer holds completely needs no read of its own. Supply `rows` in place of `fetch`:

```lua
list.source_search = {
  title = "Notes", gone = "Note is no longer available",
  rows = function() return list.items, problem end,
  open = function(item) open_note(item) end,
}
```

- `rows(page)` returns the rows and the reason when a refresh failed. Return the same table until a row changes, since a new table is what makes the search look again. Return nil while the list has nothing to show, and the list itself appears.
- Every whitespace-separated word has to occur in the text of a row, in any order and case. The text comes from `search_text` of the provider or the view.
- Opening the search and Ctrl+R refresh the queries of the page. Open results follow the rows, and keep the text and the selected row.
- `open` gets the row as the list has it at that moment. When the selected row is gone, Enter, Copy and Send show `gone` once and do nothing, also not with the row that took its place.

Use `fetch` for a source that is larger than what the viewer holds.

For multiple views, pass a function that returns the active collection. Return `nil` while an editor, form or confirmation owns input.

```lua
search = function()
  if not editing then return pages[tabs.index] end
end,
```

### Adapting a live sidebar

- Use `before_frame(app, width, height)` to set hints, header text or visible columns before footer sizing. Use `on_layout(app, width, body_height)` to hide optional details after the footer has taken its space.
- Set `counter = true` when the root widget provides `:counter()`. A wrapped text view counts visible-width lines and updates its position after a resize. For a composite screen, supply a counter function.
- Set `wheel_select = true` on a list or table to move the selection as the wheel scrolls. By default the wheel only scrolls the viewport.
- A table column accepts `min_columns` to hide it and all following columns below a total table width. A formatter receives `(value, item, cell_width, selected)` and may return text or an array of styled spans. A style function receives `(item, value, selected)`. Set `row_bold(item, selected)` on the table to emphasize an entire row while preserving each cell’s colors.
- Activity’s [Processes tab](../../plugins/activity/processes.lua) uses multiline records and a shared CPU chart to keep a process and its details together. Its [Ports tab](../../plugins/activity/ports.lua) combines shared search and an editable table. [Notes](../../plugins/notes/viewer.lua) uses `ui:viewer_panes(rex)` to open a multiline editor below the list. The editor starts a draft or reads the note by ID, and the list refreshes independently. [Activity](../../plugins/activity/viewer.lua) builds a dashboard from cards, chip grids and plots, and samples with queries, so slow commands never block input.

## Find the work pane's machine

A local Rex terminal that runs plain `ssh host` still reports the local shell's directory through `list_dir`. Use `ui.host.where(rex, work_block, previous)` to decide which machine and directory a plugin should show. It reads the pane's process chain, replays the client's own ssh options through `ssh -G`, and takes the remote directory from OSC 7 or the remote shell's title when the ssh client owns them.

```lua
local where = ui.host.where(rex, rex.args.work_block)
-- where.kind: "local", "ssh" or "unreachable"
-- where.label: "Local", or the destination as typed ("rigbox", "devbox")
-- where.cwd: the directory on that machine; nil when unknown (use the remote home)
-- where.ssh: { argv = replayable options such as -F/-J/-p/-o, dest = "rigbox" }
```

- `id` is a stable key per machine (`local`, `ssh:user@hostname:port`), `cwd_source` is `osc7`, `title`, `process`, `list_dir` or `home`, and `hostname`, `user`, `port`, `controlpath` and `jump` come from `ssh -G`.
- Pass the previous result to reuse its parsed client while the same ssh process runs. A repeat costs the pane's `process` call plus a `pwd` or `title` read. `ui.host.same(a, b)` tells whether the machine or directory changed.
- Remote shells rarely send OSC 7 over ssh, so the title (`user@host: path`, as this repository's `.zshrc` sets it) is the usual source. A title path can start with `~`.
- `sh -c 'ssh …'` wrappers resolve through the title's owner. mosh and Eternal Terminal report `kind = "ssh"` without `ssh`, since their sessions cannot be replayed.
- The parsers are exported for tests: `parse_ssh_argv`, `parse_ssh_config`, `parse_uri` and `parse_title`. [tests/ui_host.lua](../../tests/ui_host.lua) covers them, and `tests/ssh_rig.py` starts a private sshd for live checks (`tests/screens.py --ssh rigbox`).

### Show it and follow it

```lua
ui.host.follow(app, { block = rex.args.work_block, on_change = function(app, where) reload(where) end })
header.segments = function(_, w) return { ui.host.segment(app.where, w), { text = app.where.cwd or "~", tail = true } } end
```

- Every plugin shows **how** it works next to **where**, with one shared route badge. `ui.host.mode(where)` names the mode:
  - **Local**: the viewer and the data are on this machine.
  - **Rex → devbox**: the viewer was bundled to another Rex host (`ui.remote`) and runs beside the data there.
  - **SSH → rigbox**: the viewer runs here and reaches the host with commands sent over SSH. A nested hop or container reads `SSH → rigbox › web`.
- `ui.host.segment(where, width, icons)` is the destination as one Powerline segment for `ui.status`, `ui.rule` or tab divider segments. Put it first, in the same place in every plugin. `ui.host.badge(where, width, icons [, name])` returns the same badge as spans for a rule or divider badge; `name` follows a Local badge with the machine's name. Local, SSH, a container, another Rex host and an unreachable pane each have their own icon and color. The text takes up to a third of the width, keeps the arrow while the innermost name fits beside it and hides below `ui.host.badge_min` (40) columns. `ui.host.label(where, width)` gives the bare text, for messages.
- `ui.host.route(where, width, opts)` adds where the viewer runs, as Tasks shows its board: `Local › SSH → rigbox`. `opts.name` names this machine, `opts.alias` follows an SSH destination in parentheses and `opts.origin = false` leaves the origin out. Narrow widths drop the origin first.
- Data that does not follow a pane uses `ui.host.here()` (this machine, or the Rex host of a bundled viewer) or `ui.host.remote_place(dest [, arrow])` (an SSH destination the plugin reaches itself, or another way there such as `"Mesh → "`), as Files does for a browsed location and Notes for its store. `here()` never runs a command. The badge of a bundled viewer reads **Rex host** until a query has found the machine's name, so call it in every frame and do not keep the result. A script that can wait uses `ui.host.local_name(rex)`. Text in a frame that names this machine, such as a title or an action, uses `ui.host.machine_name()` in every frame. It is nil until the name is known, which on a Mac is a moment after the first frame.
- `ui.status` passes its room to a `segments` function as the second argument.
- `ui.host.follow(app, opts)` sets `app.where` and looks the pane up again in the background every `opts.interval` seconds (1). Pages that follow the same pane share the lookup. `idle_every`, `idle_after` and `hidden_every` slow it down as in a query. By default it only slows down while the pane is hidden. Nothing waits for the first lookup: `app.where` starts as the place another page has found, or as a `pending` one, and `on_change` delivers the first answer. `ui.host.where` looks the pane up at once and holds up its caller, so use it in an `init.lua`, or in a fetch or mutation with that one's `exec`. When the machine changes, the divider pulses, a 3 second notice says "Now on rigbox" or "Back on Local", and `on_change(app, where, previous)` reloads the data. `on_cwd` handles a changed directory on the same machine. `app.host` remains the Rex host table. Following skips the nested-layer scan unless `opts.layers = true`. A page that looks the pane up itself and then shows that place passes it to `ui.host.found(app, where)` instead of setting `app.where`, so that the next lookup is compared with it.
- A place can be unknown: `pending` before the first lookup has answered, `unreachable` when the pane can't be read. Neither ever stands for this machine. `ui.host.known(where)` tells, and `ui.host.command` returns nil and a reason for them. Pass such a place on instead of turning it into nil, since no place means this machine.
- `ui.host.ready(app)` says whether an action may be offered now. When a pane is lost, `app.where` keeps the last place for display and `ready` is false.
- `ui.host.verify(exec, app, id)` is the first step of an action that changes something. Call it in the mutation with the `where.id` the user agreed to. It looks the pane up again without any cache and returns the place, or nil and a reason. Use the returned place for every further step, and send nothing on nil. A page that follows no pane keeps its own place.

### Layers inside a session

`where` also follows what runs inside the pane: a jump host (`-J`, `ProxyJump`), a second `ssh` typed on the first host, `sudo`/`su`, and `docker`/`podman exec`.

- `where.jump` comes from `ssh -G`. Commands replay it with the pane's options.
- A nested hop or container is added to `where.via`, and `where.chain` reads `rigbox › inner`. `ui.host.command` runs through every layer: the inner hop with its own configuration and keys on the first host, then `docker exec -i`. `where.kind` becomes `"container"` for an exec, and `where.id` includes each layer.
- `sudo`, `su` and a remote root title set `where.user` and `privileged` and keep `login_user`. Commands still run as the login user unless a plugin adds `sudo` itself.
- To find a nested session, the toolkit reads the client's TCP port (or its ControlMaster's port) and scans `SSH_CONNECTION` in process environments on the first host. A scan costs 0.3 to 2 seconds on a busy host. It runs on the first resolve, at once when the title's user or host changes, and otherwise at most every `ui.host.discover_interval` seconds (10). Call `where` from a background read when that matters.
- Limits: the scan needs Linux `/proc` and GNU `grep -z` on the first host. A ProxyJump client, or a master shared by several panes, cannot be attributed. `where.confidence` is then `"outer"`, and `where.chain` ends in `› ?` when the title names another host. Only one nested layer is followed.

### Run commands there

```lua
local status = {
  key = { "git", "status", where.id, where.cwd or "." }, every = 5,
  fetch = function(exec)
    local result, err = ui.host.exec(where, { "git", "-C", where.cwd or ".", "status", "--short" },
      { exec = exec, timeout = 8 })
    if result and result.ok then return result.stdout end
    return nil, result and result.message or err or "Cannot read the working tree"
  end,
}
```

- `ui.host.exec(where, argv, opts)` runs a command there. In a query or mutation pass its `exec`, as above, so that nothing waits. A failed result has a `reason`, such as `"auth"` or `"timeout"`, and a `message` for the user.
- `ui.host.command(where, argv, opts)` returns argv unchanged for a local pane. Over SSH it replays the pane's options, sets `BatchMode` and a 5 s `ConnectTimeout`, and quotes each word for the remote shell. NUL bytes are rejected. `opts.interactive` allocates a terminal and allows prompts, for an editor pane. `opts.mux = false` opens a plain connection.
- Reads reuse one connection. When `ssh -O check` finds a live master in the user's own configuration (checked once a minute), commands ride it, so hosts that need a password or a security key work after the user signs in once in the pane. Otherwise the toolkit keeps a private master for 10 minutes in `$XDG_RUNTIME_DIR/rex-ssh-<uid>`. On the rig a second call takes about a tenth of the first.
- A master serves every login to the same user, host and port, whatever key the pane used.
- Without `opts.exec`, `ui.host.exec` wraps `rex.exec` and holds up its caller. `ui.host.start` wraps `rex.exec.start`. Work on the far side runs through the plugins' Python backend (`require("dot.backend")`, see `docs/backend.md`), not inline scripts.
- Preparing a remote command can take as long as the command: the look for a master, the build and the first upload. In a viewer run `backend.run(backend.through(target, exec), …)` in a query, mutation or effect, or pass `backend.request(target, plugin, args, opts)` to `ui.search_json` in place of an argv. `backend.command` with `rex.exec` holds up the input loop.
- `ui.host.classify(result, err)` names an SSH failure: `auth`, `hostkey`, `timeout`, `refused`, `resolve`, `unreachable` or `missing-tool`, plus a short message for the footer. `ui.host.exec` stores both on the result. `ui.host.destination(authority)` validates a URI authority, and `ui.host.quote(word)` quotes one shell word.

| Constructor | Options and behavior |
| --- | --- |
| `ui.label` | One row of text. `text` string or function, or `spans` as a list or function of the label and its width. `style`, `align` left, center or right, `background`, `bold`, and `tail = true` to keep the end of a long text |
| `ui.cells` | One row of cells from left to right, each `{ text or spans, width, align, style, tail }`. `gap` separates them and `background` fills the row. A cell without a width takes the rest. Use it for rows that repeat, such as table rows |
| `ui.spacer` / `ui.fill` | Empty cells, and one `glyph` (`─`) repeated in a `style`. Both take any size, or share the free space |
| `ui.segments` | Powerline `segments` as in `ui.status`, with `icons` and an optional `divider` style |
| `ui.heading` | A bold `title`, a rule and an optional `detail` in one row, with optional `icon`, `inset` and `style` |
| `ui.status` | `left` and `right` strings, span arrays or functions. For a segmented left side, pass `segments` as a list or a function returning one. The right side takes priority |
| `ui.rule()` | Horizontal divider with optional `style`. Supply `badge` for right-aligned spans and `left` for a summary. Both accept functions of available width. The summary takes priority when both cannot fit. Use `segments` alone for a Powerline strip. |
| `ui.section` | A horizontal rule connects the `title` to optional right-aligned `detail` text when it fits. Pass a function for live detail. The heading includes one blank row below it. Tight columns reclaim that row for content. Wrap an existing status or rule in `ui.section_header(widget)` for the same spacing. |
| `ui.sparkbars(samples, width, height, ceiling, opts)` | Returns the spans of each chart row, top first, with eight vertical levels per cell. Pass a fixed ceiling to compare charts. `opts.style` colours them. Set `bar_width` and `gap` in cells for wider, spaced bars. |
| `ui.sparkline(samples, width, ceiling, style)` | The spans of one such row for nonnegative measurements, oldest first. Omit the ceiling to scale to the visible peak. |
| `ui.progress` | `value` fraction or function, `style`, optional `percent = false` |
| `ui.progress_spans(width, fraction, style)` | The same progress bar embedded in a table row, tree or selectable document. The bar fills its last cell when the work finishes. |
| `ui.meter_spans(width, fraction, opts)` | A bar with 1/8-cell precision on a faint track (`░` on 16-colour terminals). `style` colours the fill (accent), `ramp = true` colours it by value from `chart_1` to `chart_4`, `done` styles a full bar, and `track = false` leaves the rest blank. `percent = "inside"` uses a `░` track and centres the percentage in bars at least five cells wide. The fill continues behind the digits. Any positive value shows at least an eighth. Only a full bar reads 100%. |
| `ui.meter` | One-row widget with a `value` fraction or function and the options of `ui.meter_spans`. Set `percent = true` for a percentage to the right or `percent = "inside"` for a centred one. |
| `ui.gauge_spans(width, fraction, opts)` / `ui.gauge` | Label, bracketed meter and value in one row, `CPU ▕████▍     ▏ 42%`. `label`, `value` text (the percent by default; `detail` on the widget, which may be a function of the fraction), `label_width` and `value_width` align a stack of gauges, plus the meter options. Brackets go below 12 cells and the label below 8, so the bar and value survive in a 46-column sidebar. |
| `ui.spark_spans(samples, width, opts)` | A styled sparkline, oldest first and right-anchored, that never draws past `width`. `ceiling` fixes the scale, `ramp = true` colours each bar by its level, otherwise `style` |
| `ui.braille_spark(samples, width, opts)` | A one-row braille line with two samples per cell, newest at the right edge. Takes the same `ceiling`, `ramp` and `style` options. |
| `ui.ramp_style(fraction)` | The theme role (`chart_1` … `chart_4`) for a value on the low-to-high load ramp. |
| `ui.button` | `label`, `style`, `focus_style`, `on_press(button)`. Enter, Space or click |
| `ui.checkbox` | `label`, `checked`, `on_change(box, checked)` |
| `ui.selector` | Inline choices with `items`, `index`, `on_change(selector, item, index)`, `:select(i)` and `:current()` |
| `ui.field` | Single-line UTF-8 editor with `prefix`, `placeholder`, `value`, `on_change(field, text)`, `on_submit(field, text)`. Ctrl+U clears. `:set(text)` changes the value silently |
| `ui.text_view` | Scrollable wrapped text. Supply a string, a list of paragraphs, or a function returning either. Each paragraph can be a string or `{text, style}`. Wrapped lines keep the paragraph style. Use `word_wrap = true` to break prose at spaces while keeping line breaks, and `scrollbar = true` for a draggable track on overflow. A custom `render(value, width, height)` returns rows, each a string, a list of spans or a node, and optionally a click handler receiving the document row and column. It can also return a node with a `height`, such as a column of cards. The view scrolls it and passes clicks to the charts in it. Also supports `style`, `focus_style`, `line_style(line, index)` and `top` |
| `ui.field_list` | A field group inside `ui.rich_text` paragraphs. Supply `icon`, `label`, and either `value` (text, a number, a boolean, or styled spans) or `transition = { before = "open", after = "done" }`. Transitions align the old value, arrow and new value in columns. Small panes wrap values below their labels. Optional `gap = true` adds a blank line. Copying omits icons and layout padding. |
| `ui.detail_document` | Builds selectable paragraphs from a title, byline, fields and ordered sections. Each section accepts a title, fields, list items and paragraphs. An optional `on_open` callback makes its heading clickable. The viewer binds the displayed `shortcut` and exposes it in Actions. The shortcut, ↗ and the blank row below the heading stay out of copied text. Empty sections take no space. |
| `ui.rich_text` | Selectable, read-only text. Supply `paragraphs` as a list of strings or lists of spans, e.g. `{ "Message", { { "+3", "success" }, " lines" } }`. Use `:set_content(paragraphs)` to refresh. A field with `on_open` activates on Enter or mouse release anywhere on its wrapped rows. Dragging selects text. Pass `true` as the second argument to retain the viewport and caret position when live text changes. `word_wrap = true` wraps at spaces and `max_width` limits the reading width in terminal cells. |
| `ui.editor` | Multiline UTF-8 editor with soft wrapping, undo and click positioning. Pass `value`, `on_change(editor, text)` and `word_wrap = true` to wrap at spaces where possible. `:set(text, cursor)` resets undo and takes a byte offset |
| `ui.document` | Fixed title field, divider and word-wrapped multiline body. Pass `value`, `title_hint`, `placeholder`, `on_change(document, text)` and `on_copy(document, text)`. Use `:set(text)` to open another document |
| `ui.split_document(text)` | Returns the title, body and first line ending. A single line gives an empty body and no separator. Additional line breaks stay in the body |
| `ui.list` | Items may be strings or records with `label`, `badge` (a one-cell styled span at the start of the row), `icon`, `detail` (text, or spans that take `detail_style` where they have no style), `style`, `icon_style`, `detail_style`, `after` (styled spans that follow the label). Use `format(item, index)` to adapt data |
| `ui.grouped_list` | List items under ordered headings. Each group has a unique `id`, a `title`, and optional `empty` text. An `optional` group shows only when it has items. Groups share the rows in proportion to their size; a group that cannot show every row puts “+N more” on its heading, and its window follows the selection. Return a group ID from `group_of(item)`. |
| `ui.tabs` | Compact tabs with per-item `label`, `short` and `icon`, per-tab controls, optional `divider_badge` or `divider_segments`, and `on_change(tabs, item, index)`. Set the app’s `option_strip` to show checkbox shortcuts in its bottom action bar. |
| `ui.records` | List navigation with multiline styled rows from `render(item, width, selected, viewport_height)` |
| `ui.load_more_row(label, err)` | Renders an inline paging action in a record list or tree. The label defaults to **↓ Load more**. An optional error appears below the action so the user can retry. |
| `ui.tree` | Nested records with stable IDs, expandable groups and a filter that searches hidden leaves |
| `ui.table` | List navigation with responsive columns, aligned values, per-cell styles and stable sorting |
| `ui.file_view` | Expandable file browser with lazy loading, directory navigation, fuzzy filtering and an optional `badge(entry)` returning a one-cell styled span before the cursor and tree indentation. Return a space on clean rows for alignment. |
| `ui.rows(render, opts)` | Draw rows of plain text or spans from `render(width, height)` |
| `ui.stats_card(title, rows, height)` | Place data rows in a titled card |
| `ui.chart_card(title, series, caption, opts)` | Plot a series with a caption computed from its peak, length and latest value |
| `ui.chip_wall` | Animate a grid from a seed, labels, color weights and live readings. Supply `data`, `colors` and an optional `pause` callback |
| `ui.card` | Rounded panel with `title` and optional `right` spans in its top border and any widget tree as `body`. Set `on_press(card)` to make the whole card a button for clicks and Enter; a focused card highlights its border. Set `focus_border = true` to highlight it while the `body` has the keyboard |
| `ui.plot` | Braille time series, newest sample at the right edge, two samples per cell. `series` is a list or function returning `{values=, style=, fill=}`. Filled series shade below the line in a dim version of their style. All series share `ceiling` or the visible peak, never below `min_ceiling`. NaN leaves a gap. Set `stretch = true` to span the plot and `on_sample(index)` to inspect points with `ui.chart_click`. |
| `ui.bar_chart` | Draws `values` in equal bins that fill the width. Supply `gap`, `ceiling`, `style(index, value)`, `labels(index, width)` and `on_sample(index)` as needed. |
| `ui.chart_axis(width, count, labels, gap)` | Returns spans for tick labels. Omit the gap for a stretched line plot. A label callback returns text and an optional style. |
| `ui.chart_click(boxes, row, column)` | Routes a click to the sample under it using the boxes returned by `ui.compose`, including nested cards. |
| `ui.glyphs`, `ui.Glyph(kind)` | The one way to put a symbol before text. `ui.glyphs` names every kind of the registry in `theme.lua` (`codex`, `folder`, `dirty`, `ahead` …), and a Glyph is an object that follows the icon set and knows the room it needs. `G.codex + "Fix it"` is the glyph, its room (a Nerd Font glyph that overhangs its cell has `room = 1` in `ui.register_icon`) and the text. `G.ahead .. 3` joins with no room, `tostring(G.codex)` is the bare glyph, `G.codex:lead()` is the glyph with only the room beyond the one space a list row adds itself, and `:pad()` is the glyph with its room and nothing after. Write `G.dirty + n` where you used to write `"● " .. n`, and add a kind to the registry instead of a symbol to a string. |
| `ui.padded_icon(kind, set)` | Leaves a visible space after Nerd Font glyphs that extend into a second cell. Unicode and ASCII use one space. |
| `ui.chip_grid` | Grid of filled chips from `chips`, a list or function returning `{label=, fill=, ink=}`. `columns` is a number or `function(width, count)`; set `chip_width` instead for fixed-size chips that fill rows from the left. Optional `on_press` |
| `ui.chip(label, fill, width, ink)` | Spans for one chip: half-block caps around a centered label on a filled background. `fill` is a palette name, index or `#RRGGBB`, since theme roles cannot become backgrounds. `ui.chip_ink(fill)` picks black or bright white ink |
| `ui.legend(items, style)` | Spans for `{label, fill}` pairs, each drawn as a colored square and its label |
| `ui.proportion(amounts, count)` | Splits `count` cells between amounts and returns each cell's part index, for strips and chip grids |
| `ui.surface` | The bordered panel under `ui.card`, dialogs included: `title`, `right`, `body`, `border` style and `padding` |
| `ui.compose(node, w, h, focused)` | Lays out a widget tree in a rectangle. Returns its rows, the widget boxes and the caret of the `focused` widget |

The [Browser picker](../../plugins/browser/viewer.lua) lists Pinned and Recent in the order given by
`groups`. Items keep their input order within each group. Arrow keys and the mouse wheel move one
selection across groups, skipping headings and empty messages. Each group keeps its own scroll
position. Supply `id_of(item)` to preserve selection when refreshing the list.

With `continuous = true`, headings and rows share a single viewport and optional
scrollbar. Set `group_gap` for blank lines between sections. A group can supply
`title(group, width)`, `detail`, `detail_style` and an `empty` message. The list’s
`preview(item)` and `preview_lines` add body rows that select their parent item.

A filter searches all groups and hides those with no matches. When the pane is too short to fit
every heading and a row beneath each, it shows the active group. With one line available, it
shows the selected item.

### Detail panes

Use one `ui.rich_text` reader for the entity's title, attribution, metadata
and sections. Use `ui.status` for navigation or live context and `ui.tabs`
when the same entity has multiple views, such as a commit overview and diff.

```lua
local reader = ui.rich_text{ word_wrap = true }
reader:set_content(ui.detail_document{
  title = job.name, byline = repository,
  fields = { { icon = "◷", label = "Started", value = ui.timestamp(job.started_at) } },
  sections = { { title = "Steps", fields = steps } },
}, true)
```

Field labels use muted text for properties. Set `label_style = "text"` for
entity names such as steps or files. An optional `icon_style` applies a theme
role to the icon. Supply the actual name and value so wrapping and copying can
use the same text. With `columns = 2`, sections form pairs when the reader has
at least 96 cells. On smaller screens they stack in the original reading order.
Add `lead = true` to keep the first section on its own rows above the pairs, so a
short summary does not leave half a row empty.

For a third column, give a single-line value a `suffix`, for example
`{ label = "Owner", value = "writer", suffix = "(UID 501)" }`. The reader
aligns suffixes after the widest value in the field group, measured in
terminal cells. It stacks labels or wraps long values when space is tight.
`suffix_style` defaults to `"muted"`. Copied text keeps two spaces between
columns, regardless of the display width.

For multiline records, give each field a `label`, a short `badge` (with
optional `badge_style`) and a `value`. The reader aligns the badge column
and wraps the value in the last column. On narrow panes the value moves
below the label and badge. Set `column_heading = true` on the first row
of a selectable `items` group for aligned headings that skip selection.
Omit the label for an icon followed by styled text. Set `continuation = "│"`
to draw a vertical line beside subsequent lines of that field. Icons and
continuation lines stay out of copied text.

Give a short span such as a relative time `keep_together = true` to wrap
the phrase as a unit. If it exceeds the whole line, its spaces still wrap.

For single-column documents with long prose before a list, set
`scroll_to_items = true` on `ui.rich_text`. The arrow keys scroll the text
until an item is visible, then select whole items. Home and End go to
the ends of the document.

Use `ui.reader_shortcuts{ title = "…" }` to put selection and scrolling in
Actions. A standard reader needs no explicit footer hints. It shows **⌃P Actions**
and **Esc Close**, plus **⌃R Refresh** when it has an `on_refresh` callback. Set the app's `selection_value`
to the useful default for that entity, such as a job URL or commit SHA.

### Segmented status lines

Group related context on an existing row, such as a Git branch, ref scope, and repository path.

```lua
ui.status{ icons = icons, segments = {
  { text = branch, icon = "" },
  { text = scope },
  { text = path, icon = "", tail = true },
} }
```

The first two segments use the active tab and selection fills. Solid Powerline arrows join their colors. Further segments use thin chevrons. Put the most important label first. Narrow panes drop padding and icons before clipping labels. Set `tail = true` to keep the end of a long path, or `icons = false` for standard Unicode separators. Inside a component, return the same `ui.status{ segments = … }` from `build`.

### Editing text

Click to place the native terminal cursor. Drag to select text in either direction, including across wrapped lines. Selection stays in the field where the drag began. The cursor hides while text is highlighted and returns on a click or when you resume typing.

In `ui.rich_text`, the arrows move the cursor, **Shift+arrows** extend the selection, and **Ctrl+A** selects the document. **Ctrl+C** copies the underlying plain text, including original tabs and line breaks. Soft wrapping and colors only affect display. The mouse wheel and Page Up/Down scroll independently of the selection.

For aligned values in a field list, use `cells` in place of `value`. Each cell is a styled span such as `{ "+12", "success", align = "right" }`. The reader measures each column across the group, stacks long labels above their values and leaves alignment padding out of copied text.

For selectable rows within a document, pass `items` on a section. Each item
uses the field format with a stable `id` and an `on_open` callback. All wrapped
lines belong to the same item. Click or use **↑/↓** to select a row, then
press **Enter** or double-click to open it. Drag still selects plain text.
Use `reader:select_item(index)` to move into the list from an adjacent view.
`reader:current_item()` returns the selected record with its original `entry`.

`ui.document` keeps the first line as the title and the remaining text as the body. **↓** from the title enters the body, **↑** on its first visual row returns to the title, and clicking either field places the cursor. Enter inserts a line break only in the body. Moving between fields leaves the stored text unchanged. Selection is local to the active field. Undo follows edit order across both fields.

Both `ui.field` and `ui.editor` use the same selection and undo logic. Hold **Shift** with arrows, Home, End or Page Up/Down to select. **Alt+Shift+←/→** selects by word and **Ctrl+A** selects all. **Ctrl+C** copies, **Ctrl+X** cuts, and **Backspace** or **Delete** removes the selection. Typing or pasting replaces it. **Ctrl+Z** restores both the text and the selection. With no selection, the app keeps its own copy and cut bindings. Command-key equivalents work when the client forwards them.

For a specific value such as a URL, use `app:copy_value(url, { send = true })` for the same clipboard, target selection and feedback as the standard Send action. Omit `send` to copy only. `target`, from `ui.send_target`, is the pane that the user saw named. When it is gone or runs something else by then, the chooser opens instead.

A copy is a [mutation](#mutations) with one scope for the whole viewer. It runs in the background, nothing cancels it, a closed viewer waits for it, and an older copy never lands on a newer one. A send pastes after its copy, and only while the page that asked is still open.

Set `selection_value = function(app) ... end` on a viewer to enable **Ctrl+C** and **Ctrl+V**. Return the selected item's plain-text value, or nil and an optional empty-state message. Highlighted text in a field takes precedence. The **Ctrl+P** palette lists **Copy** and **Send to work pane**. Its description names the destination when it can choose one, as soon as the panes have been asked. Send from there goes to that pane and program only. The callback runs when opening the palette or using the shortcut, so it should only read the current selection. For a text that must be fetched, return `{ text = shown, load = function(exec) … end }`. `load` runs in the background when the user copies or sends, and returns the whole text, or nil and a reason. Then nothing is copied. **Ctrl+V** copies and sends a Rex paste event to the work pane in the same tab. The sidebar launcher records the opening block in `work_block`, and `ui.relaunch` passes it to child viewers. A single eligible pane receives the paste directly. With multiple destinations, the chooser puts the opener first. Send feedback expires after five seconds. The compact `ui.pick_work_pane` card filters by pane label, program name or block ID. Its list scrolls independently of the current view. Press Enter or click a target to paste and focus it. Cancelling after a successful copy leaves the clipboard intact and reports **Copied, nothing sent**.

Use `bracketed_paste = true` on the app to paste as one undoable edit. Fields turn pasted line breaks and tabs into spaces. The optional `accept(widget, proposed_value)` callback validates the entire result before changing the value. Pass `shortcuts = ui.edit_shortcuts{ ... }` to include the shared editing shortcuts in Actions.

`:selected_text()` returns the highlighted string or nil. `:selection()` returns the start and end byte offsets, with the end excluded. The `text_selection` theme role controls highlighting. To override the clipboard helper, supply `on_copy(widget, text)` returning true on success or false and an error message. A failed copy leaves cut text intact. Without `on_copy` a cut removes the text when its copy has ended, and only if nobody has used the field since. `handle("copy")` on the widget itself does nothing then, the page copies.

### Timestamps

Use `local label, next_change = ui.timestamp(value, options)` for event times in
tables and detail panes. Pass Unix seconds or an ISO timestamp with a zone
such as `2024-02-29T00:30:00.250Z` or `2024-02-28T19:30:00.250-05:00`.
An event under 24 hours old reads `just now`, `12m ago` or `3h ago`. Older
and future events use the viewer’s local date and time, with the zone in
effect on that date. This also applies to events from SSH hosts and services.

Use `ui.local_time(value)` for an exact timestamp even for a recent event.
Pass an optional date format such as `"%H:%M"` for a clock or `"%Y-%m-%d"`
for local calendar days. Unrecognized inputs return nil here and pass through
unchanged in `ui.timestamp`. Keep original values for sorting and storage.
Leave source text, logs and user content as received.

Pass `days = true` to keep showing elapsed days after 24 hours, as in Files listings.
Pass `width` for a table cell, `precise = true` to keep fractional seconds in
a full timestamp, or `now` to supply the comparison time in Unix seconds.
`next_change` is the next whole Unix second when the label can change. An
`on_tick` handler can redraw at that time without fetching data. For a
permanent label, `next_change` is nil.

Use `local label, next_change = ui.elapsed(value, { now = seconds })` for a running
duration such as `<1m`, `12m`, `1h 05m` or `2d 4h`. It takes the same values. A
time ahead of the clock reads `<1m`, and unrecognized input returns nil. The third
value is the age in seconds, for comparing it with a limit.

### Agents

Show an agent with `ui.agent`, which returns one span, `<harness icon> name`, for any row, cell or document. Never put the icon and the name together by hand.

```lua
render = function(item, width)
  return { { { "Owner ", "muted" }, ui.agent({ name = item.agent, program = item.program, block = item.block_id,
    here = this_computer }, { style = "title", width = width - 6 }) } }
end
```

- The name shows in the first frame. A stored `program` is final and runs nothing. Without one, the component asks the agent's Rex pane after the frame, once for all rows that show it, and the icon joins the name when the answer arrives. A pane of the viewer's own session is asked without starting a command, and rows still on screen ask again every ten seconds.
- An unknown harness, a closed pane or a failed lookup leaves the bare name. A failed or empty answer is asked for again after a few seconds, then ever less often, up to every five minutes. A name or a pane label never tells the harness.
- `block` can name its computer, as in `block:…@studio`. `here` is what the data calls this computer. The name can be the computer's label in Rex or its name in Mesh. Pass `host = false` when an ID without a computer could belong to another one, so that no local pane answers for it.
- `width` shortens the name and drops the `suffix`, then the icon, before the name is lost. `icons = false` takes the Unicode set.
- Sort, search and copy use the name in your data. The span's icon is left out of copied text.
- `ui.agent_harness(identity)` returns only the harness, and `ui.agent_pane(identity)` the label and title of the pane, both nil until known.

A document is built once and drawn often, so `ui.rich_text` asks its *live* parts again on every draw. A span or a field with `live = function() return part end` is replaced in place when its text changes, except during a text selection. `ui.agent` returns such a span. Labels, cells, list rows and status bars do the same with a live span, once per frame, so a view can build the span before it draws. Give your own field a `live` function when its value comes from `ui.query`.

### Program and shell names

Use `ui.identity(name, program, icons)` for a one-cell program icon followed
by one space and the visible name. Read `ui.pane_program(rex, block)` when
the pane is live, for example to store it with a name. It counts a report only
while its owner still runs there, so custom labels and wrappers keep their
actual type and a reused pane does not keep its old one. It returns nil when Rex
does not tell. Store nothing then, and `ui.agent` asks again later. For a renderer with a
separate icon slot, use `ui.identity_glyph(program, icons)`. In a mixed
process list, `ui.process_name(name, icons)` decorates known agent and shell
names and leaves other executables unchanged. Keep original
names in the data, sort, search and clipboard callbacks. Wrap a rendered
name in `ui.identity_span` when adding it to a rich text reader. Its
`plain_text()` and selected text omit the display prefix.

### Lists and tables

Press to select a row immediately. Drag to move the cursor or extend a range from the pressed row on lists with `range_select = true`. Only a stationary release activates a row. **Double-click** runs the same action as **Enter**, including the app’s key handler. This applies to lists, tables, multiline records, trees and the file browser. Both clicks must hit the same item in the same widget within 400 ms. A redraw can replace the underlying object between clicks if its ID stays the same. Typing, dragging, scrolling or clicking elsewhere cancels the pair.

A custom row control can return true from `on_row_click(view, item, row, column)` to consume the click. Processes and Tasks use this for disclosure arrows. Table headers, checkboxes and inline editors already handle their own clicks. For a custom widget, the app passes a fourth argument to `:handle(key, row, column, click)` on mouse presses. Select the item and return `click(self, stable_id)` to use the shared behavior. Forward this argument when wrapping a widget’s handler.

Empty lists, tables, trees and record lists centre their message and next step in the rows below any headings; a body of four rows or fewer puts it on the first row instead. Set `center_empty = false` to keep it on the first row. For a shorter label or optional drawing, pass `empty = { text = "No mappings in this session", short = "No mappings", art = { "--[=  =]--" } }`. This form centers the message and drawing together. The drawing appears only when every row fits.

For a multiline list, pass `preview = function(item) return item.body end` to `ui.list`. The default `preview_lines = 2` shows up to two muted, indented rows. Long text wraps, blank lines are skipped, and a click on a preview selects the same item as its title. Call `:set_items(items)` after changing preview text.

Lists, tables, trees and records select on press and update selection during
a drag. Moving the pointer with no button held leaves the display unchanged.
The Actions description follows the selected command.

Both support `:current()`, `:select(i)`, `:counter()`, `:filter(text)`, and `:set_items(items)`. Use `:select_id(id)` to select a visible item by ID. Selection follows each item's `id` or the result of `id_of(item)` during refresh and sorting. Provide unique stable IDs for recreated records. `search_text(item)` overrides the default case-insensitive substring filter. `on_change(view, item, index)` handles selection movement. Enter calls `on_open(view, item, index)`. Set `open_on_click = true` for single-click activation.

For a checklist set `multiple = true` on a list. Space or a click on the checkbox toggles the current item. `on_toggle(view, item, marked)` receives changes. `:selected_items()` includes marked items hidden by the filter, in source order.

Set `compact_marks = true` on a multiple-selection list for a two-cell mark gutter. A marked row shows a yellow check and filename. Clicking either gutter cell toggles the mark.

Set `range_select = true` on a multiple-selection list or tree for Shift+navigation
and Shift+click. Both extend from the same anchor in visible order. Reversing
direction removes only marks added by the current gesture. Use
`on_marks_changed(view)` to publish the count once after all row changes.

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

Set `column_gap` to reserve a fixed number of cells between columns. The default is one. A multiline record can return `{ columns = columns, item = item, column_gap = 4 }` as its first line to use the table renderer. Use fixed and flexible widths for alignment across records. Subsequent lines are ordinary spans.

Put important columns first. Narrow panes drop trailing columns. Use `value(item)` instead of `key` for computed values, `tail = true` for paths, and `sortable = false` to skip a column. Click a heading to sort or reverse. Bind `sort_next` and `sort_reverse` to control keys on searchable tables. Ports uses **Ctrl+T** and **Ctrl+B**. The source array stays in its original order.

Set `fit = 24` to size a column to its heading and formatted values on the
filtered page, up to 24 cells. The table reserves each visible column’s minimum
width first. Flexible columns share the space left after fitted and fixed columns.
Give a fitted column an explicit `weight` to let it share that space too.
For example, `fit = 24, weight = 1` measures up to 24 cells and then grows
alongside other flexible columns.

Call `grid:edit_cell(column_index, field)` with a `ui.field` to edit the selected row in place. The table handles caret placement, mouse selection and keyboard editing. The app keeps an existing filter visible while the cell owns input. Keep the rows stable during the edit, handle Enter and Esc in the controller, then call `grid:edit_cell()` to finish. The controller decides when to commit the value. See [Ports](../../plugins/activity/ports.lua).

### Tabs, records and trees

Use `ui.tabs` for every plugin that switches pages. Pass strings or items with `label`, `short` and `icon`. Each tab uses its label width plus two cells of padding on each side. The padding shrinks to one cell on narrow screens. When full labels do not fit, the active tab keeps its label and the others show their icons; only then do `short` labels apply. Tabs without icons fall back to a pager, `‹ Label › 2/9`, whose arrows select the neighbouring tabs. The strip leaves an unfilled cell at the pane edge when space permits. Only the active tab uses `tab_background` and `tab_text`. The remaining space and the divider below the tabs do not switch pages.

When tabs have independent app controllers, pass a function returning the current controller as the second argument to `:run(status, current)`. The active controller owns its filters, dialogs and input.

Place the strip directly above the view. It includes a divider when allocated two rows. Use `search` on the application to keep the same filter display across tabs.

Left and right switch tabs when focused. To keep keyboard focus on the content, forward `tab`, `backtab` and clicks in the strip to `tabs:handle(action, row, column)` from the app’s `on_key`. See the [Files controller](../../plugins/files/browser.lua).

Pass tab-specific controls in `options`. Buttons use the tab row and checkbox shortcuts use the bottom action bar. Supply a list, or
a function of the tab strip that returns the controls for the current tab. An active search field occupies the far right of the tab row.

```lua
local merged = ui.checkbox{
  label = "Merged", short = "M", shortcut = "F7", action = "toggle_merged",
  checked = true, on_change = function(_, checked) set_show_merged(checked) end,
}
local tabs = ui.tabs{
  items = { "Files", "Reviews" },
  options = function(strip) if strip:current() == "Reviews" then return { merged } end end,
}
```

Header buttons can specify a fixed cell `width`. The bottom bar sorts F keys numerically and balances actions across up to three rows. Shortcuts align right so the captions in each column start together. When a movement or typing shortcut is already in Actions, mark its hint `reminder = true` to omit it from a crowded bar. Use `short` for a shorter caption there.

Click the key or caption, or press the shortcut. For a toggle owned directly by a view, add `checked` and `action` to its footer hint, for example `{ "F7", "Legend", "accent", checked = show_legend, action = "toggle_legend" }`.
Bind the shortcut to the control’s `action` in the app and pass `option_strip = tabs`. This keeps checkbox shortcuts active throughout the view and shows their state in the footer, including while searching.

`ui.records` uses the list API. Return an array of rows from `render`, each an array of spans. The widget draws the selection marker and measures the viewport in rows. Use `whole_records = true` to leave a partial record off the bottom. Keep the rendered height within the viewport height passed to `render`. A click anywhere on a record selects it. Double-click or press Enter to open it. Pass `separator = function(item, next_item, width)` to draw one rule row, returned as spans, between two displayed records. It counts toward scrolling, is never selectable, and appears only together with the record after it, so no rule leads or trails the viewport.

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

For a single-line tree, supply `format(node)` with the same label, icon and detail fields as `ui.list`. Use `multiple = true, compact_marks = true` for a two-cell mark gutter. The disclosure arrow toggles the folder and the gutter toggles its mark. Set `collapsed = true` on a lazy branch and load children in `on_expand`. Return false when loading fails to fold the branch again. Pass true as the second argument of `set_roots` when changing to a new tree with its own fold state.

### Files and other directory providers

```lua
local files = assert(ui.file_view{
  source_block = rex.args.source_block,
  on_open = function(view, entry) view.message = entry.path end,
})
```

The view draws at once and reads each folder in the background, by default with Rex's terminal `list_dir` method. Pass `path` for a different root and `icons = false` for plain chevrons. For the folders of another place pass a `listing`, as described under [choosing a folder](#choosing-a-folder). Its answers can be shared, so the view works on copies. Optional fields include `home`, `truncated` and `entry.symlink`.

A list row’s `detail` accepts text or styled spans. Use `ui.file_mode(mode)` for a ten-character Unix mode with distinct colors for read, write, execute, special bits and file type.

Use `ui.file_size(bytes)` for the same binary units and precision in listings, previews and detail panes.

Set `search = files` on the app to fuzzy-match entries in loaded, expanded folders. **←/→** collapse or expand, **Enter** previews through your callback, **Backspace** goes up or deletes a query character, **Ctrl+U** clears, **Ctrl+R** refreshes. Call `:directory()`, `:current()`, `:load(path)`, `:refresh()`, `:counter()` or `:query()`. Surface `view.message` through the app footer. The [Files plugin](../../plugins/files/browser.lua) maps edit and source actions and supplies its own Leaf and editor callbacks.

## Color and custom drawing

Use shared roles for plugin UI. Rex resolves their ANSI colors against the active terminal palette, including in remote panes. The gallery’s **Colors** tab shows both rows of eight swatches and examples of the roles. Switching the Rex theme updates palette colors without a plugin reload.

| Purpose | Roles |
| --- | --- |
| Text and structure | `text`, `bright`, `muted`, `faint`, `title`, `heading`, `table_heading`, `help_section`, `divider` |
| Surfaces and lines | `raised` (panels, cards, dialogs), `border`, `border_focus` |
| Interaction | `accent`, `key`, `accelerator`, `focus`, `active`, `button`, `search`, `match` |
| Status | `success`, `warning`, `danger`, `info`, `special` |
| Selection | `selected`, `selected_muted`, `selection`, `selection_inactive`, `tab_text`, `tab_background`, `text_selection`, `cursor` |
| Data | `chart_1`–`chart_4` (sequential load, low to high), `series_1`–`series_6` (categorical) |

The selected row is an accent tint (`selection`, about 15% cyan over a dark background on 256-colour and truecolor terminals, grey on 16). A view without focus draws its selected row in the dimmer `selection_inactive`, so the focused view reads at a glance. Muted and faint text on either band is promoted to `selected_muted`. On a light terminal theme, override both roles with `ui.set_theme`.

Keep one accent. Use status colours only for state, never decoration. Weight and `muted`/`faint` set hierarchy before colour does. Underline is only for accelerators and links, so headings and table headings are bold without it. Ordinary shortcuts use `key`. Toggle keys use `success` when on and `warning` when off. Give a hint `"danger"` as its third field only when the key is destructive, such as Delete or Kill.

`ui.section`, `ui.grouped_list`, `ui.detail_document`, Help and Actions draw a bold section title, a rule to the right edge and one blank row before the content. In a component, call `ui.add_heading(rows, { title = title }, height)` on the column that you build. It adds a `ui.heading` and the blank row. Reserve `ui.section_height` rows and pass a height of `1` when only the title fits. Keep Powerline segments for location breadcrumbs.

Roles can name a richer variant per colour tier: `{ fg = "black", fg256 = 236, fg24 = "#303030" }`, and the same with `bg256` and `bg24`. `ui.color_depth()` returns 16, 256 or 24 from `REX_COLOR_DEPTH`, `COLORTERM` and `TERM`. Panes on 16-colour terminals keep the plain `fg` and `bg`, so `raised` has no fill there and should sit inside a `border`. `ui.set_color_depth(n)` forces a tier and rebuilds the theme; pass nil to detect it again. The gallery's Colors tab cycles the tiers.

For artwork like file icons, `ui.palette` maps `black`, `red`, `green`, `yellow`, `blue`, `magenta`, `cyan`, `white` and their `bright_` variants to slots 0–15. Use the names as styles or in `fg` and `bg`. Numeric styles are raw ANSI SGR codes. Only numeric `fg` and `bg` fields take palette indexes. Reserve explicit hex colors for user-provided data.

```lua
ui.file_type("◆", "magenta", "toml ini")
local status = ui.label{ spans = { {"● ", "success"}, {"Ready", "title"}, "  3 tasks" } }
local badge = ui.style { fg = "black", bg = "bright_cyan", bold = true }
```

Use `ui.set_theme(overrides)` for shared role overrides. Call `ui.set_theme()` to restore terminal palette defaults. See [theme.lua](theme.lua) for all roles. Draw text with `ui.label` or `ui.cells`, never with escape codes of your own. They sanitize control bytes, clip before styling and pad the row to its width. Use `ui.measure` for spans, `ui.width` for plain text. Width is approximate for complex emoji sequences. Editing moves by UTF-8 code point.

Make a custom widget with `ui.component` and return labels, rows and columns from its `build`, as in [Leaves and components](#leaves-and-components). Add `focusable = true` and `handle(self, action, value, column)` for input. Mouse coordinates are relative to the widget. Return true when something changed. Use `app:frame(width, height)` followed by `app:handle(...)` to test without a terminal.

To show the terminal cursor, return the focused field as the second value of `build`. Its caret is placed for you. For mouse selection, set `draggable = true` and return true from the initial `click` handler. The app sends `drag` events to that widget until release, even outside its bounds.

## Parsing command output

Rex runs plugins on a Lua host where two common idioms are slow on large inputs. Use `ui.lines(text, separator, keep_empty)` to split command output: it splits at plain separators (newline by default, `"\0"` for NUL-separated fields) instead of `gmatch`, which copies the whole subject at each step. Apply patterns to the single lines it returns. Empty pieces are skipped unless `keep_empty` is set.

Key tables by strings when the keys are large integers such as process IDs (`by_pid[tostring(pid)]`, `id_of = function(p) return tostring(p.pid) end`). The host grows a table's array part up to its largest integer key, so a few hundred PIDs in the millions cost seconds of CPU and hundreds of megabytes. Small sequential integers are fine.

## Live reload

Local viewers using `app:run()` reload automatically. Keep the usual
`local ui = ui or dofile(rex.args.ui_path)` entry point. The framework
checks the viewer and the shared UI and `dot.*` modules once a second.
In a plugin directory it also checks sibling Lua helpers. Viewers with a
refresh scheduler pause these checks in hidden tabs. After a burst of saves,
the framework tries the new code and first layout in the same pane.
A failure keeps the working view and shows the error until the next edit.
Set `REX_HOT_RELOAD=0` in the viewer's environment to disable it.

The framework restores the active tab and focused collection's filter, sort,
scroll position and selected row. Give rows stable IDs. Dialogs, source
searches, marked rows, selections and active operations delay a reload.
The default guard also protects edited fields. Two optional hooks cover
state that belongs to a plugin.

- Return false from `app:can_reload()` while a draft or write needs protection.
  This replaces the default field check. The newest save applies when safe.
- Return plain data from `app:reload_state()` for the next viewer to read
  from `ui.reload_state` during startup. For example, Tasks carries folded
  lanes and the loaded part of the board. Skip one-time launch actions when
  this table is present. Release owned resources in `app:on_exit()`.

Reopen viewers started before live reload was installed and remote viewers
launched from a source bundle. Server bindings and plugin `init.lua` files
use the Rex configuration reload described below.

## Packaging and checks

Run `~/.dotfiles/install.sh --rex-only` on a new machine to link both `lib/ui.lua` and `lib/ui/`. Check with `rex config check`, then run `rex config reload` when the configuration changes. The shared [sidebar launcher](../sidebar.lua) calls `ui.command(viewer_path, args, ctx.server)`. Local viewers receive `rex.args.ui_path`. Remote commands transmit the toolkit, viewer source and options in chunks of up to 64 KiB, split at UTF-8 character boundaries. The launcher passes the toolkit as a local `ui` variable and restores the viewer’s original `rex.args`. Keep the first line of the example so both work. Add new toolkit modules to the manifest in [ui.lua](../ui.lua).

When **Enter** opens a selected item's contents or details, open the existing viewer in a focused pane directly below the list. Use **Esc** as the sole close shortcut. Keep the parent’s filter, scroll position and selection so closing the child returns to the same item. Enter on a group can still expand or collapse it in place.

Capture `local panes = ui:viewer_panes(rex)` in the viewer entry file. Call `panes.open(label, options)` from the row handler. The toolkit keeps the remote bundle and original work pane, opens below the list and focuses the child. Pass a third argument such as `{ position = "right" }` or `{ position = "column" }` for a different placement. Pass identifiers and load the data in the child. Use `panes.rename(label)` in the child to update its title after a save.

Use `ui.open_pane` for another command and `ui.pane_toggle` for an owned child. Its opener returns the new block ID. `toggle:watch(page, on_closed)` learns in the background when that pane was closed elsewhere. It reads only while the pane is open, shares one read between all toggles and counts as no work. A failed read says nothing about the pane, so the toggle keeps it. `toggle:switch(page)` opens the pane or closes it, `toggle:close(page)` only closes it, and `toggle:own(id)` takes one that was opened another way. The shared controls own focus, close, zoom, hide and restore.

Run the [checks](../../tests/ui.lua) from the dotfiles checkout. [Testing](../../docs/testing.md) lists all suites.

```sh
rex do "$PWD/.config/rex/tests/ui.lua"
rex do "$PWD/.config/rex/tests/plugins.lua"
luajit .config/rex/tests/ui.lua
```

Check a reader at several pane sizes with the [screenshot tool](../../tests/screens.py). It opens the plugin through its Rex action in a throwaway session, resizes the pane to each size and saves a PNG and the plain text beside it. `--keys` presses keys first, and `--frames` records an animated GIF. Rendering needs Chromium and a Nerd Font symbols font.

To see motion, use `--burst N --burst-key KEY` (for example `screens.py files --burst 30 --burst-key ctrl+r --sizes 90x28`). It captures inside Rex every few milliseconds, types the key after the first capture and keeps up to N distinct screens. It writes a PNG for each, a GIF with the measured delays and `<name>-<size>-timeline.txt` with each frame's offset and changed rows. A colour-only change, such as a change glow, still counts as a frame.

`rex do "$PWD/.config/rex/tests/ui_bench.lua"` times full frames, selection moves and the animated overlay path for a 500-row table, a tree, records and a long text view at 46x40, 90x28 and 180x48, and checks that an idle app draws nothing for two seconds. It fails when a median exceeds its budget: 25 ms per frame or move, 2 ms per overlay pass.

`rex do "$PWD/.config/rex/tests/ui_memory.lua"` checks on Linux that old answers, closed pages and finished work give their memory back. Rex keeps every key that a table has ever had, with all it refers to, also after `t[key] = nil` and with weak keys. In code that runs for long, don't use pages, widgets or answers as keys of a table that stays. Use a list or an ID, or move what is left to a new table.

```sh
python3 .config/rex/tests/screens.py files --sizes 46x40,90x28,180x48 --out .tmp/screens
python3 .config/rex/tests/screens.py tasks --keys tab --frames 8 --interval 120
```
