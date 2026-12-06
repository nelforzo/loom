# Remote phone/browser access (archived)

Status: **removed from the app** (2026-12-06) after a brief practical trial.
The implementation notes below are kept for future reference. Nothing in the
current app starts a server or serves a web UI.

## Why it was removed

It worked end-to-end (connect, live PCM, room/favorite sync), but it was not
practical enough for daily use compared with the menu-bar app. It also added a
second user interface, a local HTTP surface, browser autoplay/background-audio
edge cases, and extra build/link dependencies. The Mac app is lean again.

## What existed

- `app/RemoteServer.swift` — token-protected HTTP server, static files, status
  and control JSON, chunked PCM streaming.
- `app/RemoteWindow.swift` — URL, LAN fallback, QR code and Start/Stop.
- `app/web/` — `index.html`, `style.css`, `app.js` (control, PCM playback,
  LED waveform).
- A PCM tap in `app/ysfcore.cpp` and `Session` methods to feed it.
- A `Remote` menu item, remote token in `Settings`, and `Network`/`CoreImage`
  linkage in the Makefile.

The code lived in commits `8a049b8` … `74d4f41`. Those commits remain in git
history if the feature is ever revisited.

## How it was used

1. Open **Remote** from the StringsX menu.
2. The server starts on port **8765** and the window shows:
   - a `.local` URL,
   - the LAN IP fallback,
   - a QR code for the `.local` URL.
3. Open/scan that URL on a phone on the same LAN and press **Connect**
   (Connect started the audio stream as well).
4. Choose a reflector/room; switching while connected changes the stream
   automatically. The button is **Connect** when disconnected and
   **Disconnect** while connected. The status shows a green `● receiving` /
   dim `○ idle` like the menu-bar app, and a red→green LED-style waveform
   moves with the audio.

   If the Mac is already connected when the page opens, the waveform shows a
   **Tap to start listening** overlay. Tapping it starts phone audio; pressing
   Connect from a disconnected state starts audio automatically, so the
   overlay is not needed after a normal connect/disconnect toggle.

Selecting a favorite on the Mac updates the phone's reflector and room
selectors automatically.

While Remote is active, local playback on the Mac is muted. Stop Remote from
its window to restore the previous local mute state.

The URL contains a random token. Requests without it get `403`.

For access outside the LAN, put the Mac and phone on the same **Tailscale**
network and open the Tailscale IP URL. Do not port-forward the Mac.

## Architecture (as implemented)

```
StringsX.app
  YSF UDP → AMBE+2 decode → PCM
        │
        ├─ local HTTP server (RemoteServer, port 8765)
        │    static UI from Contents/Resources/remote
        │    chunked 8 kHz s16 PCM on /stream
        │    JSON status/control
        └─ RemoteWindow (URL + QR + Start/Stop)
```

Verified end-to-end: the app connected to US-ECR, the API reported the live
source, and `/stream` delivered 8 kHz PCM at ~16 KB/s.

The server binds all interfaces, but every sensitive request is token-gated.
The web UI is served from the same origin, so there is no CORS or mixed-content
setup and no TLS certificate to manage.

## HTTP API

| Request | Purpose |
|---|---|
| `GET /` | static web UI |
| `GET /stream?token=…` | live PCM stream (chunked) |
| `GET /api/status?token=…` | connection/state snapshot |
| `GET /api/reflectors?token=…` | YSF reflector list |
| `GET /api/rooms?host=…&token=…` | room list for a reflector |
| `POST /api/command?token=…` | control command (JSON body) |

Commands:

```json
{"cmd":"connect","host":"166.70.154.78","port":42225,"room":9}
{"cmd":"connect","host":"…","port":42225,"room":"default"}
{"cmd":"disconnect"}
{"cmd":"room","room":9}
{"cmd":"room","room":"default"}
{"cmd":"mute","value":true}
{"cmd":"volume","value":12}
```

PCM is signed 16-bit little-endian, mono, 8 kHz, in chunked-transfer chunks.
The browser resamples to the device rate and applies its own volume.

## Web UI

Files in `app/web/` are copied into `StringsX.app/Contents/Resources/remote/`:

| File | Purpose |
|---|---|
| `index.html` | mobile page |
| `style.css` | dark mobile layout |
| `app.js` | status, reflector/room selection, control, PCM fetch/playback, LED visualizer |

Playback uses a `ScriptProcessorNode`, not `AudioWorklet`, because the page is
served over plain HTTP on a LAN hostname/IP; AudioWorklet requires a secure
context. The script processor resamples 8 kHz to the context rate and keeps a
small queue.

## Security notes

- The token is generated once and stored in local preferences.
- Static files are readable without the token; the APIs and stream are not.
- Plain HTTP is intentional for LAN/Tailscale use. Do not expose port 8765
  directly to the public internet.
- The Mac must be awake and reachable.

## Known limitations

- Browsers may pause audio when the phone screen locks or the tab is
  backgrounded. Native iOS remains the reliable option for background listening.
- `ScriptProcessorNode` is deprecated, though widely supported.
- The audio path uses streaming `fetch`; if a particular Safari version
  buffers it, the next step is a WebSocket variant of `/stream`.
- The web UI currently exposes reflector/room selection, a single
  Connect/Disconnect toggle and local mute; favorites and Data & Log are not
  controlled from the phone, but Mac-side changes are reflected. Volume uses
  the phone's own controls.
- The phone stream reconnects automatically if the HTTP stream drops; it also
  resumes the audio context when the page becomes visible again.
- One fixed port (8765); no certificate or authentication beyond the token.
- Tailscale is documented but not automated.
