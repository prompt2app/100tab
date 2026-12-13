<p align="center"><img src="icon/icon_1024.png" width="128" alt="100tab"></p>

<h1 align="center">100tab</h1>

<p align="center">A lightweight, free, open-source window switcher for Mac: Option + Tab through individual windows with live thumbnails, and preview an app's windows by hovering its Dock icon</p>

<p align="center"><a href="https://github.com/prompt2app/100tab">GitHub</a> · <a href="https://gitee.com/prompt2app/100tab">Gitee</a></p>

<p align="center"><a href="README.md">简体中文</a> | English | <a href="README.ja.md">日本語</a></p>

---

The built-in Cmd + Tab switches between apps, not windows. With several IntelliJ projects or Chrome windows open you still have to hunt for the right one, and the Dock doesn't show what windows an app has.

Tools like DockDoor solve this, but they do too much and feel heavy: 200+ settings, gestures, media controls, calendar widgets and window tiling all bundled together in a 20+ MB download, while most people only use window switching and Dock previews every day. 100tab does just those two things: every window on its own card with a thumbnail, so you find the right one at a glance — with 18 settings and a download under 1 MB.

- **Switch by window**: every window gets its own card with a thumbnail, app icon and title
- **Option + Tab / Ctrl + Tab**: hold the modifier and press Tab to pick, release to switch. A quick tap jumps back and forth between your two most recent windows
- **Dock previews**: hover a Dock icon to see thumbnails of all that app's windows and click one to switch
- **Close on the spot**: the × on each card, or press W to close a window and Q to quit the app
- **Finds every window**: windows on other desktops, minimized and hidden windows are all listed; minimized and hidden ones go last with a label
- **Lightweight**: a single Swift file, tiny download. Free, no ads, no account

> ✨ Generated online with **[Prompt2App](https://prompt2app.dev)** — describe the app you want in one sentence and AI builds the whole project and packages it. Want something similar? [Generate one →](https://prompt2app.dev/create)

## 100tab vs DockDoor

100tab borrows the interaction model of the open-source [DockDoor](https://github.com/ejbills/DockDoor), rewritten from scratch with only the most-used features.

| | 100tab | DockDoor |
|---|---|---|
| Price / license | Free, MIT | Free, GPL-3.0 (paid Pro edition also available) |
| Download size | Under 1 MB | About 21 MB (1.42.5 dmg) |
| Code size | 1 Swift file, ~1,600 lines | 200+ Swift files, 40,000+ lines |
| Settings | 18, on 6 tabs | 200+ |
| Switch by window with thumbnails | ✅ | ✅ |
| Dock hover previews | ✅ | ✅ |
| Close, quit, minimize, hide | ✅ | ✅ |
| Window tiling, maximize, full screen | Not included | ✅ |
| Gestures, media controls, calendar widgets | Not included | ✅ |
| Styles | Frosted glass, dark / light | Liquid glass and many styles and colors |
| Auto update | Not yet | ✅ |

Pick DockDoor if you want every feature and fine-grained control; pick 100tab if you just want reliable window switching and Dock previews with few settings and a tiny footprint.

## Download

**[Download from the website](https://prompt2app.dev/en/apps/100tab/)** · [GitHub Releases](https://github.com/prompt2app/100tab/releases/latest)

Unzip and drag 100tab into Applications. Signed and notarized by Apple, so it opens with a double-click.

- macOS 14 or later, Apple silicon and Intel
- On first launch, grant two permissions (System Settings → Privacy & Security):
  - **Accessibility**: required, used to receive the shortcut and switch windows
  - **Screen & System Audio Recording**: used for window thumbnails. 100tab works without it, but shows app icons instead

## How to use

### Switch windows
**Hold Option, press Tab, release to switch.** `⌥ Tab` `⌃ Tab`

1. Hold Option (or Ctrl) and press Tab to show all windows
2. Keep pressing Tab to move forward, add Shift to go back, or use the arrow keys or mouse
3. Release Option to switch to the selected window; press Esc to cancel

The previous window is selected by default, so a quick Tab-and-release flips between two windows.

### Current app's windows only
**Use ` instead of Tab.** `` ⌥ ` `` `` ⌃ ` ``

Press Option + ` to list only the windows of the app you're in.

### Dock previews
**Hover a Dock icon to see its windows.**

Rest the mouse on an app's Dock icon and its windows pop up above it. Click a thumbnail to switch, click × to close a window, or right-click to minimize, hide, close or quit. Apps with no open windows don't show a preview.

Clicking the active app's Dock icon also minimizes its windows; click again to restore (can be turned off in Settings).

### Quick actions in the panel

| Action | How |
|---|---|
| Close window | Click × on the card, or press `W` |
| Quit app | Press `Q`, or right-click → Quit App |
| Minimize / hide | Right-click the card → Minimize / Hide App |
| Cancel | Press `Esc` |

## Settings

Click the menu bar icon → "Settings…", or open 100tab again from Applications.

| Tab | What you can change |
|---|---|
| Shortcuts | Turn Ctrl + Tab, Option + Tab and Cmd + Tab (replaces the system app switcher) on or off; current-app-only shortcut |
| Previews | Preview width and height (default 250 × 156, optional 16:10 lock); put minimized and hidden windows last |
| Appearance | System / Light / Dark, background opacity, spacing, unselected opacity, rounded corners, shadow |
| Dock | Hover previews, click the active app's icon to minimize |
| Excluded | Apps whose windows never appear in the switcher or Dock previews |
| General | Menu bar icon, launch at login, permission status, send feedback |

## FAQ

**Nothing happens when I press the shortcut?**

1. Check that Accessibility is on in Settings → General
2. When macOS is in "secure input" mode, no third-party tool receives key presses. It's usually an app (often Chrome) with focus left in a password field; quitting that app fixes it. Run `ioreg -l -w 0 | grep SecureInput` in Terminal to see which process holds it
3. If you use a key remapper such as Karabiner, the combination that reaches macOS may differ from what you press. Turn on both Ctrl + Tab and Option + Tab in Shortcuts

**Thumbnails show app icons instead of window contents?**

Turn on 100tab in System Settings → Privacy & Security → Screen & System Audio Recording. Minimized windows always show the app icon because macOS doesn't provide their contents.

## Build from source

Requires the Xcode command line tools (`xcode-select --install`).

```bash
git clone https://github.com/prompt2app/100tab.git
cd 100tab
./build.sh                 # build, install to /Applications and launch
OUT=./dist ./build.sh      # build into ./dist only
```

Without a Developer ID certificate the build falls back to ad-hoc signing; you may need to re-enable Accessibility after each rebuild.

## License

[MIT](LICENSE)
