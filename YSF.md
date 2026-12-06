# YSF receive-only client — notes (private)

**Status:** private, local-only. Follows the decision in
[`RESEARCH-PHASE2.md`](RESEARCH-PHASE2.md) §7: the WIRES-X protocol track is
closed, no account is being registered, and the next useful work is a
receive-only client for the open YSF network.

**Date:** 2026-12-04

---

## 1. What was validated (offline, no radio, no network, no account)

The first thing to prove was that the voice path works on this machine before
writing any client code. Done with `tools/ysf_selftest.sh`:

| Path | Codec | Frames | Envelope correlation |
|---|---|---:|---:|
| YSF DN | AMBE+2 2450 (`MBE_LAYOUT_DMR`) | 294 | **0.9574** at 60 ms |
| YSF VW | IMBE 7200 (`MBE_LAYOUT_YSF_VW`) | 294 | **0.9692** at 60 ms |

Method: synthesise speech with macOS `say` (no real voice is recorded),
resample to 8 kHz mono 16-bit, encode to frames, decode back, then correlate
the per-20 ms frame energy envelopes of input and output.

Envelope correlation is the right metric here. These are **parametric**
vocoders: the waveform's phase is regenerated, so sample-level correlation
stays low (≈0.3–0.4) and SNR is negative even when the decode is correct. What
must match is timing and energy, and it does, to ~96 % at a constant 60 ms
codec delay.

To listen:

```sh
tools/ysf_selftest.sh --play
```

## 2. Toolchain

- **mbevocoder** (`srcejon/mbevocoder`), C++17 static library with a C API,
  GPL-3.0-or-later. AMBE+2 (DMR/P25P2/YSF DN/NXDN/dPMR) and IMBE (P25P1/YSF VW)
  encode and decode, verified upstream against DVSI's AMBE-3000R and published
  test vectors. Builds cleanly with CMake on arm64 macOS; no dependencies.
- Cloned into `artifacts/vendor/mbevocoder` (git-ignored). The self-test
  clones and builds it on demand.
- `tools/mbe-cli` (from the same project) is the offline harness: WAV ⇄ frame
  files, with explicit `--rate` and `--layout`.

**Licence note:** GPL-3.0 means any *distributed* app linking this library must
be GPL-3.0 as well. For this personal, non-distributed project that is fine; it
does rule out a closed-source release later. The AMBE+2 patent caveat from
phase 1 still applies to distribution, not to private use.

## 3. YSF network layer (from a local reference implementation)

Reference read locally: `~/Developer/DroidStar` (`ysf.cpp`, GPL-3.0), which
implements the same client protocol against YSF reflectors and FCS.

- **Outbound connect/keepalive**: a 14-byte UDP datagram
  `"YSFP"` + callsign left-justified and space-padded to 10 characters.
  FCS uses `"PING"` + callsign(10) + reflector name + 7 NULs instead.
- **Inbound**: 155-byte datagrams beginning `"YSFD"`:
  - `+4` 10-byte source callsign
  - `+14` 10-byte field (a second callsign slot; DroidStar ignores it)
  - `+24` 10-byte destination ("ALL       " for a group call)
  - `+35` 120-byte payload (voice/data)
- 6-byte `"ONLINE"` datagrams are connection-status messages.

So the receive-only client's whole network surface is: send a small callsign
datagram every N seconds, parse 155-byte voice datagrams, buffer them, decode,
play. No HTTP, no accounts, no credentials.

## 4. The callsign question

`YSFP` necessarily contains a callsign string. It is not validated by any
registry — the reflector just uses it to label and route traffic — but it is
the only identity element in the protocol.

Options considered:

1. The operator's own callsign. In amateur radio a callsign is public by
   design, but it still ties this experiment to a person and to a station.
2. A placeholder such as `N0CALL`. Widely used for monitoring, but some
   reflectors reject or blacklist it, and it can look like an unattributed
   transmitter.
3. No callsign at all — not possible; the connect datagram carries it.

**Decision (provisional):** the client takes the callsign from local
configuration, refuses to start a connection without one, and never hardcodes a
value. No borrowed or invented identities. Which value to use is left to the
operator and is deliberately not decided by this document.

## 5. Planned architecture (macOS, receive-only)

1. **Transport** — `Network.framework` UDP socket, `YSFP` keepalive timer,
   `YSFD` parse, sequence-aware **jitter buffer** keyed on the frame counter in
   the YSF header.
2. **Codec** — `mbevocoder` AMBE+2 for DN, IMBE for VW; 20 ms frames,
   8 kHz mono, decoded to 16-bit PCM.
3. **Audio** — CoreAudio (`AVAudioEngine` with a source node, or an
   `AudioQueue` output) fed from the jitter buffer on a 20 ms cadence;
   resample to the device rate; underrun → silence, not stutter.
4. **UI** — menu-bar app: status, source callsign / destination from the
   `YSFD` header, mute, level, and a log pane. No transmit path at all.
5. **Directory** — YSF reflector lists are community-published; pick a source
   later, cache it, allow manual host/port entry.

Keep transport, jitter buffer and audio separate from the codec, so the
WIRES-X findings can be reused if a node identity ever becomes available.

## 6. Headless receiver (transport, jitter, decode, WAV)

`tools/ysf_rx.cpp` implements the receive path without any network or identity:

- `gen in.wav out.ysfd` — encodes 8 kHz PCM to AMBE-3000R channel bytes, packs
  155-byte `YSFD` datagrams (source at `+4`, destination at `+24`, sequence
  byte at `+34`, 120-byte payload at `+35`) and writes them to a file.
- `rx in.ysfd out.wav [--delay N] [--shuffle] [--drop]` — validates the magic
  and length, feeds an 8-bit-sequence jitter buffer with a fixed look-ahead,
  decodes each block and writes a WAV. Reordered, duplicated and late datagrams
  are corrected; a gap produces exactly one block of silence.
- `selftest in.wav` — runs clean, reordered+duplicated, and one-datagram-lost
  scenarios and reports frame counts and envelope correlation.

`tools/ysf_rx_selftest.sh` builds everything and reproduces the run.

Measured on a 5.4 s speech sample (54 datagrams, 270 frames), with the real
DN payload as the default:

| Scenario | FICH good | Decoded | Silence | Envelope corr. |
|---|---:|---:|---:|---:|
| clean | 54 | 270 | 0 | 0.9448 |
| reordered + duplicate | 54 | 270 | 0 | 0.9448 |
| one datagram lost | 53 | 265 | 5 | (timeline shifts 100 ms) |

`--payload synthetic` keeps the earlier 5 x 24-byte layout for comparison.

The reordered run producing exactly the clean result is the point: the jitter
buffer restores order and drops the duplicate without touching the audio.

**Payload.** The default is now the real V/D mode 1 payload (FICH + 5 x 104-bit
interleaved, whitened VCH), so `gen` produces protocol-shaped datagrams and
`rx` parses them. `--payload synthetic` keeps the older 5 x 24-byte layout used
before the port, for comparison.

**Still not proven.** These are self-generated payloads: the packer and the
unpacker come from the same tables, so a shared mistake would cancel out. Only
a real capture closes that gap (and settles the DCH question in section 8).

## 7. Live capture path (receive only)

The same tool now has the two pieces needed to obtain ground truth, without
writing any protocol code:

- `connect --host H [--port 4200] [--record out.ysfd] [--count K]`
  sends the 14-byte `YSFP` + callsign datagram, repeats it every 5 s, and
  records every 155-byte `YSFD` datagram to a raw file. It is receive-only:
  nothing else is ever sent.
- `loopback in.ysfd [--port N]` — a fake reflector bound to 127.0.0.1 that
  waits for one packet and then streams the file at 10 datagrams per second,
  which is a YSF stream's real rate.

**Callsign handling.** `connect` reads `YSF_CALLSIGN` from the environment and
nothing else. No flag, no config file, no compiled-in default; if the variable
is missing it refuses to connect and says so. So the identity exists only in
the shell that starts the process, never in the repository, the binary or these
notes.

Validated with `tools/ysf_capture_selftest.sh` (all on loopback, no external
network):

```
connected 127.0.0.1:42100 as N0CALL (receive only)
recorded 32 voice datagrams (0 other)
loopback sent 32 datagrams
capture identical to source (32 datagrams)
--- refusing to connect without YSF_CALLSIGN:
refused, as intended
```

The capture is byte-identical to what the fake reflector sent, so the socket,
keepalive, framing filter and recorder are sound. What it does not prove is
protocol compatibility — for that the same command has to point at a real
reflector, which is an operator decision (which reflector, and therefore where
the callsign appears).

## 8. DN payload layer (validated on real traffic)

`third_party/ysf/` vendors, verbatim, the YSF helpers from the local DroidStar
checkout (GPL-2.0-or-later headers, compatible with the GPL-3.0 mbevocoder
dependency): `YSFConvolution` (K=5 rate-1/2 Viterbi), `Golay24128`, `CRCenc`
(CCITT-16) and `YSFFICH`.

`tools/ysf_dn.{h,cpp}` is the local glue for the 120-byte payload:

```
[0..4]   sync  D4 71 C9 63 4D
[5..29]  FICH  (Viterbi + Golay(24,12) + CRC)
[30..]   5 sections x 144 bits: 40-bit DCH prefix + 104-bit VCH
         VCH: 26/4 de-interleave, 13-byte whitening, 12+12+3+22 bits -> 49 AMBE bits
```

### First real capture (URF098, 2026-12-04)

`133.125.58.227:42000`, 20 datagrams:

```
decoded 100 frames (20 datagrams with good FICH), 0 silence frames, 2.00 s
source: JF1KQI
destination: **********
```

- FICH valid on every datagram, DCH decoded, `JF1KQI` recovered.
- Audio is real speech, not noise: RMS 207, peak 1629, zero-crossing 1122/s,
  and a normalised autocorrelation peak of 0.68 (up to 0.89) at pitch
  114-200 Hz across the voiced frames.

### What the capture settled

- The traffic was **V/D mode 2** (`dt = 2`), and mode 2 reads the DCH from the
  40-bit prefix of each section. That resolves the earlier "DCH overlaps the
  VCH" puzzle: it was a mode-1 reading. Mode 1's 9-byte DCH remains untested
  and the encoder still leaves it zeroed.
- The YSFD counter byte is `(n & 0x7f) << 1`, i.e. it steps by 2.
- The software decoder applies **no permutation** to the 49 bits before
  mbelib (checked in the reference `process_2450`), so the on-air order is the
  parameter order.

### Reinforced by the same runs

The reflectors that only acknowledge a bare `YSFP` (Worldlink, Europelink,
Fusion Japan, YSF172) route per room and need a room/DG-ID link; the XLX/URF
modules (URF098, XLX296) stream to any connected client. Room linking is not
implemented.

## 9. Live playback (CoreAudio)

`ysf_rx play --host H[:port] [--delay N]` connects, jitter-buffers, decodes and
plays live:

- CoreAudio `AudioQueue`, 8 kHz mono signed 16-bit, two 80 ms buffers; the
  queue's own converter handles the device rate.
- a 3-second ring buffer between the decoder and the audio callback; the
  callback fills with silence on underrun, so a gap is a quiet gap, not a
  stutter.
- **output gain**, default 12×, adjustable 1×–32× from the menu. The decoder's
  level is calibrated to the AMBE-3000R, which is quiet on desktop speakers; a
  soft-knee limiter (linear to 80 % FS, tanh above) keeps high gain from
  clipping. CLI: `play --gain X`.
- the jitter buffer is the same one the file path uses; Ctrl-C flushes pending
  frames, drains the queue and prints a summary.
- the sequence is **7 bits** (`(count & 0x7f) << 1` on the wire), so the jitter
  buffer measures distance modulo 128. An earlier version used a signed 8-bit
  difference, which misread the wrap: a stream whose counter crossed 127 was
  treated as "late" from then on and audio stopped until reconnect. Fixed and
  verified with 639 datagrams over 64 s (four wraps) and with a stream starting
  at counter 124.
- callsign still comes only from `YSF_CALLSIGN`.

Verified locally by replaying the real URF098 capture through the loopback
reflector: 20 datagrams, 90 frames played, no dropouts.

## 10. Menu-bar app

`StringsX.app` — built by `make` (or `make run` to launch):

- AppKit `NSStatusItem`; no dock icon (`LSUIElement`). The bundle icon is
  built from `stringsx_glass.png` into `AppIcon.icns` by `make`.
- Menu shows status, the active reflector (read-only name + address), the last
  source callsign from the DCH, and a fixed-width **receiving / idle** line;
  datagram/frame totals moved to the status-item tooltip. The open menu is
  updated in place, so the talker changes without reopening it.
- Menu entries: **Connect / Disconnect**, **Mute**, **Volume**, **Set
  Reflector** (Choose Reflector… / Enter Address…), **Set Room**, **Data &
  Log**, **Callsign**, **Peanut Access Code**, **Quit**. The connected reflector
  is shown read-only at the top and repeated inside Set Reflector for when idle.
- **Favorites** are room-level: the main **Favorites** menu toggles the current
  room in/out (☆/★), favorited rooms are starred and sorted first in Set Room,
  and both the Favorites menu and the Reflectors window's **Favorites** tab
  offer one-click connect/join and removal.
- The status icon pulses (reverse-video inversion) while datagrams arrive and
  is steady when idle; both connected variants use the same canvas width.
- **Data & Log** opens a three-tab window: Messages and Pictures (read-only
  dashboard feeds, `DATA-ROOMS.md`) and Last Heard (a global, persistent local
  log of transmissions/callsigns/rooms/times from every reflector).
- Callsign, host and port live in `UserDefaults` (local preferences, never in
  the repository); the callsign is still never hardcoded.
- The room list for the connected reflector is fetched as soon as the session
  starts (not lazily), retries if it comes back empty, and refreshes an open
  menu when it arrives.
- Pressing Connect in the directory for the reflector we are already on is a
  no-op, so the server does not see a second session while the first times out.
- Engine: `app/ysfcore.cpp` exposes a small C API (`app/ysfcore.h`) over the
  same socket → jitter buffer → AMBE+2 → CoreAudio path, on a worker thread.

Why AppKit and not SwiftUI: this machine has only the Command Line Tools
installed, whose toolchain ships `libSwiftMacros`/`libObservationMacros` but
not `libSwiftUIMacros`, so `@State`/`@Published`/`@StateObject` do not compile.
AppKit needs no macros.

Verified: the app launches and stays resident; its engine, driven directly
through the C API against the loopback reflector, reports
`status=listening source=JF1KQI packets=17 frames=85`.

### One engine, two front ends

The receive machinery lives in `app/engine.{h,cpp}`: AMBE+2 `Decoder`
(parameter state, 5 frames per payload), sequence `Jitter`, audio `Ring`,
CoreAudio `AudioOut`, and the socket helpers. `app/ysfcore.cpp` is a thin
C API over it for the app; `tools/ysf_rx.cpp` uses the same pieces for
`rx` and drives the same core for `play`. `make cli` builds the CLI
(`./ysf_rx`), `make` the app.

The app wraps the C core in `app/Session.swift`: `NetworkTarget` (YSF or
Peanut) and `RoomRef` (DG-ID or named room) are the app-facing model, and
`Session`/`YsfSession` are the transport seam. `Settings.swift` owns local
preferences, and `Peanut.swift` holds the separate Peanut directory. This is
groundwork for a parallel Peanut session (`PEANUT.md`); YSF behaviour is
unchanged.

## 11. Reflector directory in the app

**Reflectors…** (⌘R in the menu) opens a searchable list:

- Source is the public Pi-Star mirror of the DVRef YSF host file
  (`https://www.pistar.uk/downloads/YSF_Hosts.txt`), fetched over HTTPS,
  cached in `~/Library/Application Support/StringsX/ysf-hosts.txt` and
  refreshed when older than a week. A handful of known Japanese reflectors is
  built in so the app is usable offline.
- Table columns: reflector name (designator), `host:port`, and **Heard**.
- Double-click or **Connect** sets the reflector and connects immediately.
- **Heard** is local knowledge, not the network's: when the app actually
  receives voice from a reflector it records `host:port` and a timestamp in
  `heard.json` (same directory), and the list sorts recently-heard first.
  Individual transmissions from every reflector are kept in `lastheard.json`
  and shown in the Data & Log window's **Last Heard (all)** tab, with callsign,
  reflector, time and (when subtitles are enabled) the recognized text. The
  Subtitle column shows the start of the text and a View button opens the full
  text for that entry. A new
  over is detected by a callsign change or a >2 s gap in payloads. Nothing is
  uploaded and no dashboard is scraped.

## 12. Rooms and DG-ID (research result)

Pa7lim-style networks (JapanLink, Worldlink, Europelink) are **multi-room**:
the reflector holds one room per DG-ID.

- `GET https://<host>/api/rooms.json` lists them publicly. JapanLink, for
  example, has 20 rooms: `2 WELCOME`, `9 JAPAN`, `10 JAPAN-JA0` … `1 PARROT`.
- The dashboard joins a room by calling
  `/api/changeroom.php?room=X&ipaddress=<session ip>&port=<session port>`,
  i.e. **room membership is server-side state keyed on the client's UDP
  session**, not something the YSF connect packet carries. That endpoint needs
  the reflector's own view of the session (the dashboard gets it from a
  sessions API), so a third-party receive-only client cannot use it.
- DG-ID itself is a field in the FICH: the low 7 bits of the fourth FICH byte
  (`getDGId`). Both the vendored `YSFFICH` and `ysf_dn` now carry it, the CLI
  prints `DG-ID: n`, and the app records it.

The remaining mechanism to test is whether the reflector assigns a session's
room from the DG-ID of the last frame that session sends. That would mean
sending **one** `YSFD` frame with the wanted DG-ID (this is a network
transmission carrying the operator's callsign, so it is opt-in, not a default).

What is implemented today: **room browsing** in the app — selecting a
reflector lists its rooms and DG-IDs (tooltip has descriptions), and opening
the directory preselects the reflector you are connected to. Joining is
deliberately not wired up.

Caveat found in practice: the public host file lists some networks by **IP**
(e.g. JapanLink at `194.233.84.116`), and that IP's vhost answers
`["UPGRADE","UPGRADE"]` instead of a room list — the rooms are served by the
hostname. The app therefore maps the known pa7lim networks to their dashboard
hosts (JapanLink, Worldlink, Europelink) when fetching rooms, and ignores
records without a DG-ID.

## 13. Room selection

The app's menu has a **Set Room** submenu (directly below Set Reflector) for the
connected reflector, listing each room as `DG-ID  name` with a checkmark on the
current one. Selecting a room sends **one** `YSFD` header frame (`FI=0`,
`DT=2`, `FN=0`, `FT=6`) carrying the wanted DG-ID; nothing else is transmitted.
This was verified on JapanLink: the announce moves the session.

The Yaesu term for the value is **DG-ID**; the reflector/dashboard calls the
resulting talk group a *room*. The submenu therefore also has **Enter DG-ID…**,
which works with or without a fetched room list, and **Default room (no
DG-ID)**, which clears the saved DG-ID and reconnects to the reflector's
default. With no DG-ID selected the session stays in that default room — that
is not the same as explicitly requesting DG-ID 0. A manually entered DG-ID is
not validated by the client; if the room list is available and lacks it, the
app asks before setting it. Favorites keep a room name when one is known and
otherwise fall back to `DG-ID n`; the default is stored as `Default room`.

- CLI: `ysf_rx play --host H --room 9`
- The DG-ID lives in the low 7 bits of the fourth FICH byte — the same byte the
  reference implementation calls `SQ`. Writing "SQ" after the DG-ID silently
  cleared it; that is fixed (the encoder now only writes DG-ID).
- `ysf_get_room()` reports the last announced value; the menu shows it.

Defaults: connecting uses the reflector's **default room** unless a room was
picked for that reflector before; the choice is remembered per `host:port` in
`UserDefaults` and re-announced on the next connect.

Verification is external and manual: after selecting a room, the reflector's
dashboard (`/api/whois.json`, or the site's "Room control") should list the
session under the new room. Nothing in the client assumes success.

## 14. Next concrete actions

1. Peanut receive support (`PEANUT.md`): a separate UDP/PCM core and a
   server/room picker; no codec work is needed for that path.
2. `DT=1` data decoding/sending (`DATA-ROOMS.md`); sending is gated on a real
   capture of a text frame.

