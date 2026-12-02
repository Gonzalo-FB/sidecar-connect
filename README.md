# Sidecar Connect

Menu-bar app (macOS 13+) that connects your Mac to your iPad via Sidecar using the private
`SidecarCore` framework (`SidecarDisplayManager`), modelled on [SidecarLauncher](https://github.com/Ocasio-J/SidecarLauncher) (MIT).

## Use
- Click the iPad icon in the menu bar → **Connect**. Pick **Extend** / **Mirror** in the segmented control (switches live when connected).
- **Show in Dock** (on by default): the app also gets a Dock icon; clicking it opens the panel in a window.
  Useful when the menu-bar icon is hidden behind the notch. Untick it in the panel to go menu-bar-only;
  opening the app again from Applications/Spotlight always brings the panel back.
- Hotkeys: **⌃⌥⌘I** connect/disconnect/cancel · **⌃⌥⌘E** connect extended · **⌃⌥⌘M** connect mirrored.
- Menu bar shows: idle icon · `Connecting…` · `Retrying (Bluetooth is off)` · `USB`/`Wi-Fi` when connected · `Failed` (open the menu for the reason).

## Connection logic
1. Find the iPad by name; names are normalised (the real device reports `Alex’s iPad🚧` – curly apostrophe + emoji).
2. Apple iPad on USB (IOKit) → USB first (forced wired, `SidecarDisplayConfig.transport = 2`), else wireless (default connect).
3. On `The device timed out.` (`SidecarErrorDomain -201`): check Bluetooth, Wi-Fi, Handoff on the Mac, report which is off, wait 2s / 4s and retry (3 tries).
   If a radio/Handoff is off, wireless retries are skipped. Then fall back to the other transport.
4. Mirror = connect, then `CGConfigureDisplayMirrorOfDisplay` (SidecarCore has no mirror flag).

## Build / test
    ./build.sh             # runs self-tests, builds universal "build/Sidecar Connect.app", ad-hoc signs
    cp -R "build/Sidecar Connect.app" /Applications/

Installed copy: `/Applications/Sidecar Connect.app`, registered as a login item (`--enable-login-item` / `--disable-login-item`, or the checkbox in the menu).

## Troubleshooting
- If every attempt fails with -201 while Bluetooth, Wi-Fi and Handoff are on, the app says
  "The iPad's Sidecar service isn't responding. Restart the iPad." Diagnosed 2026-12-02: the Mac's link to the iPad came up
  and every Sidecar setup message was delivered, but the iPad never answered; restarting the iPad fixed it.
- `SidecarConnect --diagnose [--device NAME]` checks the Mac (VPN, firewall, Internet Sharing, network extensions),
  streams the unified log during one connect per transport, and reports per attempt how many Sidecar messages
  reached the iPad and how many it answered.

Headless testing: `"Sidecar Connect.app/Contents/MacOS/SidecarConnect" --status | --diagnose | --connect [extend|mirror] [--device NAME] | --disconnect`

Private API: may break with any macOS update.
