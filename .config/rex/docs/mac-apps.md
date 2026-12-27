# Mac Apps

**Ctrl+Space → M** opens `open_mac_apps` beside the current pane. Use the same shortcut to focus an existing Mac Apps pane in this tab, or to close it from inside. See the [usage guide](../../../README.md#mac-apps).

## Setup

Run `./install.sh --rex-only` from the checkout on the Mac that owns the Rex pane, then `rex config check` and `rex config reload`. A plain SSH command inside a local shell still uses that shell's Rex host. For a different Rex server, install the adapter there too.

Both launchers sign their executables locally and cache them in `${XDG_DATA_HOME:-~/.local/share}/rex/mac-apps`. A source or architecture change triggers a rebuild. Mac Apps installs no background service and opens no listening port.

## Remote desktop

1. On the Mac hosting the Rex pane, use an account authorized for Apple Screen Sharing. A locked Mac may need a second account. [Apple describes which desktop an account can use](https://support.apple.com/guide/remote-desktop/apd4f46319e/mac). This account has its own files, apps and open windows. An app launched on the physical console will still be there.
2. Choose **F5 Remote desktop** in the picker. It works independently of the local window list, Screen Recording and Accessibility. The [launcher](../plugins/mac_apps/desktop) needs macOS 15 or newer, Swift 6.2+ and access to GitHub for the first build. Run `plugins/mac_apps/desktop prepare` from `.config/rex` to build ahead of time and check the local Screen Sharing service.
3. Check the Mac name. Tap **Account** or press **Tab** to change the user. An empty field uses the Rex process's Mac account. Enter the Mac password only in the masked field. Press **Enter** or tap **Sign in**. **Esc** cancels. Sign-in requires 20 columns and 7 rows. Shrinking below that clears the password.
4. On the private desktop, tap **Spotlight** or press **F5** to launch or find an app. **F3** sends Command-Tab. **Actions → Next window in app** sends Command and the grave accent key. **Disconnect** or **Esc** ends this Screen Sharing connection and returns to the picker. Log out within the remote desktop first if you want to end the account session.

The [client](../plugins/mac_apps/remote/Sources/Desktop.swift) uses the pinned [rootshell-vnc](https://github.com/kitknox/rootshell-vnc) Swift package. It connects only to Apple Screen Sharing on the same host over loopback. The password travels in memory through the viewer and the child's stdin. Mac Apps never stores it in settings, history or command arguments. Use a trusted, private Rex session. Anyone with access can see and control the whole remote desktop.

The client requests a separate session and a virtual display. It requires encrypted Apple Screen Sharing and a signed-in session off the physical console. It ignores the handoff frame and waits for a complete fresh image before allowing input. It stops when the service reports a lock, a login screen, a return to the console or a disconnect. The Mac can decline a private display, particularly when the requested account already owns the physical console. Try another authorized account. Mac Apps never sends your sign-in password as keystrokes, changes system settings or creates users.

## Single window

The [window adapter](../plugins/mac_apps/adapter) compiles Swift with the Xcode Command Line Tools on macOS 14 or later.

The picker checks Screen Recording and Accessibility without prompting. Choose a permission row to open the corresponding Mac settings. Grant access to the process macOS identifies and refresh with **Ctrl+R**. Without input access, the live pane offers **F5** to enable clicks.

### How it works

- [The picker](../plugins/mac_apps/picker.lua) groups current windows by recent use and lists other apps under **Launch**. It uses window and process IDs for selection. The two recent windows live only in this viewer. Launch accepts exact paths from the system and user Applications folders and their Utilities folders. If two apps share a name, the picker shows where each is installed.
- [The viewer](../plugins/mac_apps/live.lua) owns input. It measures the Rex pane, lays out the header, image and footer with the shared toolkit and sends JSON commands on the adapter's stdin. The adapter alone writes the live view to the terminal. It removes its image and exits on EOF before Lua returns to the picker.
- [ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit/sccontentfilter) captures one window, even behind another app. [The stream](../plugins/mac_apps/Stream.swift) requests up to 15 frames per second, keeps only the newest waiting frame and pauses for Actions and inactive tabs. [The encoder](../plugins/mac_apps/Graphics.swift) sends compressed RGB via the [Kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/). Frames travel over the existing Rex connection. The adapter keeps no recording.
- [Input](../plugins/mac_apps/Input.swift) maps the fitted image back into the selected window and ignores the surrounding margins. Mouse events carry the window number and go only to its process. Text and navigation keys require a unique match to that app's focused window. Rex reserves its own shortcuts. Use **Actions → Send Escape to app** when needed.

### Limits

Keep the Mac signed in and unlocked with the target window on the current desktop. Restore hidden or minimized windows first. Rex itself is excluded to avoid recapturing the viewer. Other windows, popovers, menus, sheets, protected media and secure prompts may be missing from the image. Some apps ignore background or synthetic input. Focus the window on the Mac if needed. Anyone with access to the pane can see its contents and use any controls enabled there.

## Checks

From `.config/rex`, use an unlocked Mac for the last command.

```sh
~/.luarocks/bin/busted tests/mac_apps_spec.lua
tests/mac_apps/run.sh
xcrun swift test --package-path plugins/mac_apps/remote --only-use-versions-from-resolved-file -c release
tests/mac_apps/run.sh --live
```

The standard native test serializes events between processes and replays one click inside two overlapping sample windows. The live test needs Screen Recording and Accessibility. It starts a temporary sample app, restricts input to its PID and chosen window, decodes Kitty frames on a private terminal, verifies view-only mode, clicks a counter before and after a resize and checks scrolling. It closes the app and removes test files on exit.

The Swift package tests use synthetic session states and images. For an end-to-end remote check, keep the Mac's display locked, sign in with an authorized separate account, open Calculator through Spotlight and click **7 + 5 =**. Verify that **12** appears and that **Disconnect** clears the image. Never capture the user's sign-in or desktop for a test artifact.

To check the switcher visually, open Mac Apps in a narrow and a wide pane. Type a name, click a window, return with **Esc**, select a second window and press **F3**. Confirm that **Apps** is clickable and that opening **Actions** suspends capture. Use sample windows when saving any screenshots, since window titles may be private.
