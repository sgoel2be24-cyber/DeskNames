# DeskNames

Give your macOS desktops (Spaces) real names. Instead of "Desktop 1, Desktop 2…", Mission Control shows the names you choose.

macOS has no way to rename desktops, so DeskNames runs in the menu bar and draws your names over the original labels while Mission Control is open. Quit it and the original labels come back.

- Works in both forms of the Mission Control strip: text only, and thumbnails
- Names stay with their desktop when you reorder desktops
- Clicks pass through to Mission Control as usual

## Install

Requires macOS 14 or later and Xcode. Developed and tested on macOS 27; earlier versions are untested.

```bash
./build.sh
```

This builds the app and installs it to `~/Applications/DeskNames.app`. Open it, then turn on DeskNames in **System Settings → Privacy & Security → Accessibility**.

## Use

Click the menu bar icon and choose **Rename Desktops…**. Names save as you type. Leave one empty to use the original.

## Good to know

- **Accessibility permission** is only used to find where the desktop labels are. The app makes no network requests.
- **After rebuilding**, macOS treats the app as new. If names stop showing, run `tccutil reset Accessibility local.desknames` and turn the permission on again.
- The app uses a private macOS API to list desktops, so a macOS update could break it.
- Labels are matched by the English text "Desktop N", or by their order in the list.

## Adjusting label position

If labels are slightly off, move them by a number of points:

```bash
defaults write local.desknames nudgeY -float 2
```

`nudgeX` works the same way. To record label positions to `~/Library/Logs/DeskNames.log`, run `defaults write local.desknames debugLog -bool true`.
