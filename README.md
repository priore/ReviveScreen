# ReviveScreen

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-blue)
![Swift](https://img.shields.io/badge/Swift-F05138?logo=swift&logoColor=white)
![Client: iOS 9+ / iPad 2](https://img.shields.io/badge/client-iOS%209%2B%20%2F%20iPad%202-lightgrey)
![Universal binary](https://img.shields.io/badge/binary-universal-informational)
![No dependencies](https://img.shields.io/badge/dependencies-none-brightgreen)
[![MIT license](https://img.shields.io/badge/license-MIT-green)](LICENSE)

[![Latest release](https://img.shields.io/github/v/release/priore/ReviveScreen)](https://github.com/priore/ReviveScreen/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/priore/ReviveScreen/total)](https://github.com/priore/ReviveScreen/releases)
[![Stars](https://img.shields.io/github/stars/priore/ReviveScreen)](https://github.com/priore/ReviveScreen/stargazers)
[![Last commit](https://img.shields.io/github/last-commit/priore/ReviveScreen)](https://github.com/priore/ReviveScreen/commits)
[![Discussions](https://img.shields.io/github/discussions/priore/ReviveScreen)](https://github.com/priore/ReviveScreen/discussions)

Give an old iPad a second life: use it as an extended or mirrored display for your Mac. The iPad needs only Safari (designed for an iPad 2 on iOS 9), nothing to install. Optional remote control: touch gestures on the iPad, or mouse and keyboard from a computer, control the Mac. Off by default. Optional password with two-factor sign-in.

<!-- Photo placeholder: add docs/ipad2.jpg (an iPad 2 showing the Mac display) and link it here. -->

## Why

I had an old iPad 2 lying around and wanted to use it as a screen for my Mac. I tried several solutions, looking for one that would still work on such an outdated version of iOS, and none of them did. So I built my own: the iPad only has to open a web page in Safari.

## Requirements

- macOS 14 or later.
- Xcode or the Command Line Tools, to build.
- Mac and iPad on the same trusted network.

## Usage

1. Run `./run.sh`: it builds `ReviveScreen.app` and opens it. An iPad icon appears in the menu bar.
2. First launch: allow **ReviveScreen** in System Settings > Privacy & Security > Screen Recording, then reopen the app.
3. If the macOS firewall asks to accept incoming connections, choose Allow, otherwise the iPad keeps waiting. It may ask again after a rebuild.
4. On the iPad, open in Safari one of the two URLs shown in the menu: the Mac's `.local` name or its IP address (`http://HOST:8765/?k=TOKEN`; with a password, `http://HOST:8765/` and a sign-in page). "Show QR Code" displays it as a QR code (the iOS 9 Camera app cannot scan QR codes: type the URL or use a scanner app).
5. Full screen: Share > Add to Home Screen, then open it from the icon.
6. To keep the iPad awake, set Auto-Lock to 2 minutes, open the page and tap the screen once (while "Tap to keep the screen on" is shown). Tap again if the page reloads. When the Mac stops streaming, the iPad locks by itself.

### Menu

- **Extend Display** (default): the iPad is an additional display. Arrange it in System Settings > Displays.
- **Mirror Main Display**: the iPad shows your main screen, scaled to fit.
- **Resolution**: 1024x768 (default), 1280x800, 1366x1024, 1334x750.
- **Start at Login**: move the app to a permanent place (for example `/Applications`) before enabling it.
- **Allow Remote Control**: off by default. Allow ReviveScreen in System Settings > Privacy & Security > Accessibility, then reopen the app. The choice is remembered, and is turned off when you turn the password on or off. Touches and the mouse move the Mac's own pointer.
  - Without a password: open the page on the iPad first, with only one device connected. Control is tied to its IP address; if that changes, turn it off and on again.
  - With a password: any signed-in device can control, one at a time. Another one can take over after a few idle seconds.
  - The first tap after loading the page on the iPad only keeps the screen on.
  - Gestures: tap to click, tap twice to double-click, one-finger swipe to scroll, hold then lift to right-click, hold then move to drag, pinch to zoom.
  - Pinch sends Command + keypad plus or minus to the frontmost app, which may not be the one under your fingers.
  - From a computer: left click, double click and drag, right click, pointer movement, scroll wheel, and typing. On non-Mac computers Ctrl acts as Command. Shortcuts reserved by the browser or the system (such as Cmd+Tab or Cmd+W) do not arrive, dead keys and input methods are not supported, and there is no Shift or Command click, middle button or on-screen iPad keyboard.
- **Set Password… / Turn Off Password**: protects the page with a password (6 to 64 characters). The URLs then carry no code. If it is digits only, also turn on the authenticator code.
- **Require Authenticator Code**: also asks for a time-based code. Scan the QR code shown on the Mac with an authenticator app on your phone. Needs a password.
- **Require Approval on Mac**: each new device must also be allowed in a dialog on the Mac, within 60 seconds. An approved device is remembered. Needs a password.
- **Forget Devices**: signs out every device and forgets the approved ones. Changing any password setting does the same.
- **Quit**: stops streaming; the virtual display disappears.

Changing mode or resolution restarts the app.

## Security

- Plain HTTP: anyone who can sniff the network can read the token or password, the session cookie, your screen and what you type. Use it **only on a trusted LAN**, and never expose port 8765 to the internet.
- In mirror mode, everything on your main screen is streamed.
- With remote control on, someone who can intercept or tamper with traffic on the network could control the Mac, including its keyboard, not only see the screen.
- Without a password, the IP check is not authentication. Anyone holding the iPad with the page open controls the Mac.
- Turn remote control off when you do not need it.
- With a password: only its salted PBKDF2 hash is stored, sessions last 30 days, and 5 failed sign-ins from one address start a growing wait (failures are forgotten one hour after the wait ends; while the table of 1024 addresses is full, new addresses are refused). After a denied or expired approval, that address cannot ask again for a few minutes. Settings are in `~/Library/Application Support/ReviveScreen/auth.json`; if that file is damaged, access stays locked until you set or turn off the password from the menu. The authenticator secret is stored in the same file, readable only by your user.
- The 8-digit token is stored in `~/Library/Application Support/ReviveScreen/.token`. To change it, delete that file and restart the app.

## Private API caveat

The extended display uses a private Apple API (`CGVirtualDisplay`). A macOS update can break it, and apps using private APIs are not accepted on the Mac App Store.

## Build and release

- `./run.sh` builds for the current architecture and opens the app.
- `./run.sh --selftest` builds and runs the self-test without launching.
- `NOTARY_PROFILE=<profile> ./release.sh` builds a universal (Apple silicon and Intel) app, signs it with your "Developer ID Application" certificate, and produces a notarized DMG in `build/`. Create the profile once with `xcrun notarytool store-credentials <profile>`.

## Coming next (if there's interest)

See your Mac from your iPhone or iPad while you are out: scan a code once, no setup.

Interested? Leave a thumbs-up on the pinned [GitHub Discussion](https://github.com/priore/ReviveScreen/discussions).

## License

[MIT](LICENSE)

## Support Development

If this project has been useful to you, consider a small donation. Every contribution helps fund new features and keep the project active.

Scan the code below with your wallet, or copy the address. Alternatively you can donate via [PayPal](https://paypal.me/prioregroup).

|Donate with BTC (Bitcoin)|
|:------------:|
|![BTC QR code](docs/priore_btc_segwit_safepay.jpg)|
|`BTC Address (SegWit) : bc1q6mxjea7xfjprl70k80jt8gyqxjvp5j6pa9yzxs`|

This address can only accept BTC (Bitcoin). To avoid losing assets, do NOT send other currencies to this address.
