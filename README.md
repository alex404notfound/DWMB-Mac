# DWMB Client for macOS

Native macOS port of the Windows [DWMB Client](https://www.dontwallopmebro.com) 1.2.2.
It watches your VATSIM connection for text messages addressed to your callsign and
forwards them to the DWMB server, which DMs you on Discord.
If the VATSIM connection goes quiet — Wi-Fi drop, sim hang, or logoff — DWMB
DMs you that too, including when coverage was lost and when it came back. And if
the DWMB server itself is unreachable, wallops keep arriving through a Mac
notification and, optionally, a Discord webhook of your own.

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

## Backup delivery when the server is down

If the DWMB server cannot be reached, DWMB keeps delivering wallops through two
backup channels, and tells you once when the server goes down and once when it
is back:

- **Mac notification banners** — macOS asks for permission the first time you
  press Start.
- **A Discord webhook you own** — optional. Create a private server, then in any
  channel: Edit Channel → Integrations → Webhooks → New Webhook → Copy Webhook URL.

Put the URL in `~/Library/Application Support/DontWallopMeBro/backup.env`
(Help → Open Backup Config creates the file with a commented template):

```
DWMB_DISCORD_WEBHOOK_URL=https://discord.com/api/webhooks/...
DWMB_DISCORD_USER_ID=123456789012345678
```

The user ID is optional; with it, backup messages @mention you so your phone
pings (Discord Settings → Advanced → Developer Mode, then right-click yourself →
Copy User ID). Keep the file private (`chmod 600`): anyone with the URL can post
to that channel. Edits take effect on the next Start.

If the server is already down when you press Start, DWMB starts capturing anyway
in backup-only mode and registers automatically once the server is back. The
"Server:" and "Backup:" lines under the status boxes show what is happening. The
red "Forwarding: N failed" box counts only wallops that no channel could take.

Running from source (`swift run`) has no app bundle, so there are no banners;
set `DWMB_DISCORD_WEBHOOK_URL` / `DWMB_DISCORD_USER_ID` in the environment
instead, which overrides the file.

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
except for localhost). Backup overrides: `DWMB_DISCORD_WEBHOOK_URL`, `DWMB_DISCORD_USER_ID`.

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
