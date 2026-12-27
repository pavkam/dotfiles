# Mac Apps

**Ctrl+Space → M** opens `open_mac_apps` beside the current pane. Use the same shortcut to focus an existing Mac Apps pane in this tab, or to close it from inside. See the [usage guide](../../../README.md#mac-apps).

## Setup

Run `./install.sh --rex-only` from the checkout on the Mac that owns the Rex pane, then `rex config check` and `rex config reload`. A plain SSH command inside a local shell still uses that shell's Rex host. For a different Rex server, install the adapter there too.

The [adapter launcher](../plugins/mac_apps/adapter) compiles Swift with the Xcode Command Line Tools on macOS 14 or later. It signs the executable locally and caches it in `${XDG_DATA_HOME:-~/.local/share}/rex/mac-apps`. A source or architecture change triggers a rebuild. No daemon or network listener is required.

The picker checks Screen Recording and Accessibility without prompting. Choose a permission row to open the corresponding Mac settings. Grant access to the process macOS identifies and refresh with **Ctrl+R**. Without input access, the live pane offers **F5** to enable clicks.

## How it works

- [The picker](../plugins/mac_apps/picker.lua) groups current windows by recent use and lists other apps under **Launch**. It uses window and process IDs for selection. The two recent windows live only in this viewer. Launch accepts exact paths from the system and user Applications folders and their Utilities folders. If two apps share a name, the picker shows where each is installed.
- [The viewer](../plugins/mac_apps/live.lua) owns input. It measures the Rex pane, lays out the header, image and footer with the shared toolkit and sends JSON commands on the adapter's stdin. The adapter alone writes the live view to the terminal. It removes its image and exits on EOF before Lua returns to the picker.
- [ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit/sccontentfilter) captures one window, even behind another app. [The stream](../plugins/mac_apps/Stream.swift) requests up to 15 frames per second, keeps only the newest waiting frame and pauses for Actions and inactive tabs. [The encoder](../plugins/mac_apps/Graphics.swift) sends compressed RGB via the [Kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/). Frames travel over the existing Rex connection. The adapter keeps no recording.
- [Input](../plugins/mac_apps/Input.swift) maps the fitted image back into the selected window and ignores the surrounding margins. Mouse events carry the window number and go only to its process. Text and navigation keys require a unique match to that app's focused window. Rex reserves its own shortcuts. Use **Actions → Send Escape to app** when needed.

## Limits

Keep the Mac signed in and unlocked with the target window on the current desktop. Restore hidden or minimized windows first. Rex itself is excluded to avoid recapturing the viewer. Other windows, popovers, menus, sheets, protected media and secure prompts may be missing from the image. Some apps ignore background or synthetic input. Focus the window on the Mac if needed. Anyone with access to the pane can see its contents and use any controls enabled there.

## Checks

From `.config/rex`, use an unlocked Mac for the last command.

```sh
~/.luarocks/bin/busted tests/mac_apps_spec.lua
tests/mac_apps/run.sh
tests/mac_apps/run.sh --live
```

The standard native test serializes events between processes and replays one click inside two overlapping sample windows. The live test needs Screen Recording and Accessibility. It starts a temporary sample app, restricts input to its PID and chosen window, decodes Kitty frames on a private terminal, verifies view-only mode, clicks a counter before and after a resize and checks scrolling. It closes the app and removes test files on exit.

To check the switcher visually, open Mac Apps in a narrow and a wide pane. Type a name, click a window, return with **Esc**, select a second window and press **F3**. Confirm that **Apps** is clickable and that opening **Actions** suspends capture. Use sample windows when saving any screenshots, since window titles may be private.
