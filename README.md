# mac-display

Mac Display Control is a native macOS menu bar app for managing a MacBook’s built-in display, sleep behavior, windows, and external mouse scrolling.

- **Auto Dimming** keeps the built-in panel dark while it mirrors an awake external display. It restores the previous brightness when that condition ends. Extended desktops keep their normal brightness.
- **Lock Prevent** keeps the Mac awake for a preset or custom duration and shows the remaining time in the menu.
- **Sleep Guard** can put the Mac to sleep on battery when the lid stays closed or when the built-in display is asleep and the idle delay has elapsed.
- **Window shortcuts** move the focused window across displays, fill the current display’s usable area, and restore the previous size and position.
- **Reverse External Mouse Scrolling** reverses horizontal and vertical scrolling for recognized external mice. Trackpad scrolling follows macOS settings.

## Install

Use a Mac with Xcode Command Line Tools installed and an account that can write to `/Applications`. Auto Dimming requires a MacBook with a built-in panel and an external display. The current release was exercised on Apple silicon with macOS 27.

```bash
git clone https://github.com/felix021/mac-display.git
cd mac-display
bash install.sh
```

The installer builds and opens `/Applications/MacDisplayControl.app` and enables the per-user dimming agent. To install a specific version, check out its tag from [GitHub Releases](https://github.com/felix021/mac-display/releases) before running the installer. Releases include the source code for a local build.

Quit Mac Display Control from its menu before upgrading. After reinstalling, check whether Auto Dimming is on or off as intended.

## Default shortcuts

| Shortcut | Action |
| --- | --- |
| `⌃⌥⌘D` | Toggle Auto Dimming |
| `⌃⌥⌘←` / `⌃⌥⌘→` | Move the focused window to the previous or next display |
| `⌃⌥⌘↑` | Fill the current display’s usable area |
| `⌃⌥⌘↓` | Restore the previous window size and position |

Change the bindings in **Settings → Shortcuts**. Window controls and mouse scrolling require **System Settings → Privacy & Security → Accessibility**. Add Mac Display Control from `/Applications`; the Shortcuts page can open the permission pane and show the installed app in Finder.

Enable mouse reversal in **Settings → General**. It defaults to off and pauses while LinearMouse is running.

## Command line

```bash
bash status.sh     # Check the dimming agent
bash enable.sh     # Enable it
bash disable.sh    # Disable it and restore saved brightness
bash toggle.sh     # Toggle it
bash uninstall.sh  # Remove the app and agent after disabling Auto Dimming
```

These controls manage Auto Dimming. Window shortcuts, mouse reversal, Lock Prevent, and Sleep Guard run in the menu bar app.

## Documentation

- [User guide and troubleshooting](docs/usage.md)
- [Architecture, builds, and releases](docs/development.md)
- [Repository instructions](AGENTS.md)

Auto Dimming and per-device mouse detection use private macOS APIs that can change with system updates. Build and test on your Mac before relying on these features.
