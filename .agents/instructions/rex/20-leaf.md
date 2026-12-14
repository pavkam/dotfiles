# Leaf in Rex

Use Leaf to show supported artifacts or collect annotated feedback. Anchor preview splits to the current agent's block and label them `media-<purpose>`. Split right by default or below when the preview needs more width. Leave previews open for the user.

- **Files and articles.** Use `leaf open <absolute-path-or-url>` for images, charts, PDFs, EPUBs, Markdown, saved HTML, web articles, Word, PowerPoint, Excel/ODS, CSV/TSV, and source or text files. Spreadsheets open as grids. Press `q` to close the reader.
- **Live web and audio.** Use `leaf browser <url>` on macOS for an interactive site or local web app. Use `leaf play <file-or-link>` for audio. Web audio requires `yt-dlp` and `ffmpeg`.
- **Code and plans.** Use `leaf diff` to show changes and `leaf pr <url>` to browse a supported PR or issue. Use `leaf plan <plan.md>` or `leaf review <diff-source>` for annotated feedback and a verdict. Use `--reply-to <block-id>` to route feedback explicitly, or `--wait` when the next step depends on the result.
- **Specialized views.** Use `leaf board <file.excalidraw>` for shared sketches, `leaf open <sqlite-file>` for SQLite, `leaf open --database-url` with `DATABASE_URL` for read-only PostgreSQL browsing, and `leaf sim open <udid>` for a supported iOS simulator with its prerequisites installed. Check `leaf --help` on the pane's host for available commands.
