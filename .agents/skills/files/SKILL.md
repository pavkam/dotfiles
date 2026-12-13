---
name: files
description: Browse, inspect, copy and move files on the machine a Rex pane is on, local or over ssh, and show a location or file to the user in a Files pane. Use for file work that should follow the pane onto remote hosts, or to point the user at a file.
---

# Files in Rex

Rex's Files actions work on the machine your pane is on. Absolute, `~/` and
relative paths resolve there; relative ones start from the pane's directory,
including inside a plain ssh session. `ssh://host/path` and `file:///path`
name a machine explicitly. Results are JSON.

Target your own verified block (`$REX_BLOCK`); Rex otherwise acts on the
focused pane, which may belong to someone else.

```sh
files() { rex do -b "$REX_BLOCK" "files_$1" --json "${@:2}"; }
files list path=src hidden=true     # entries: name, kind, size, mtime, mode, location
files info path=README.md           # one entry's metadata
files copy from="a.txt
b.txt" to=backup                    # one result per source; never overwrites
files move from=draft.md to=docs name=guide.md
files reveal path=build/report.html # Files pane at the folder, file selected
files open path=ssh://host/var/log  # Files pane at a location
```

- Copy and move report `ok` overall and per entry. An existing destination
  is an error, not an overwrite; choose another `name` or directory.
- Listing a very large remote directory can time out; list a narrower path.
- `open` and `reveal` split beside your pane for the user and return its
  `block_id`. Leave those panes open for them.
- Remote access reuses the pane's ssh login. If a host asks to sign in, ask
  the user to sign in with ssh in that pane; actions never prompt.
