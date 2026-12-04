# MacControl

MacControl is a native macOS menu bar app for managing a MacBook’s built-in display, sleep behavior, windows, and external mouse scrolling.

- **Auto Dimming** keeps the built-in panel dark while it mirrors an awake external display. It restores the previous brightness when that condition ends. Extended desktops keep their normal brightness.
- **Lock Prevent** keeps the Mac awake for a preset or custom duration and shows the remaining time in the menu.
- **Sleep Guard** can put the Mac to sleep on battery when the lid stays closed or when the built-in display is asleep and the idle delay has elapsed. Set a custom delay in Settings. Both rules pause while Lock Prevent runs.
- **Window shortcuts** move the focused window across displays, fill the current display’s usable area, and restore the previous size and position.
- **Reverse External Mouse Scrolling** reverses horizontal and vertical scrolling for recognized external mice. Trackpad scrolling follows macOS settings.

## Install

Use a Mac with Xcode Command Line Tools installed and an account that can write to `/Applications`. Auto Dimming requires a MacBook with a built-in panel and an external display. The current release was exercised on Apple silicon with macOS 27.

```bash
git clone https://github.com/felix021/mac-control.git
cd mac-control
bash install.sh
```

The installer builds and opens `/Applications/MacControl.app` and enables the per-user dimming agent. To install a specific version, check out its tag from [GitHub Releases](https://github.com/felix021/mac-control/releases) before running the installer. Releases include the source code for a local build.

Quit MacControl from its menu before upgrading. After reinstalling, check whether Auto Dimming is on or off as intended.

## Default shortcuts

| Shortcut | Action |
| --- | --- |
| `⌃⌥⌘D` | Toggle Auto Dimming |
| `⌃⌥⌘←` / `⌃⌥⌘→` | Move the focused window to the previous or next display |
| `⌃⌥⌘↑` | Fill the current display’s usable area, or move a full-screen window to the previous display |
| `⌃⌥⌘↓` | Restore the previous window frame, or move a full-screen window to the next display |
| `⌃⌘N` | Create an empty file in the current Finder folder |

Change the bindings in **Settings → Shortcuts**. Window controls and mouse scrolling require **System Settings → Privacy & Security → Accessibility**. Add MacControl from `/Applications`; the Shortcuts page can open the permission pane and show the installed app in Finder.

The app uses the system language by default. To choose one manually, open **Settings → General → Language**.

**Launch at Login** is available in **Settings → General**. **Reverse External Mouse Scrolling** is in **Settings → Mouse** and pauses while LinearMouse is running. **Dock Fix…** reloads the Dock and desktop Spaces after confirmation.

Use **Settings → Wi-Fi Triggers** to run a command or set built-in speaker volume to zero when the Mac joins a matching Wi-Fi network.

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
