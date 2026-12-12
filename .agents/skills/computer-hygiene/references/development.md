# Development tools and project artifacts

## Rebuildable downloads

After the shared checks, consider idle entries in `~/.npm/_cacache`, `~/.npm/_npx`, `~/.nuget/packages`, `~/.local/share/NuGet/http-cache`, `~/.gradle/caches`, `~/go/pkg/mod`, `~/.cargo/registry` and `~/.terraform.d/plugin-cache`. Check custom cache locations and linked files. Use tool-supported cleanup when possible. A running npx service can execute directly from a hash-named cache folder. Map processes to those folders and preserve live copies.

## Installed tools

For `~/.local/share/*/versions`, `~/.nvm/versions/node`, `~/.dotnet/sdk`, `~/.rubies` and Python site-packages, check command links, active executables, package dependents, project pins and rollback requirements. Older Node versions can hold the only installation of a global CLI. Check virtual environment interpreter links, including when a Homebrew Python version appears absent. Prefer uninstalling through the owning version manager. Ask before removing optional software or extensions.

## Worktrees and tests

Find the relevant project roots and inspect `git -C "$repo" worktree list`. For each candidate, check `git -C "$wt" status -sb`, `git -C "$wt" log -1 --format=%cr`, recent filesystem changes and running processes. Never discard worktrees or repositories for space.

- Narrow searches for .NET `bin` and `obj` to identified projects. Verify generated outputs before considering `dist`, `build`, `.next` or `target`. A generic bin directory may hold scripts.
- Measure inactive dependencies with `find "$project" -name node_modules -type d -prune -exec du -sk {} + | sort -rn`. Check lockfiles and reinstall cost.
- Treat screenshots, recordings, logs, test output and shared test binaries as potential evidence or inputs to another run. Confirm the owner is done.
- Preserve agent conversations under `~/.claude/projects`, `~/.cursor/chats` and `~/.codex/sessions`. Only consider old sessions with specific authorization. Exclude current work, agent memory and indexes. Age alone never authorizes deleting conversations.
