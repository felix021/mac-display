# Development and releases

## Components

| Path | Responsibility |
| --- | --- |
| `src/main.m` | Per-user Auto Dimming agent. Uses CoreGraphics to inspect mirror sets and private DisplayServices to read or set built-in brightness. Display notifications and a two-second poll detect topology changes and brightness drift. |
| `ui/main.m` | AppKit menu bar and settings, Carbon global shortcuts, LaunchAgent control, Sleep Guard checks, and the Lock Prevent `caffeinate` process. |
| `ui/WindowMover.m` | Accessibility-based window controls, native tiling when available, and geometry fallback for fill and restore. |
| `ui/MouseScroll.m` | Scroll event tap. Resolves mouse events to HID services through dynamically loaded private APIs and changes only recognized external-mouse scroll deltas. |
| `build.sh`, `build-ui.sh`, `install.sh` | Builds the agent and the app, signs the app bundle, and installs both when requested. |

The menu app is installed in `/Applications`. Agent logs and the Sleep Guard log live in `~/Library/Application Support/MacDisplay/`. The agent keeps its brightness-restore state in `~/Library/Application Support/InternalDisplayAutoDim/state.json` for compatibility with earlier versions. The LaunchAgent plist lives in `~/Library/LaunchAgents/`.

## Build and verify

Work in a dedicated Git worktree. Install Xcode Command Line Tools if `xcrun` or `clang` is unavailable.

```bash
bash build.sh
for script in *.sh lib/*.sh; do bash -n "$script" || exit; done
codesign --verify --strict build/MacDisplayControl.app
./build/MacDisplayAgent --dry-run --once --verbose
git diff --check
```

`build.sh` produces `build/MacDisplayAgent` and `build/MacDisplayControl.app`. The dry run prints the dimming decision without setting the brightness.

For local UI testing, quit the installed menu app before opening a test build so the global shortcuts can register. Confirm that Accessibility is granted for the build being tested. Useful hardware checks:

- Switch between mirroring and extension and confirm that dimming and brightness restoration follow only an awake mirror.
- Try left and right window movement on two displays, then verify that the same shortcuts are quiet on one display.
- In Terminal and another resizable app, fill and restore a window. Verify that app-constrained sizes settle without snapping back.
- Test both axes with an external mouse and check that trackpad scrolling stays the same. Verify the pause with LinearMouse.
- Check the Lock Prevent countdown and cancellation. Exercise Sleep Guard on battery only when it is safe to put the Mac to sleep.

## Local signing

Ad-hoc signing is the default. To keep Accessibility grants across local builds, reuse the same suitable signing identity. Build with a Keychain identity:

```bash
MAC_DISPLAY_SIGN_IDENTITY="Your code-signing identity" bash build.sh
```

To sign directly with a PEM containing a certificate and its private key, install [rcodesign](https://github.com/indygreg/apple-platform-rs) and run:

```bash
MAC_DISPLAY_SIGN_PEM=/path/to/signing.pem bash build.sh
```

Set `MAC_DISPLAY_RCODESIGN` to the executable’s full path if needed. The same environment variables also apply to `install.sh`. Keep signing material outside the repository. Local signing and public distribution have separate requirements. A prebuilt app for distribution outside the Mac App Store should use Developer ID Application signing and Apple notarization.

## Release process

1. Update `APP_VERSION` and increment `APP_BUILD_VERSION` in `build-ui.sh`.
2. Update the README and user guide for visible behavior changes. Run the build and verification steps above.
3. Merge the tested changes into `main` and push. Create a GitHub release for the matching `vMAJOR.MINOR.PATCH` tag on that commit.
4. Review the public release notes and assets for credentials and machine-specific paths. Publish the source archives by default. Attach a prebuilt release only after it has been signed and notarized for distribution.

The About page shows the app version and Git commit when built from a checkout. Builds from a source archive without Git metadata show the commit as `unknown`.
