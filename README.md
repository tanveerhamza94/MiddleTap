# MiddleTap

Three-finger **click** or **tap** on the trackpad sends a middle mouse click, and global **keyboard shortcuts** can put the Mac to sleep, lock it, control media, and more. It's a menu-bar app with no Dock icon, plus a settings window. Open it from the menu-bar icon → **Settings…**, or by opening MiddleTap from Applications while it is running.

## Build & install

```bash
xcode-select --install        # one time only, if you don't have the Command Line Tools
cd MiddleTap
chmod +x build.sh
./build.sh --install          # builds, copies to /Applications, launches
```

## First run

1. macOS asks for **Accessibility** access. Turn on MiddleTap in System Settings → Privacy & Security → Accessibility. The menu-bar item also has a "Grant Accessibility Permission…" shortcut. MiddleTap starts working within about 2 seconds, so you don't need to relaunch.
2. In the settings window's **General** tab, turn on **Launch at login** if you want it to start automatically.

## Keyboard shortcuts

Open the settings window's **Shortcuts** tab, click **+**, pick an action, click the **Keys** field, and press the combo. A combo needs ⌘, ⌃, or ⌥, except F1–F20, which work on their own.

| Group | Actions |
| --- | --- |
| System | Sleep, Lock screen, Sleep displays, Start screen saver |
| Media | Play/pause, Mute, Volume up, Volume down |
| Open | An application, a URL, or a shortcut from Apple's Shortcuts app |
| MiddleTap | Toggle three-finger click, Toggle three-finger tap |

- **Managing shortcuts:** each one has its own on/off switch. Double-click a shortcut (or press Return) to edit it, and use **−** or Delete to remove it. **Enable keyboard shortcuts** turns them all on or off at once.
- **Conflicts:** the editor warns you if a combo is already used by another MiddleTap shortcut, by macOS, or by another app. It also warns about plain ⌘ / ⇧⌘ combos, which would stop reaching the app you're using.
- **Count down before sleep:** an option that shows a 3-second countdown you can cancel before the Mac sleeps.
- **Menu bar:** active shortcuts are listed in the menu-bar menu with their keys, and you can click them there too.
- **Permissions:** shortcuts don't need Accessibility access, except the media keys.

## Recommended trackpad settings (to avoid conflicts)

- System Settings → Trackpad → Point & Click → **Look up & data detectors**: set it to "Force Click with One Finger", not "Tap with Three Fingers".
- System Settings → Accessibility → Pointer Control → Trackpad Options → **Use trackpad for dragging**: turn this off, or pick a non-three-finger style. Three-finger drag would be turned into a middle-button drag.
- Three-finger swipes (Mission Control, switching Spaces) still work. Finger movement cancels the tap.

## Notes

- **Rebuilding without losing permission:** run `./make-signing-cert.sh` once. It creates a self-signed certificate in your keychain, and `build.sh` signs every build with it, so macOS keeps the Accessibility permission across rebuilds. Without it, builds are signed ad-hoc, and the permission has to be re-granted after each rebuild.
- **Tuning:** tap time and movement tolerance are sliders in the settings window's **Trackpad** tab.
- **Icon:** `AppIcon.svg` is the source of the app icon, and `AppIcon.icns` is what gets bundled.
- **Private framework:** MiddleTap reads finger counts from Apple's private `MultitouchSupport` framework, the same one MiddleClick and BetterTouchTool use. A future macOS update could break it. If that happens, the app shows an alert instead of misbehaving.
- **External trackpads:** if you connect a Magic Trackpad while MiddleTap is running, click **Rescan** in the settings window's **General** tab. Trackpads are re-attached automatically after sleep.
- **Before resetting permissions:** quit MiddleTap before running `tccutil reset`. The app also removes its click hook within about 2 seconds if its permission is revoked while it runs.
