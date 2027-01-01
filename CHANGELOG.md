# Changelog

## [Unreleased]

### Added
- Warning at launch in extend mode when "Displays have separate Spaces" is off: with it off, the Dock and menu bar can stay on the ReviveScreen display.

## [1.3.0] - 2026-12-31

### Added
- Optional password with a sign-in page; the URL then carries no code.
- Optional second factors: authenticator code (TOTP) and approval on the Mac. "Forget Devices" signs everybody out.
- Mouse (click, double click, drag, right click, movement, wheel) and keyboard control from a computer.

### Changed
- "Allow iPad Touch Control" is now "Allow Remote Control". With a password, any signed-in device can control, one at a time.
- The menu shows two URLs: the `.local` name and the first private IP address.

## [1.2.0] - 2026-12-30

### Added
- Optional touch control from the iPad. Off by default; the setting is remembered.
- Gestures: tap (click), double tap (double click), swipe (scroll), hold and lift (right click), hold and move (drag), pinch (zoom with Command + keypad plus or minus).
- Touch control is tied to one iPad's IP address and needs the Accessibility permission.

## [1.1.0] - 2026-12-29

### Added
- Home screen icon on the iPad, and an app icon on the Mac.

## [1.0.1] - 2026-12-29

### Fixed
- **Display sleep**: ReviveScreen no longer quits when the Mac's display goes to sleep.
- **Capture restart**: streaming to the iPad resumes by itself after the display wakes, or after other unexpected capture stops.
- If you stop the screen capture yourself from macOS, it stays stopped.

## [1.0.0] - 2026-12-29

First public release.

### Added — Display
- **Extend**: a virtual display that turns an old iPad into a second monitor for the Mac.
- **Mirror**: the main display, shown with its aspect ratio preserved.
- **Selectable resolution**: 1024x768 (default), 1280x800, 1366x1024, 1334x750.
- View only: no touch or keyboard input is sent to the Mac.

### Added — iPad client
- **No app to install**: the screen is shown in Safari, down to iOS 9 (iPad 2).
- **Full screen** from the Home Screen icon.
- **Keep awake**: after one tap the iPad stays on while the Mac is streaming.

### Added — Mac app
- **Menu bar app** with no Dock icon.
- **Connect by QR code** or by copying the URL.
- **Access token** required on every request, stored in a file readable only by the user.
- **Start at login**.

### Added — Build
- `run.sh` builds and opens the app; `./run.sh --selftest` runs the built-in tests.
- `release.sh` builds a universal DMG, signed and notarized with your Developer ID.

### Requirements
- macOS 14 or later.
- The picture travels over plain HTTP: use it on a trusted local network only.
- Uses a private Apple API for the virtual display, which a macOS update can break.
