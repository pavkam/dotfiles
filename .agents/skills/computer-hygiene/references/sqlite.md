# Large SQLite app databases

Check `${XDG_DATA_HOME:-$HOME/.local/share}/opencode/opencode.db` for OpenCode. On macOS, check `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb` for Cursor. Both can hold user history. Directory totals mix the database with logs, caches and other files.

## Measure unused pages

Choose the existing database path. This query reports page accounting without reading any conversation or credential values.

```sh
db="${XDG_DATA_HOME:-$HOME/.local/share}/opencode/opencode.db"
sqlite3 -readonly -header -column "$db" <<'SQL'
SELECT round(page_count * page_size / 1073741824.0, 2) AS database_GiB,
       round(freelist_count * page_size / 1073741824.0, 2) AS unused_GiB
FROM pragma_page_count, pragma_page_size, pragma_freelist_count;
SQL
```

Multiply the freelist count by the page size to estimate bytes held in completely free pages. SQLite can reuse them for new writes. A large freelist makes compaction worth considering. A near-zero result on a large database gives little evidence of savings from this check. Measure the main file and any existing `-wal` and `-shm` sidecars together for filesystem usage. Leave sidecar management to SQLite. [SQLite page accounting](https://sqlite.org/pragma.html#pragma_freelist_count)

## When compaction is requested

Identify open handles and coordinate a quiet write window. Prefer app-provided maintenance where available. For direct SQLite maintenance, check available space on the database and temporary volumes, including room for a private backup. In-place `VACUUM` can require up to twice the original file size in free space. Confirm the app can tolerate changes to implicit row IDs. [SQLite VACUUM](https://sqlite.org/lang_vacuum.html)

Create a consistent backup with SQLite's backup API or `VACUUM INTO`. Copying only the main file can miss committed writes in the WAL. Verify the backup, then compact the original through SQLite. An idle connection can remain open if SQLite obtains its locks. On contention, defer to the owner. In WAL mode, check the result of `PRAGMA wal_checkpoint(TRUNCATE)` before claiming disk savings.

Run `PRAGMA integrity_check` and compare table contents and schema with the backup from the quiet window. The SQLite CLI's `.sha3sum --sha3-256 --schema` provides a content digest where supported. Recheck page counts, allocated bytes including sidecars and free space on the same volume. Remove the temporary backup after verification.
