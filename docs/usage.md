# User guide

Open MacControl from Applications. Use its menu bar icon to open **Auto Dimming**, **Lock Prevent**, **Sleep Guard**, or **Settings**. The main menu also has checked switches for **Launch at Login** and **Reverse External Mouse Scrolling**.

Choose **Dock Fix…** and confirm **Restart Dock** if a display goes black and still shows the Dock. Restarting the Dock reloads the desktop Spaces. The Dock disappears briefly during the restart.

## Language

MacControl uses the system language by default. To choose another language, open **Settings → General → Language**. The menu and settings update immediately. Choose **Follow System** to return to the system language.

## Auto Dimming

In macOS Displays settings, mirror the built-in display with an external display. Turn on **Auto Dimming** in the app menu or press `Control-Option-Command-D`. The menu label shows `On` or `Off`.

The agent saves the built-in panel’s brightness and dims only that panel. It restores brightness when mirroring stops or all external displays in the mirror set go to sleep. After a mirrored external display briefly wakes without a change to the mirror arrangement, the agent may wait up to about 90 seconds to confirm that the display stays awake before dimming again.

Use **Auto Dimming → Restore Built-in Brightness** to restore brightness once. To keep the panel bright while mirroring, turn Auto Dimming off before restoring it. The feature sets brightness to zero and keeps the panel connected.

If the panel stays dark, turn off the agent and request a restore:

```bash
bash disable.sh
"$HOME/Library/Application Support/MacDisplay/MacDisplayAgent" --restore --once --verbose
```

The app’s **Open Agent Log** menu item opens the dimming log. See [development](development.md#build-and-verify) for a safe dry run.

## Lock Prevent

Choose 15 minutes, 60 minutes, 2 hours, 6 hours, 12 hours, 24 hours, or **Custom…**. The main menu shows a live `HH:MM:SS` countdown while the session is active. Choose **Cancel** or select the checked option again to end it early.

Lock Prevent uses macOS `caffeinate` to keep the display and the Mac awake. Keeping the display awake also holds off the idle screen saver and the lock it can trigger. The timer ends automatically and normally stops when the menu bar app quits. Manual locking, device-management policies, and macOS lid behavior can still take effect. Sleep Guard pauses during the countdown and resumes when it ends or is canceled.

## Sleep Guard

Background activity can keep the Mac awake even after you close the lid. Sleep Guard checks every 10 seconds and explicitly requests system sleep on battery power when a rule applies:

- **Sleep When Lid Closed** requests system sleep if the lid stays closed across checks.
- **Sleep When Idle** requests sleep when the lid is open, the built-in panel is asleep, and the idle delay has elapsed. In **Settings → Sleep Guard**, choose 5, 10, 15, or 30 minutes, or enter a positive whole number. The default is 5 minutes.

Both rules are on by default. The menu shows whether the rules are enabled or paused by Lock Prevent. Use **Open Sleep Guard Log** in the submenu to review sleep requests.

## Window shortcuts

Use **Settings → Shortcuts** to view the default bindings or click a binding to record a new one. Grant Accessibility access if the page says **Required**.

- Left and right move the focused window across logical displays in screen order. Moving left or right does nothing when only one logical display is available. Cross-display moves follow the macOS **Reduce Motion** setting.
- Up fills the usable area without entering full screen. The menu bar and Dock remain available. Down restores the previous size and position. The app tries native macOS window commands when available. Some apps constrain sizes, for example by rounding to a grid of text rows and columns.
- For a window in its own macOS full-screen Space, up moves it to the previous display and down to the next. The window briefly exits full screen and opens a full-screen Space on the target display. With one logical display, both shortcuts leave a full-screen window in place.
- After restarting the app, start a fresh fill-and-restore cycle if you used a window that was resized through the manual fallback. The fallback records prior frames in memory.

## Create a file in Finder

Press `Control-Command-N` in Finder to open a save panel in the current folder. Enter a name to create an empty file. MacControl leaves existing files intact. The first time you use this shortcut, allow MacControl to access Finder if macOS asks.

This binding replaces Finder's **New Folder with Selection** shortcut while MacControl is running. Change it in **Settings → Shortcuts** to free the original binding.

## Mouse reversal

Turn on **Reverse External Mouse Scrolling** from the menu bar or **Settings → Mouse**. Grant Accessibility access to MacControl. Quit LinearMouse if the menu says reversal is paused.

Both axes are reversed relative to the system scroll setting for recognized external USB or Bluetooth mice. Built-in devices, trackpads, and events with unidentified sources pass through. Device detection was verified with a Logitech M585/M590 and the built-in trackpad.

## Wi-Fi triggers

Open **Settings → Wi-Fi Triggers** and grant Location Services access if macOS hides the Wi-Fi name. Add a rule with an exact Wi-Fi name, or use **Use Current** to copy the connected network's name.

The app runs enabled matching rules when it detects a connection to that network, including when it starts on a matching network. A rule can set the built-in speaker volume to zero or run a shell command with `/bin/zsh -lc` from your home folder. A rule saved while connected takes effect the next time the app detects a connection. The rules list shows the result of the most recent run.

## Launch at login and permissions

On macOS 13 and later, a fresh installation registers the menu app as a login item by default. You can change this from the menu bar or **Settings → General** and approve the item in macOS System Settings if required. The dimming LaunchAgent is configured separately by the installer.

If a permission entry from an earlier build has a temporary name or stops working after an update, remove that entry and add `/Applications/MacControl.app` again. Ad-hoc signing can require a fresh grant after rebuilding. A stable signing identity avoids unnecessary permission changes across local updates.
