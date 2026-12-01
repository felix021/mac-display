# Working on mac-display

- Use a dedicated Git worktree for changes. Use the system Objective-C toolchain and shell scripts unless a task calls for something else.
- `src/main.m` is the dimming LaunchAgent. `ui/main.m` contains the menu bar, settings, hotkeys, and sleep controls. `ui/WindowMover.m` and `ui/MouseScroll.m` handle window placement and external-mouse scrolling respectively.
- Keep extended displays usable. Auto Dimming should only darken the built-in panel when it shares a mirror set with an awake external display. Disable the agent before restoring brightness during shutdown or uninstall.
- Keep standard shortcuts configurable and preserve saved bindings when adding new actions. Preserve the original window frame across a fill/restore pair. Leave trackpad and unidentified HID events alone.
- Build with `bash build.sh`. For shell changes, run `bash -n` on the scripts you touched. For dimming changes, start with `./build/MacDisplayAgent --dry-run --once --verbose` before changing actual brightness.
- Build and installation are separate. Run `install.sh` only when the task calls for installing or updating the local app. Preserve the signing identity for local upgrades when available.
- Keep credentials, private machine paths, binaries, and signing material out of Git and release assets. See [development and releases](docs/development.md) for build and release steps.
