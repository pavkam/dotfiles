# Development tools and project artifacts

## Rebuildable downloads

After the shared checks, consider idle entries in `~/.npm/_cacache`, `~/.npm/_npx`, `~/.nuget/packages`, `~/.local/share/NuGet/http-cache`, `~/.gradle/caches`, `~/go/pkg/mod`, `~/.cargo/registry` and `~/.terraform.d/plugin-cache`. Check custom cache locations and linked files. Use tool-supported cleanup when possible. A running npx service can execute directly from a hash-named cache folder. Map processes to those folders and preserve live copies.

## Installed tools

For `~/.local/share/*/versions`, `~/.nvm/versions/node`, `~/.dotnet/sdk`, `~/.rubies` and Python site-packages, check command links, active executables, package dependents, project pins and rollback requirements. Older Node versions can hold the only installation of a global CLI. Check virtual environment interpreter links, including when a Homebrew Python version appears absent. Prefer uninstalling through the owning version manager. Ask before removing optional software or extensions.

Claude Code and Cursor Agent can leave complete releases in `~/.local/share/{claude,cursor-agent}/versions`. Resolve `~/.local/bin/claude`, `agent` and `cursor-agent`, and inspect the `cursor` wrapper if present. On macOS, GitKraken CLI has its own selector at `~/Library/Application Support/GitKrakenCLI/gk` alongside `versions/`, settings and sessions. Verify the selected executable still resolves after retiring an old release.

## Duplicate agent skills

Skill installers can create dozens of hidden tool directories in one run. Look under `~/.<tool>/skills/`, `~/.config/<tool>/skills/` and nested paths such as `~/.pi/agent/skills/`. A cluster of matching timestamps is a quick way to find candidates.

For an apparently unused agent, inspect the *whole* tool directory, including hidden files and symlinks. For physical copies, compare the entire skill tree with its installed source (often `~/.agents/skills/<name>`) using `diff -qr "$shared_skill" "$candidate_skill"` after checking both trees for links. Verify that installed agents still discover their skills. A directory containing only a confirmed duplicate can be retired as a unit. A sibling such as `mcp.json`, `mnemosyne/` or a modified reference changes that decision. Count the folders cleared separately from bytes reclaimed.

## Worktrees and tests

Find the relevant project roots and inspect `git -C "$repo" worktree list`. For each candidate, check `git -C "$wt" status -sb`, `git -C "$wt" log -1 --format=%cr`, recent filesystem changes and running processes. Never discard worktrees or repositories for space.

- Narrow searches for .NET `bin` and `obj` to identified projects. Verify generated outputs before considering `dist`, `build`, `.next` or `target`. A generic bin directory may hold scripts.
- Measure inactive dependencies with `find "$project" -name node_modules -type d -prune -exec du -sk {} + | sort -rn`. Check lockfiles and reinstall cost.
- Treat screenshots, recordings, logs, test output and shared test binaries as potential evidence or inputs to another run. Confirm the owner is done.
- Preserve agent conversations under `~/.claude/projects`, `~/.cursor/chats` and `~/.codex/sessions`. Only consider old sessions with specific authorization. Exclude current work, agent memory and indexes. Age alone never authorizes deleting conversations.
