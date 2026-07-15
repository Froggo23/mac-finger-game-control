# Mac Finger Game Control

Native macOS camera hand-control prototype for Roblox-style games. It uses Apple Vision hand pose tracking and sends real keyboard key down/up events through macOS Accessibility.

This project is inspired by `minwoo19930301/mac-hand-control`, but it targets game movement instead of Spaces/fullscreen shortcuts.

## Gestures

- Fold index finger: holds `A`.
- Fold middle finger: holds `W`.
- Fold ring finger: holds `D`.
- Fold pinky finger: holds `S`.
- Fold multiple fingers: holds multiple movement keys.
- Thumb-index pinch: taps `Space` for jump.
- Thumb-middle pinch: taps `I` for Roblox-style zoom in.
- Thumb-ring pinch: taps `O` for Roblox-style zoom out.
- Fist: taps `E`.
- All fingers spread out: releases movement keys and stops.

## Build

```sh
./build.sh
```

The app bundle is created at:

```txt
build/Mac Finger Game Control.app
```

## Use

1. Open the app from `build/Mac Finger Game Control.app`.
2. Approve Camera permission.
3. Click `Enable AX` and allow the app in System Settings > Privacy & Security > Accessibility.
4. Put Roblox or another game in front.
5. Fold individual fingers as button controls.

The debug window can stay floating while you play, or you can close it and keep the menu bar item running.

## Package

```sh
./package.sh
```

This creates:

```txt
dist/Mac-Finger-Game-Control.dmg
```

## Notes

- If a gesture gets confused, use `Reset` in the app or menu bar.
- If a key seems stuck, use `Release` or spread all fingers out.
- Some games may require you to click back into the game after opening the debug window.
- This is ad-hoc signed for local use, so macOS may show an extra security prompt the first time you run it.
