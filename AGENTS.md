# Agent guide

## Maintain the shared setup

- Start with `git status --short`. Preserve existing local edits, backups, and unrelated changes.
- Add settings that are intentionally shared and useful on a fresh machine. Prefer small, reviewed configuration files and portable paths. Keep project-specific settings in the project that uses them.
- Use `install.sh` as the source of truth for packages and installation paths. Reuse its linking and backup logic for managed files. When adding or removing a tool, check its installer entries, configuration links, shell hooks, and README references together.
- Keep the package list tied to tools the setup uses. For local package cleanup, check installed dependents and actual usage before removing software.
- Keep startup files lightweight. Put interactive shell behavior in `.zshrc` and keep `.zshenv` focused on environment setup needed by scripts as well as interactive shells.
- Keep README examples and screenshots aligned with the current setup. Review screenshots for private data and remove outdated images when the setup changes.

## PII and machine-specific settings

Share reusable settings such as keybindings, formatting rules, themes, and tool defaults. Keep credentials, private keys, account details, personal identifiers, internal hostnames and URLs, device IDs, and absolute paths into a user's home directory in local configuration. Keep generated files, caches, histories, logs, plugin downloads, and session state local too.

- Use `~/.zshenv.local` for local environment variables and paths, and `~/.zshrc.local` for local aliases and functions.
- Keep private SSH hosts and identity settings in the account's own SSH config. The repository's SSH fragment is for shared defaults.
- Keep the Rex entrypoint, hosts, and machine-specific plugins local. Share portable keybindings through `.config/rex/dotfiles.lua`.
- For an app with a mixed settings file, extract only the reviewed portable settings. Use its local override or include mechanism when available. Keep the original local file and its contents out of Git.

Review the exact files and diff intended for sharing. Check comments, examples, screenshots, and generated artifacts for personal information as well as credentials. When reporting a finding, identify the affected file and setting using redacted values.

## Repair and verify

1. Reproduce the issue at its normal entry point. For install problems, check the relevant platform branch, the destination link, and `~/.dotfiles.log`. Use `~/.dotfiles.backup` when restoring a replaced file.
2. Fix the shared source or installer when the issue affects fresh installs. Use the local override for a machine-specific issue. Preserve neighboring settings and user data.
3. If an issue involves private data in a shared file, move the private value into local configuration and verify the shared copy still works. If a credential was published, flag it for rotation. Get authorization before rewriting history or force-pushing.
4. Run checks that cover the change. Use `bash -n install.sh` for installer syntax, `zsh -n` for changed Zsh files, and `git diff --check` for the diff. For installer changes, exercise a fresh setup and a rerun in an isolated environment when practical. Test macOS-only behavior on macOS and Linux package paths on the relevant distro.
5. Before publishing, inspect the staged paths and diff for private data and unrelated changes. Report the checks that ran and any behavior still unverified.
