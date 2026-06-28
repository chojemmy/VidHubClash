# VidHub Clash

VidHub Clash is a small macOS utility that redirects selected media-app traffic through a local Clash-compatible HTTP proxy without enabling TUN mode.

It was built for cases where an app connects directly to a media server IP and ignores the system proxy. The app adds temporary `lo0` aliases for the resolved media domains, listens locally on the media port, and relays the TCP stream to the real target through Clash with HTTP `CONNECT`.

## Features

- No Clash TUN mode required
- Configurable capture domains, target host, target port, local relay port, and Clash proxy port
- Works with Clash Verge Rev and other Clash-compatible clients exposing an HTTP proxy
- Live traffic counters and download-speed waveform
- Automatically removes local aliases when the app quits

## Default Configuration

The default settings are tuned for an Emby/VidHub example:

- Capture domains: `okemby.org`, `link01.okemby.org`
- Target: `link01.okemby.org:8443`
- Local relay port: `8443`
- Clash HTTP proxy: `127.0.0.1:7890`
- Clash API socket: `/tmp/verge/verge-mihomo.sock`

Open **Settings** in the app to change these values for your own media server and proxy client.

## How It Works

1. The helper script resolves the configured capture domains.
2. It adds each resolved IPv4 address as a temporary alias on `lo0`.
3. The app listens on the configured local relay port.
4. New media-app connections to those aliased IPs are accepted by the app.
5. The app opens an HTTP `CONNECT` tunnel through Clash to the configured target host and port.
6. Traffic is relayed bidirectionally and shown in the app UI.

This is a focused workaround for apps that ignore normal proxy settings. It is not a general VPN, firewall, or full transparent proxy.

## Requirements

- macOS 13 or newer
- Apple Silicon Mac for the included local build command; Intel users can build with the proper Swift target locally
- A Clash-compatible client running an HTTP proxy, usually `127.0.0.1:7890`
- Administrator permission when starting/stopping the app, because macOS requires it for `ifconfig lo0 alias`

## Build

```bash
./build.sh
```

The built app will be written to:

```text
build/VidHubClash.app
```

## Usage

1. Start your Clash-compatible client.
2. Make sure the HTTP proxy is enabled, for example `127.0.0.1:7890`.
3. Build and open `build/VidHubClash.app`.
4. Enter your macOS administrator password when prompted.
5. Open **Settings** and adjust:
   - Capture domains: domains your media app resolves and connects to
   - Target host/port: the real upstream server to connect through Clash
   - Local relay port: usually the same as the media server HTTPS port
   - Clash proxy host/port: your local HTTP proxy
6. Restart playback in the media app so it creates fresh TCP connections.

## Notes and Limitations

- Existing TCP connections are not moved. Restart playback after starting the app.
- The app currently handles TCP streams and HTTP `CONNECT`; it does not proxy UDP.
- It captures by resolved IPv4 aliasing on `lo0`, so it is best suited to stable domain-based media endpoints.
- If the media service changes IPs often, restart the app or save settings again to refresh aliases.
- Quit the app normally so it can remove aliases. If needed, run:

```bash
sudo ./Scripts/vidhub-clash-pf.sh --domain example.com --port 8443 uninstall
```

## Security

The helper script uses administrator privileges only to add/remove temporary `lo0` aliases and clean an old legacy PF anchor if present. Review `Scripts/vidhub-clash-pf.sh` before running if you are unsure.

## License

MIT

