# TailScreen

A native macOS VNC client for reaching your own machines over [Tailscale](https://tailscale.com), built specifically for Linux desktops running [wayvnc](https://github.com/any1/wayvnc) (e.g. [Omarchy](https://omarchy.org) / Hyprland).

## Why

Apple's built-in Screen Sharing works fine Mac-to-Mac, but against wayvnc it falls apart: clipboard sync is unreliable, modifier keys don't map the way a Linux desktop expects, and it refuses servers that don't offer the auth it wants. TailScreen is a small AppKit app that speaks RFB directly and handles the wayvnc case properly:

- **Real RFB auth**, including the RSA-AES security types (`RA2` / `RA2_256`) wayvnc uses, plus classic VNC password auth and Apple DH for Mac servers
- **ZRLE / CopyRect / Raw** framebuffer encodings
- **Clipboard sync** both ways, with optional auto-sync and a visible synced state
- **Key mapping modes** for Linux desktops: Command acts as Super (so `Cmd+Enter` opens your terminal, `Cmd+W` closes windows), with hybrid and native-Mac modes. `Cmd+H` still hides the app like a proper Mac app, even mid-session
- **Tailscale peer browser**: lists machines on your tailnet from `tailscale status`, probes VNC reachability, one click to connect
- **Credentials in the macOS Keychain**, per host

## Requirements

- macOS 14+
- Tailscale installed and signed in (for the peer browser; direct host entry also works)
- A VNC server on the target machine: wayvnc on Linux, or Screen Sharing on a Mac
- To build: Swift toolchain (Xcode or Command Line Tools). No third-party dependencies.

## Build & install

```sh
git clone https://github.com/randallcreasey/tailscreen.git
cd tailscreen
./build_app.sh
```

This builds a release binary with SwiftPM, assembles `TailScreen.app` (generating the icon), ad-hoc code-signs it, and installs it to `/Applications`. To build without installing:

```sh
swift build -c release
```

Run the tests with `swift test`.

## Usage

1. Launch TailScreen. It lists your tailnet peers and marks which ones answer on the VNC port.
2. Pick a machine (or enter a host manually), choose a key-mapping mode, and connect.
3. Enter the VNC username/password when prompted; optionally save them to the Keychain.

### wayvnc server side

On the Linux machine, run wayvnc bound to your tailnet address with auth enabled, e.g. in `~/.config/wayvnc/config`:

```ini
address=100.x.y.z
port=5900
enable_auth=true
username=your-username
password=your-password
```

Then start it with `wayvnc` (or a systemd user service). Binding to the Tailscale IP keeps the VNC port off your LAN and the public internet entirely.

## Troubleshooting

### "Could not parse output from `tailscale status --json`"

The peer browser runs the Tailscale CLI and parses its JSON. If Terminal prints valid JSON for `tailscale status --json` but TailScreen still shows this error, the app-bundle binary is not returning usable output when launched from a GUI app on that machine. Install the CLI wrapper the same way Tailscale does on machines where it works:

```sh
sudo mkdir -p /usr/local/bin
printf '#!/bin/sh\n/Applications/Tailscale.app/Contents/MacOS/Tailscale "$@"\n' | sudo tee /usr/local/bin/tailscale > /dev/null
sudo chmod +x /usr/local/bin/tailscale
```

Then quit and reopen TailScreen. (TailScreen also retries the command through `/bin/sh` automatically, so newer builds should recover on their own; the wrapper is the belt-and-braces fix.)

## Security notes

- **Tailnet-only by design.** TailScreen assumes the network path is your tailnet. Don't expose a VNC port to the public internet; bind wayvnc to the Tailscale address as above.
- Passwords are stored only in the macOS Keychain, never in plain files or UserDefaults.
- The app is ad-hoc signed when built locally; it is not notarized. Building from source yourself is the intended distribution path.

## Status

Personal project, built for one person's fleet and shared as-is. It works against wayvnc (Omarchy/Hyprland) and macOS Screen Sharing; other VNC servers are untested. Issues and PRs welcome, but expect a hobby-project pace.

## License

MIT. See [LICENSE](LICENSE).

Note: `swift test` needs full Xcode (XCTest is not in Command Line Tools); `swift build` works with either.
