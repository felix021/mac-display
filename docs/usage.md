# User guide

Open Mac Display Control from Applications. Its icon in the menu bar opens **Auto Dimming**, **Lock Prevent**, **Sleep Guard**, and **Settings**.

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

Lock Prevent uses macOS `caffeinate` to keep the display and the Mac awake. Keeping the display awake also holds off the idle screen saver and the lock it can trigger. The timer ends automatically and normally stops when the menu bar app quits. Manual locking, device-management policies, lid events, and Sleep Guard can still take effect.

## Sleep Guard

Sleep Guard checks every 10 seconds while the menu bar app is running. Both rules apply on battery power:

- **Sleep When Lid Closed** requests system sleep if the lid stays closed across checks.
- **Sleep When Idle** requests sleep when the lid is open, the built-in panel is asleep, and the idle delay has elapsed. The default delay is 5 minutes. Available delays are 5, 10, 15, and 30 minutes.

Both rules are on by default. The main menu shows their state next to **Lid Close** and **Idle**. Disable the relevant rule if you want Lock Prevent to keep the Mac awake through an event that otherwise triggers Sleep Guard. Use **Open Sleep Guard Log** in the submenu to review sleep requests.

## Window shortcuts

Use **Settings → Shortcuts** to view the default bindings or click a binding to record a new one. Grant Accessibility access if the page says **Required**.

- Left and right move the focused window across logical displays in screen order. Moving left or right does nothing when only one logical display is available. Cross-display moves follow the macOS **Reduce Motion** setting.
- Up fills the usable area without entering full screen. The menu bar and Dock remain available. Down restores the previous size and position. The app tries native macOS window commands when available. Some apps constrain sizes, for example by rounding to a grid of text rows and columns.
- After restarting the app, start a fresh fill-and-restore cycle if you used a window that was resized through the manual fallback. The fallback records prior frames in memory.

## Mouse reversal

In **Settings → General**, turn on **Reverse External Mouse Scrolling**. Grant Accessibility access to Mac Display Control. Quit LinearMouse if the settings page says reversal is paused.

Both axes are reversed relative to the system scroll setting for recognized external USB or Bluetooth mice. Built-in devices, trackpads, and events with unidentified sources pass through. Device detection was verified with a Logitech M585/M590 and the built-in trackpad.

## Launch at login and permissions

On macOS 13 and later, a fresh installation registers the menu app as a login item by default. You can change this in **Settings → General** and approve the item in macOS System Settings if required. The dimming LaunchAgent is configured separately by the installer.

If a permission entry from an earlier build has a temporary name or stops working after an update, remove that entry and add `/Applications/MacDisplayControl.app` again. Ad-hoc signing can require a fresh grant after rebuilding. A stable signing identity avoids unnecessary permission changes across local updates.
