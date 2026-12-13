---
name: rex-browser
description: Use Terminal Browser in Rex to preview a live website or localhost app beside the conversation, test a UI, or interact with an existing browser pane.
---

# Live web in Rex

Use the bundled `terminal-browser` skill for browser commands. In Rex, let Rex
place the split so the agent keeps its terminal and focus. Respect a requested
browser or existing tab. Use Leaf for static documents and annotated reviews.

Verify the agent's `REX_BLOCK` with `rex block inspect "$REX_BLOCK" --json`.
If it is missing or stale, identify the correct anchor before splitting.
Check `terminal-browser ls` for an existing preview you own in this Rex tab.
To open a new one, set `url` to the requested URL or an absolute HTML path.

```sh
rex split -b "$REX_BLOCK" --split=right --focus=false --label media-browser --json -- terminal-browser open "$url"
terminal-browser ls --json
```

Use `--split=below` for a wide page. Match the returned `block_ids[0]` to
`browsers[].pane.pane` in the listing, retrying briefly while the browser
starts. Set `key` to that browser's `key` and `tab` to the intended tab's `id`.
If the pane does not match, stop before acting on another browser.

```sh
terminal-browser action --browser "$key" --tab "$tab" -- snapshot -i
# Use a current snapshot reference for each interaction, then verify the result.
terminal-browser action --browser "$key" --tab "$tab" done
```

For a page served on the machine a pane is on, including a dev server
behind ssh, open it from that pane; Rex tunnels remote `localhost` ports:

```sh
rex do -b "$REX_BLOCK" browser_url url=http://localhost:3000
```

To find the port, use the activity skill's listening ports for that pane.

Run `done` after the last action to clear the activity indicator. Leave user
previews open. For a temporary test, close only the block you created with
`rex block close "$block_id"`. The global `shutdown` command closes every browser.
