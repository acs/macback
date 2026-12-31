# MacBack — Reference

Details on how MacBack works, its configuration, files, command-line flags,
packaging, and limitations. For the general description and install steps see
[README.md](README.md).

## The company-wallpaper use case

1. Set your personal wallpaper in **System Settings → Wallpaper**. This can be a
   still image, a dynamic wallpaper, or an aerial video.
2. While MacBack is running, it watches the wallpaper and saves a snapshot of it
   automatically (within a few seconds of a change). Change the wallpaper in
   **System Settings → Wallpaper** anytime, or use **Open Wallpaper Settings…**
   in the settings window.
3. At login, your company's management software changes the wallpaper to the
   corporate one. The watcher notices and puts your wallpaper back within
   seconds.
4. Switch any time with **Set User Wallpaper** and **Set Corporate Wallpaper**
   in the menu-bar menu — both are saved automatically whenever they are
   active, so both entries are always available.

Aerial videos, dynamic wallpapers, and still images are all supported: MacBack
restores the exact choice by writing macOS's own wallpaper store and restarting
its wallpaper engine.

## Why "at login" rather than "at boot"?

macOS only allows a user's wallpaper to be changed from inside that user's logged-in GUI
session. Before login there is no desktop to change. The earliest reliable moment is
therefore login, which is what MacBack hooks into using a per-user LaunchAgent.

## Configure

Click the arrow icon in the menu bar → **Settings…**

- **Start MacBack at login** – installs/removes the LaunchAgent. Wallpaper
  watching and restoring are automatic, with no delays to configure.
- **Set User Wallpaper / Set Corporate Wallpaper** – the menu-bar entries that
  state which wallpaper you want to keep. The tick shows *your choice*, not what
  happens to be on screen, so it no longer moves to Corporate when the company's
  wallpaper appears behind your back. Choosing one puts it in place at once.
  **The choice survives a reboot** and changes only when you change it: if you
  choose the corporate wallpaper, that is what stays until you choose yours
  again. Both wallpapers are captured automatically while they are active; the
  settings window only shows what is saved.
- **About MacBack** – last menu entry; shows the app description and the
  open-source project home at <https://github.com/acs/macback>.
- **Open Wallpaper Settings…** – in the settings window; opens the system
  wallpaper pane so you can pick your personal wallpaper there.

There is deliberately no wallpaper *selection* in the app: the personal
wallpaper MacBack keeps is simply your own last personal wallpaper as seen while
MacBack runs.

## How it works

1. At login, launchd starts `MacBack.app/Contents/MacOS/MacBack --login`.
2. MacBack runs a small watcher that re-reads the system wallpaper store every
   ~10 seconds. Whenever the current wallpaper differs from the snapshot in its
   matching slot, it snapshots it there: personal wallpapers go to the *user*
   slot, company-managed ones (anything under `/Library/Application Support`
   outside `com.apple`, or with `Hexnode`/`MDM` in the provider or path) go to
   the *corporate* slot. Neither slot can be overwritten by the other kind.
3. The watcher re-checks every ~10 seconds. Whenever any connected display is
   showing a company-managed wallpaper, it re-reads macOS's wallpaper store
   (`~/Library/Application Support/com.apple.wallpaper/Store/Index.plist`) and
   writes the remembered wallpaper onto every connected display, into both of
   the store's slots: the desktop picture and the lock screen (macOS's `Idle`
   choice), so locking the screen cannot go on showing the company wallpaper
   either. Other displays and macOS's own bookkeeping are left alone. Restoring
   only the wallpaper — rather than putting back a whole store captured earlier
   — is what keeps a personal wallpaper from dragging an old company wallpaper
   back with it. `WallpaperAgent` is then restarted, the desktop picture is
   verified across every connected display, and the previous store is rolled
   back if macOS rejects it. Automatic restores run at most once a minute, and
   only while the wallpaper you chose is your own; choose the corporate
   wallpaper and MacBack leaves it alone until you choose yours again.
4. It stays in the menu bar so you can restore manually or change settings.

A per-user file lock keeps a second copy from running (for example when the login item
starts while you already launched the app by hand).

### Files and CLI

| Item | Location |
| --- | --- |
| Preferences | `defaults read com.alvaro.MacBack` |
| App log | `~/Library/Logs/MacBack.log` |
| launchd log | `~/Library/Logs/MacBack.launchd.log` |
| Remembered user wallpaper snapshot | `~/Library/Application Support/MacBack/WallpaperSnapshot.plist` |
| Remembered corporate wallpaper snapshot | `~/Library/Application Support/MacBack/CorporateWallpaperSnapshot.plist` |
| Store backup made before a restore | `~/Library/Application Support/com.apple.wallpaper/Store/Index.plist.macback-backup` |
| Login item | `~/Library/LaunchAgents/com.alvaro.MacBack.agent.plist` |

Useful command-line flags:

```bash
MacBack.app/Contents/MacOS/MacBack --apply                  # restore the saved user wallpaper now
MacBack.app/Contents/MacOS/MacBack --print-system-wallpaper # show the provider/choice per display, the active slot, the lock-screen slot, the wallpaper you have chosen and whether a restore is needed (works for aerials)
MacBack.app/Contents/MacOS/MacBack --restore-remembered     # restore the saved user wallpaper
MacBack.app/Contents/MacOS/MacBack --restore-corporate      # restore the saved corporate wallpaper
MacBack.app/Contents/MacOS/MacBack --install-agent          # enable start at login
MacBack.app/Contents/MacOS/MacBack --uninstall-agent        # disable start at login
```

## Distributing to colleagues

```bash
./package.sh
```

creates:

| File | Use |
| --- | --- |
| `dist/MacBack.dmg` | Preferred: open it, drag MacBack into Applications |
| `dist/MacBack.zip` | Alternative if DMG transfer is blocked |
| `dist/SHA256SUMS.txt` | Checksums for the two files above |

Both are universal binaries (Apple silicon and Intel) and require macOS 14+.

The build is **ad-hoc signed**, not notarized by Apple, so each recipient has to
approve it once:

1. Drag MacBack to Applications.
2. Try to open it.
3. System Settings → Privacy & Security → **Open Anyway**, then confirm.
4. Menu-bar icon → Settings… → enable **Start MacBack at login**.

To remove that warning you need an Apple Developer Program membership and a
“Developer ID Application” certificate. Then sign with the hardened runtime,
notarize and staple before packaging:

```bash
codesign --force --options runtime --timestamp \
  --sign "Developer ID Application: Your Name (TEAMID)" build/MacBack.app
ditto -c -k --keepParent build/MacBack.app /tmp/MacBack-notarize.zip
xcrun notarytool submit /tmp/MacBack-notarize.zip --keychain-profile AC_PASSWORD --wait
xcrun stapler staple build/MacBack.app
SKIP_BUILD=1 ./package.sh
```

Create the `AC_PASSWORD` profile once with
`xcrun notarytool store-credentials AC_PASSWORD`.

## Notes and limitations

- The watcher reacts to what macOS is actually showing, so there are no delays
  to tune: it notices changes within ~10 seconds wherever they come from.
  Automatic restores keep a minute between them, and stop entirely while the
  wallpaper you chose is the corporate one: the choice is what MacBack goes by,
  not what it happens to see.
- If an MDM profile continuously re-applies the corporate wallpaper, the profile wins;
  MacBack can only restore when the profile is not actively overriding it.
- Restoring writes macOS's private wallpaper store and restarts `WallpaperAgent`.
  This is not a documented Apple interface, so a future macOS update could change the
  format. MacBack keeps a backup of the previous store and rolls back if verification
  fails. The desktop may redraw or flash briefly while the engine restarts.
- The corporate wallpaper is saved in its own slot and can be restored with
  **Set Corporate Wallpaper**. In the unlikely case that your *own* wallpaper
  is misclassified as corporate (for example it lives under `/Library/Application
  Support`), it lands in the corporate slot instead — check the settings window
  if the two entries look swapped.
- The app is ad-hoc signed for local use.
- Builds are universal (`arm64` + `x86_64`); every Mac needs macOS 14 or later.
- If you change the bundle identifier, update `AppInfo.bundleID` and the LaunchAgent
  label together.
