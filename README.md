# DWMB Client for macOS

Native macOS port of the Windows [DWMB Client](https://www.dontwallopmebro.com) 1.2.2.
It watches your VATSIM connection for text messages addressed to your callsign and
forwards them to the DWMB server, which DMs you on Discord.
If the VATSIM connection goes quiet — Wi-Fi drop, sim hang, or logoff — DWMB
DMs you that too, including when coverage was lost and when it came back.

Apple Silicon, macOS 14 or later.

## Install

1. Open `DWMB-Client-1.2.2-mac.dmg` and drag **DWMB Client** to Applications.
2. The app is ad-hoc signed, not notarized. On first launch, right-click it →
   **Open** → **Open**.
3. Enter your callsign and the registration code the Discord bot gave you, then click
   **Start**.

The first time you press **Start**, DWMB asks for capture access and installs a small
LaunchDaemon (`com.dontwallopmebro.ChmodBPF`) so your account can read `/dev/bpf*`.
This is the same approach Wireshark uses, it asks for an administrator password once,
and it is the only privileged thing the app ever does. Until it is granted, packet
capture cannot start — macOS restricts `/dev/bpf*` to root.

DWMB picks the network adapter your Mac routes through, so there is normally nothing
to choose. It only asks if it cannot work out which adapter that is. The window names
the adapter it selected; if messages never arrive, check that line first.

Log file: `~/Library/Application Support/DontWallopMeBro/log.txt` (Help → Open Log File).

## Uninstall

Delete the app, then remove the capture helper:

```sh
sudo launchctl bootout system /Library/LaunchDaemons/com.dontwallopmebro.ChmodBPF.plist
sudo rm /Library/LaunchDaemons/com.dontwallopmebro.ChmodBPF.plist
sudo rm -r "/Library/Application Support/DWMB"
sudo dseditgroup -o delete access_bpf
```

The group deletion is the only step that affects anything outside DWMB — skip it if
Wireshark or another capture tool is using `access_bpf`.

## Build from source

Requires macOS 14+ and the Xcode Command Line Tools. Xcode itself is not needed.

```sh
./scripts/test.sh          # unit tests
swift run DWMBApp          # run from source
./scripts/build-app.sh     # dist/DWMB Client.app + DMG
```

`./scripts/test.sh` rather than `swift test`: the Command Line Tools ship swift-testing
outside the default search paths, and plain `swift test` fails with
`no such module 'Testing'`.

Server overrides for development: `DWMB_SERVER_URL`, `DWMB_SERVER_URL_DEV` (https only,
except for localhost).

## Differences from the Windows client

Behaviour is otherwise matched deliberately, down to log strings and dialog text.

- **Capture access.** Windows checks for Npcap at startup; macOS has libpcap built in but
  restricts `/dev/bpf*` to root, so DWMB installs the ChmodBPF helper on first Start.
- **Adapter selection.** Windows lists every adapter holding one of the host's own IPs and
  asks you to choose. On macOS that rule matches every AirDrop, Handoff and VPN tunnel
  interface — eleven decoys on a typical laptop — so DWMB requires a routable address and
  then follows the default route.
- **Inputs stay locked while registered.** Windows leaves the registration code editable if
  registration succeeded but capture did not, which lets you deregister with the wrong code
  and strand the registration server-side.
