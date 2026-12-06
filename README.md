# stringsx

Personal, non-commercial research and a receive-only macOS client for
amateur-radio digital voice. Two tracks, in order:

| Track | Status |
|---|---|
| **WIRES-X** (Yaesu) feasibility and client internals | **closed / archived** — documented, no account registered, no further findings to be published |
| **YSF** (System Fusion) receive-only macOS client | **active** — working menu-bar app |

Everything here is private research for personal use. No accounts are
registered, no credentials are stored, and nothing is distributed.

---

## 1. Documents

| File | What it is |
|---|---|
| `README.md` | this overview, protocol cheat-sheet and build/test guide |
| `PROJECT.md` | the original WIRES-X project definition (kept for context) |
| `RESEARCH.md` | phase 1 WIRES-X feasibility report — **public snapshot, closed** |
| `RESEARCH-PHASE2.md` | WIRES-X client internals: config obfuscation, endpoints, wire framing, why the track stopped |
| `YSF.md` | the YSF track: validation, protocol, app, rooms, decisions |
| `DATA-ROOMS.md` | text-message and picture rooms: dashboard JSON, `DT=1` data frames, the read-only view |
| `PEANUT.md` | Peanut network research: UDP/PCM protocol, access code, plan for native receive support |
| `SUBTITLES.md` | archived notes: how the removed live-subtitle feature was implemented |
| `WEB.md` | local phone/browser remote: server, QR/token, HTTP API, limits |
| `third_party/ysf/README.md` | provenance of the vendored YSF helpers |

Read `RESEARCH-PHASE2.md` §5 for the WIRES-X wire format, `YSF.md` §8–13 for
the YSF one, and this file for the condensed summary.

---

## 2. What the app does today

`StringsX.app` — a menu-bar receiver (`make run`):

- Connect to a YSF reflector by host/port, or pick one from a searchable
  directory (public Pi-Star/DVRef host file, cached locally).
- Plays the room's voice through CoreAudio (8 kHz AMBE+2 → device).
- **Set Reflector** (choose from the directory or enter an address) and
  **Set Room**: each reflector's rooms by DG-ID (pa7lim style), remembered per
  reflector; default room unless one was chosen before. **Enter DG-ID…** sets
  the Yaesu DG-ID directly, so a room list is not required (a DG-ID missing
  from the published list asks for confirmation), and **Default room (no
  DG-ID)** returns to the reflector's default. The active reflector is shown
  read-only at the top of the menu.
- **Favorites**: rooms, not just reflectors. Star the current room from the
  main **Favorites** menu; favorites sort first and are marked in Set Room.
  That menu also lists saved reflector+room pairs for one-click connect
  and opens the Reflectors window's **Favorites** tab for management/removal.
  There, unfavoriting shows an empty star and keeps the row until the window
  closes, so a mistaken deletion can be undone. The reflector's **default
  room** can be starred even before a DG-ID is known or when no room list is
  available.
- Calm activity cue: the status icon pulses by reverse-video inversion while
  datagrams arrive, and the menu shows a fixed-width receiving/idle line;
  datagram/frame totals are in the icon tooltip.
- **Data & Log**: read-only view of a YSF/Pa7lim reflector's data rooms — the
  text-message tail and the picture gallery published by the dashboard. It
  polls `/api/messages.json` and scrapes `/pictures.php`; nothing is sent and
  no session is needed. A third **Last Heard (all)** tab is a local, persistent
  log of each transmission heard on any reflector (callsign, reflector, time;
  `lastheard.json`). See `DATA-ROOMS.md`.
- **Remote**: starts a token-protected local HTTP server (port 8765) and
  serves a phone web UI from the Mac, with a QR code. The phone can listen to
  the decoded PCM (with a red→green LED-style waveform) and control
  reflector/room selection through a single Connect/Disconnect toggle (with a
  "tap to start listening" overlay if the page opens while the Mac is already
  connected). Mac-side room/favorite changes are reflected on the phone.
  While Remote is active the Mac's local playback is muted. Nothing is
  published
  publicly; use the LAN or Tailscale. See `WEB.md`.
- **Volume** 1×–32× with a soft-knee limiter (the decoder is calibrated to the
  AMBE-3000R and is quiet on desktop speakers), **Mute**, status, source
  callsign and DG-ID.
- Receive-only by construction: the only packets sent are the 14-byte `YSFP`
  connect/keepalive and, when a room is chosen, one `YSFD` header frame.

No dock icon (`LSUIElement`); the bundle icon comes from `stringsx_glass.png`.

---

## 3. Protocol cheat-sheet

### 3.1 WIRES-X (closed track)

Fetched over plain HTTP from three hard-coded Yaesu IPs; the blobs are
obfuscated, not encrypted, and the keys ship in `WIRES_X.EXE`:

- `UpdateInfoX_New.bin`: lines of `^<hex>` = `hexdecode(payload) XOR KEY1`
  (key restarts per record) → `key=value` (ILS servers, relay URLs);
  `~<chars>` records have no consumer in the client and are undecoded.
- `CSC.bin`: one nibble per character; high nibble is an integrity copy of the
  key, low nibble is data; two nibbles per byte. Content is a Shift_JIS place
  database (countries, regions, Japanese cities), *not* server topology.
- Relay discovery is unauthenticated plaintext HTTP: `GET
  http://<relay>:10080/relay/get` → server time, then
  `IPv4 / IPv6 / port / last-seen / metric`; ports 8300/8310/8320. No TLS.
- UDP/TCP ports: 46100/46110/46112/46114/46120/46122/46130/46132/46160/49710,
  local web 46190 (table at `.data 0x7C3910`).
- Wire framing: `[u16 BE length][payload]`; payload starts with a `u16 BE`
  message type (`0x0001`/`0x0011` = record list + `RAW` container, `"RR"` =
  TLV identity prefix with fields A0 identity / B7 session id / BE connection,
  `0x4350` = "PC" command). `RAW` = `"RAW"`, `u16 BE total frames length`,
  `u8 count`, then `[u16 BE len][text frame]`.
- **Blocked by identity**: node operation needs PDN/HRI hardware; the FT-70D
  cannot provide it, and registering would expose personal data for no gain.
  See `RESEARCH-PHASE2.md` §7.

### 3.2 YSF (active track)

Network, per datagram (UDP):

```
YSFP  connect/keepalive: "YSFP" + callsign left-justified, space padded to 10  (14 B)
YSFD  voice/data:        "YSFD"
                         +4   src callsign   (10)
                         +14  second callsign slot (10)
                         +24  destination    (10)
                         +34  counter: (n & 0x7f) << 1
                         +35  120-byte payload
```

Payload (V/D mode 2, which is what the reflectors send):

```
0..4    sync D4 71 C9 63 4D
5..29   FICH: Viterbi(2,1,5) + Golay(24,12) + CCITT-16
30..119 five 144-bit sections:
          0..39    40-bit DCH prefix (callsign in frames 0 and 1)
          40..143  104-bit VCH: 26/4 de-interleave, 13-byte whitening,
                   12 + 12 + 3 + 22 bits -> 49 AMBE+2 parameter bits
```

- AMBE+2 at 2450 bps, 8 kHz, 160 samples (20 ms) per frame, five per datagram.
- FICH DT values: `0x00` VD mode 1, `0x01` data, `0x02` VD mode 2, `0x03` VW.
  The client decodes **0 and 2**; `0x01` (messages/pictures) is not handled.
- **DG-ID is the low 7 bits of FICH byte 3** — the same byte the reference
  implementation calls `SQ`. Rooms are DG-ID keyed (`/api/rooms.json`).
- Room membership is server state on pa7lim reflectors; sending one `YSFD`
  header frame with the wanted DG-ID moves the session (verified on JapanLink).
- The counter is 7-bit: jitter ordering must be modulo 128.
- Software decoding applies **no permutation** before mbelib (confirmed in the
  reference `process_2450`).

---

## 4. Repository layout

```
app/                 the macOS app
  engine.{h,cpp}       shared engine: AMBE decode, jitter, ring, CoreAudio
  ysfcore.{h,cpp}      C API + worker thread used by the app and the CLI
  main.swift           AppKit menu bar, menu, room/volume pickers
  Data.swift           Data & Log window (messages, pictures, last heard)
  Session.swift        NetworkTarget/RoomRef, Session protocol, YsfSession
  Settings.swift       local preferences (callsign, gain, access code, target)
  Peanut.swift         Peanut master/room directory (no session yet)
  Favorites.swift      saved reflector+room pairs (favorites.json)
  RemoteServer.swift   local HTTP/PCM server for the phone UI
  RemoteWindow.swift   URL, QR code and Start/Stop
  Directory.swift      YSF reflector directory, room lists, "heard" markers
  bridge.h, Info.plist
app/web/             static phone UI (HTML/CSS/JS) served by the app
tools/
  ysf_rx.cpp           CLI: gen / rx / selftest / loopback / connect / play
  ysf_dn.{h,cpp}       YSF V/D payload layer (FICH, VCH, DCH)
  wiresx_codec.py      WIRES-X blob decoders + topology snapshot
  *_selftest.sh        reproducible tests (see §6)
third_party/ysf/       vendored convolution, Golay, CRC, FICH (GPL-2.0+)
stringsx_glass.png     icon artwork (Makefile builds AppIcon.icns)
artifacts/             ignored: vendor builds, captures, snapshots
```

---

## 5. Build and run

```sh
make                 # builds StringsX.app (fetches/builds mbevocoder)
make run             # opens the app
make cli             # builds ./ysf_rx
```

Requirements: macOS with Command Line Tools, CMake, `git`. SwiftUI macros are
**not** available without Xcode, which is why the app is AppKit.

CLI examples:

```sh
YSF_CALLSIGN=JA1ABC ./ysf_rx play --host 133.125.58.227          # live audio
YSF_CALLSIGN=JA1ABC ./ysf_rx play --host 153.127.50.48 --room 9  # DG-ID room
./ysf_rx rx capture.ysfd out.wav                                 # decode a file
./ysf_rx gen in.wav out.ysfd                                     # build a test stream
```

---

## 6. Validation and tests

| Script | Checks |
|---|---|
| `tools/ysf_selftest.sh` | speech → AMBE+2/IMBE → decode, envelope correlation |
| `tools/ysf_dn_selftest.sh` | FICH and 5×49 AMBE bits round-trip, 0 bit errors |
| `tools/ysf_rx_selftest.sh` | clean / reordered+duplicate / loss, correlation |
| `tools/ysf_capture_selftest.sh` | live capture path against a loopback reflector |

Last measured: envelope correlation **0.9448** (clean and reordered+duplicate,
identical), AMBE round-trip 0 errors, real capture from URF098 decoded as
`source: JF1KQI`, RMS 207/peak 1629 before gain, speech confirmed by ear
(Japanese male voice).

`tools/wiresx_codec.py snapshot` records the public WIRES-X topology for
diffing (no account, no writes).

---

## 7. Privacy and security rules

- The callsign is **never** in the repository, the binary or the docs. The CLI
  reads `YSF_CALLSIGN` from the environment; the app keeps it in `UserDefaults`.
  Both refuse to connect without one.
- Nothing is transmitted except the `YSFP` keepalive and, when a room is
  chosen, one `YSFD` header frame. No voice is ever sent.
- Reflector traffic is public by nature; treat it as such.
- WIRES-X research used only the documents the official client itself fetches;
  no node was joined and no account exists.

---

## 8. Licensing

- App and tools: this project, local use only.
- `mbevocoder` (AMBE+2/IMBE codec): **GPL-3.0-or-later**, built from source into
  `artifacts/vendor`. Linking it means any *distributed* build must be GPL.
- `third_party/ysf` helpers: **GPL-2.0-or-later**, vendored verbatim from a
  local DroidStar checkout; the DG-ID accessor was added from
  `g4klx/YSFClients` (same licence) and is marked in the source.
- AMBE+2 patent position still applies to distribution, not to private use.

---

## 9. Known limitations / where to pick up

1. **Data rooms** (`MESSAGES`, `PICTURES`, `JAPAN-DATA`) are not supported:
   they use `DT=1` frames. Read-only integration is easy — the reflector
   publishes `/api/messages.json`, `/api/logging.json` and `/pictures.php`.
   Sending text is designed in `DATA-ROOMS.md` §7 but needs a real `DT=1`
   capture first; no public client implements the sender.
2. **VW (IMBE, DT=3)** decoding is not wired in, although mbevocoder supports
   it (`MBE_LAYOUT_YSF_VW`).
3. **VD mode 1** (`DT=0`) decodes, but its DCH is untested; mode 2 is what the
   network actually uses.
4. **Room list source** is the Pi-Star mirror of DVRef; it lists some networks
   by IP, and the app maps the known pa7lim ones to their dashboard hostnames
   (`Directory.swift`, `dashboardHosts`). New networks may need an entry.
5. **No AGC**: volume is a fixed gain plus a limiter, so station levels vary.
6. Network behaviour is documented from static analysis and a handful of live
   sessions; nothing is covered by an automated integration test.
7. **Peanut** servers (`peanut.xreflector-jp.org`, etc.) are not supported
   natively yet. They are YSF/Fusion-linked but speak a different UDP/PCM
   protocol; feasibility and plan are in `PEANUT.md`.
