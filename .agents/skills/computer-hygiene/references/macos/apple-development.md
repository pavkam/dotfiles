# Apple development storage

```sh
du -x -k -d 1 "$HOME/Library/Developer/Xcode" 2>/dev/null | sort -rn
du -x -k -d 1 "$HOME/Library/Developer/CoreSimulator/Devices" 2>/dev/null | sort -rn
xcrun simctl list devices
```

- **Builds.** DerivedData contains rebuildable output and may also contain package checkouts. Check Xcode, build services, open paths, workspace identity and recent writes. Keep active builds, archives, source changes and the shared app used by test runners. A device build may use a custom path under the temporary directory.
- **Custom output paths.** Inspect large children of the user’s `$TMPDIR` for `Build/Intermediates.noindex`, `SDKStatCaches.noindex` and `ModuleCache.noindex`. Check for `SourcePackages/checkouts` and consumers of built apps. Inspect a project’s `.build` one level down and compare paths against `git worktree list --porcelain`. A real worktree, release scripts and compiler output can all share that directory.
- **Physical phones.** Match `xcrun devicectl list devices` against `~/Library/Developer/Xcode/iOS DeviceSupport`. Keep support for paired development devices. Keep Xcode, Command Line Tools and runtimes needed by development or tests.
- **Simulators.** Match each directory by UDID. A shutdown device may be reserved for an imminent run. Deleting it wipes installed apps, test fixtures and settings. Obtain approval for the devices being retired. Never delete a booted device or bypass a running test.

If consolidating to one device, coordinate the survivor's exact name and UDID with anyone running tests. Check whether the project creates missing devices by name or starts parallel lanes. Share the existing device and serialize tests where necessary. Keep project-specific environment variables in the project.

Immediately before each approved removal, recheck state and open files. Use `xcrun simctl delete "$udid"` on the exact shutdown device. Review unavailable devices individually before using any bulk command. Verify the list afterward. If the user wants a running device, coordinate with its owner and use `xcrun simctl bootstatus "$keep_udid" -b` when appropriate.

CoreSimulator may move data to temporary `Deleting-*` directories. Observe the relevant directories and free space until cleanup finishes or stabilizes. Let macOS remove the files. Report the measured gain and any pending reclamation.
