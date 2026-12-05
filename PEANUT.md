# Peanut support: research note

Status: **research only, not implemented** (2026-12-05). Read-only HTTP probes
were made; no Peanut login was attempted and no access code was used.

Scope: what it would take for StringsX to natively receive Peanut rooms such as
`peanut.xreflector-jp.org` (the Fusion hub behind the JapanLink ecosystem).

Primary source: the **OpenGroundnut** client and its
[`Peanut_Protocol_Overview.md`](https://github.com/hiperiondev/opengroundnut/blob/main/Peanut_Protocol_Overview.md)
(Python, GPL-like "other" licence, upstream on GitLab). Peanut has no official
protocol document; this is a reverse-engineered but interoperating reference.

---

## 1. Summary

- **Feasible, and easier than the YSF data path.** Peanut voice is **raw
  16-bit PCM, 8 kHz mono** in 350-byte UDP datagrams — no AMBE, no Opus, no
  codec patent or GPL linking for this path.
- Transport is UDP port **6667** to a *master server*; metadata is plain
  HTTP/JSON (`masters.json`, `rooms4.json`, `whois.json`, `active.json`).
- A login is required even to receive: `LOGIN` carries the callsign and the
  **Peanut access code**.
- The access code is **deterministic**: CRC-16/CCITT-FALSE of `"FELINE"` +
  upper-case callsign. It is a weak identifier sent in clear text, not a real
  secret. See §7 for the policy implication.
- Rooms are joined by sending a `PONG` with the room name; there is no HTTP
  join. Room names are at most 8 characters on the wire.
- The server does any cross-mode linking (D-STAR/XLX, MFR, etc.) itself;
  a Peanut client just sees PCM.
- Recommended scope: **receive-only Peanut**, reusing the existing PCM ring
  buffer/CoreAudio output, in a parallel core to `ysfcore`.

## 2. What Peanut is

Peanut is an internet push-to-talk network for licensed amateurs. A station
logs in to a **master server**, enters a **room**, and receives the room's
audio; the server acts as a reflector. Some rooms are linked server-side to
D-STAR/XLX, System Fusion, DMR, M17, etc. That linking is invisible to the
protocol — which is why a Peanut room such as `XLX630P` can carry D-STAR-origin
audio alongside `C4FM` rooms.

The public server directory (`https://www.pa7lim.nl/masters.json`) currently
lists:

| name | master | port |
|---|---|---|
| Global | `peanut.pa7lim.nl` | 6667 |
| Japan | `peanut.xreflector-jp.org` | 6667 |
| Test | `peanut-usa.pa7lim.nl` | 6667 |

## 3. Live observations (Japan server)

`peanut.xreflector-jp.org` resolves to `194.233.84.116` (the same IP as
JapanLink's dashboard, different vhost/service).

- `/api/rooms4.json` and `/api/rooms2.json` both return **57 rooms**.
- Room fields: `room`, `country`, `type`, `description`; `rooms2` adds
  `ustrust`/`jptrust`.
- `type` is `"local"` for Peanut-native rooms; XLX modules use `"DSTAR"`.
- Examples: `J1-TOKYO`…`J9-FUKUI`, `CQCQCQ-J`, `ECHOECHO`, `IMAGEQSO`,
  `M17LIM-J`, and dozens of `XLX###?` D-STAR modules.
- `/api/whois.json`: connected stations (`Call`, `room`, `device`), e.g.
  `WINDOWS`, `ANDROID`, `TRANSCODER`.
- `/api/active.json`: current transmissions (`Call`, `room`, `message`,
  `startPTT2`).
- `/api/general.json`: `{"appVersion":"2.0.17","radio_version":"All in software"}`.
- `/api/rooms.json` returns `["UPGRADE","UPGRADE"]` (old vhost behaviour); use
  `rooms4.json` / `rooms2.json`.

## 4. Architecture

```
HTTP GET  www.pa7lim.nl/masters.json            server directory
HTTP GET  <master>/api/rooms4.json              rooms
HTTP GET  <master>/api/whois.json               stations
HTTP GET  <master>/api/active.json              current transmissions
UDP       <master>:6667                          control + raw PCM voice
```

The two channels share only the master hostname; HTTP is unauthenticated and
the UDP login is the only authentication.

## 5. Wire protocol (essential parts)

All text fields are fixed-width, **right-aligned ASCII**, cut to width. A
message is one datagram; there is no framing or per-packet ack.

### 5.1 Control messages

| Prefix | Len | Direction | Purpose |
|---|---|---:|---|
| `LOGIN` | 21 | client → server | `LOGIN` + field(8) callsign + field(8) access code |
| `ACK` | ≥3 | server → client | accepted; client replies `INFO` |
| `INFO` | 37 | client → server | callsign(8) + device(20) + version(5) |
| `PING` | ≥4 | server → client | keepalive; client replies `PONG` |
| `PONG` | 20 | client → server | callsign(8) + room(8); also **joins the room** |
| `PMSG` | 32 | client → server | room(8) + 20-char message shown in active.json |
| `DPCM` | 350 | both | voice/end frame (see §5.2) |
| `REFU` | ≥5 | server → client | refused; byte 4 = reason (1/2 bad code, 3 upgrade) |
| `LOGOUT` | 6 | client → server | leave |

Handshake:

```
LOGIN ─► ◄─ ACK ─► INFO ─► PONG(room)
          ◄─ PING ─► PONG(room)        (repeat)
```

- `LOGIN` is repeated every 2 s, up to 5 times, until `ACK` or `PING`.
- `PONG` sent right after link-up and on every room change.
- Protocol version to report: **`0.11`**; device name: `WINDOWS` (the
  reference client reports this on every OS so it is listed like a desktop).
- Server silence for 15 s ⇒ reconnect after 10 s with a new socket/LOGIN.
- On `REFU`, stop; do not retry.

### 5.2 Voice frame `DPCM` (350 bytes)

| Off | Size | Content |
|---:|---:|---|
| 0 | 4 | `DPCM` |
| 4 | 8 | sender callsign (right-aligned ASCII) |
| 12 | 8 | room |
| 20 | 2 | reserved `00 00` |
| 22 | 3 | DMR ID, **big-endian**, 0 = none |
| 25 | 2 | sequence, **little-endian** |
| 27 | 1 | RSSI/status (reference sends 1) |
| 28 | 1 | frame type: `0x01` audio, `0x10` end |
| 29 | 1 | session number (1–253 per over) |
| 30 | 320 | 160 × signed 16-bit **little-endian PCM**, 8 kHz mono |

- Audio frame: type `1`, 320 PCM bytes, 20 ms, every 20 ms.
- End frame: type `16`, 320 zero bytes. End frames of transmissions never heard
  are ignored.
- Receiving state is held for 600 ms after the last audio frame.
- Track transmissions by **(callsign, session)**; a change means a new over.

### 5.3 Playout

Reference behaviour: at most 25 frames (500 ms) buffered; drop the oldest;
after a ≥100 ms pause wait for 3 frames (60 ms) before restarting. The existing
`eng::Ring` + `eng::AudioOut` already provides 3 s of slack and silence on
underrun, so a smaller pre-roll (2–3 frames) is enough.

## 6. Mapping onto StringsX

The current engine (`app/engine.cpp`, `app/ysfcore.cpp`) is YSF-specific at the
network/payload layer but its **Ring and CoreAudio output already take 8 kHz
s16 PCM** — exactly Peanut's format. So Peanut can reuse the audio path without
mbevocoder.

Groundwork now in the app:

- `app/Session.swift` defines `NetworkKind`, `NetworkTarget`, `RoomID`,
  `RoomRef` and the `Session` protocol; `YsfSession` wraps the existing C core.
  `AppDelegate` now drives sessions through this seam.
- `app/Settings.swift` owns local preferences, including the Peanut access code.
- `app/Peanut.swift` implements the separate `PeanutDirectory`
  (`masters.json` → `rooms4.json`/`rooms2.json`, as named `RoomRef`s).

What follows is the remaining work: the UDP core and the selection UI.

### 6.1 New Peanut core

Add `app/peanutcore.{h,cpp}` mirroring `ysfcore.cpp` and exposing a C API:

```c
PeanutCore* peanut_create(const char* callsign, const char* accessCode);
int  peanut_start(PeanutCore*, const char* master, int port);  // 6667
void peanut_stop(PeanutCore*);
void peanut_set_room(PeanutCore*, const char* room);           // sends PONG
void peanut_set_muted(PeanutCore*, int);
void peanut_set_gain(PeanutCore*, float);
/* status, source callsign, packets, session/room, last error */
```

Worker loop:

1. `connect()` a UDP socket to the master address and port.
2. Send `LOGIN`, repeat every 2 s (max 5) until `ACK`/`PING`.
3. On `ACK`: send `INFO`. On link-up: send `PONG` with the chosen room.
4. On `PING`: update the watchdog and send `PONG`.
5. On `DPCM`: validate length ≥30, frame type, and 320-byte audio; parse the
   callsign; copy PCM (already LE on macOS) into the ring; update source,
   frames, and last-heard.
6. On `REFU`: set a status/error and stop; no retry.
7. Watchdog: no `PING`/`ACK` for 15 s ⇒ close, wait 10 s, reconnect.
8. On stop: send an end frame if transmitting (not needed for receive-only)
   and `LOGOUT`, then close.

Deliberately **omit** transmit in the first version: no microphone capture, no
`PMSG`, no DPCM sender. That keeps StringsX receive-only and avoids the
strongest ethical concerns.

### 6.2 Directory and room UI

- Fetch `masters.json` and show the three servers (Global/Japan/Test) in a new
  "Peanut Servers" entry alongside "Reflectors…".
- Fetch `rooms4.json` (fallback: `rooms2.json`, then `rooms.json`) and show
  rooms; `type == "local"` = Peanut-native, anything else = network/XLX.
- Selecting a room calls `peanut_set_room()` (a `PONG`), not HTTP.
- Reuse `whois.json`/`active.json` for a live "who is talking" line if wanted.

### 6.3 Preferences and session model

The app currently stores a callsign only. Peanut additionally needs an access
code. Add a "Peanut access code" preference (or compute it, see §7), stored
locally, never logged. The connection target becomes a tagged value:
`YSF(host:port)` or `Peanut(master, room)`.

### 6.4 Data & Log / Last Heard

- Peanut `DPCM` carries the talker's callsign, so the existing Last Heard log
  can be extended with a `Peanut` reflector key (`master:6667`) and the room.
- `active.json` gives a 20-char `message` per current transmission; show it in
  the activity line if useful.
- There is no persistent text board or picture gallery like JapanLink's
  `/api/messages.json` / `/pictures.php`; those remain YSF-only. Peanut rooms
  linked to XLX are audio-only from this side.
- **Scope decision:** keep Data & Log as the YSF/dashboard view. Surface Peanut
  activity in the menu/status (source + room) and, if useful later, a
  Peanut-specific activity view backed by `active.json` — do not force Peanut
  into the data-room model.

## 7. The access code (important policy point)

The reference client derives the code locally:

```
access code = decimal( CRC-16/CCITT-FALSE( "FELINE" + upper(callsign) ) )
             poly 0x1021, init 0xFFFF
```

Consequences:

- It is **not a real secret** and is sent in clear text in `LOGIN`; anyone who
  knows a callsign can compute it.
- The network asks stations to register at `www.pa7lim.nl/peanut` (the code is
  displayed/tied to the callsign), but a client *could* compute it without
  registering. Doing that silently would misrepresent the operator and may
  violate the network's expectations.
- StringsX's current rule is "no accounts registered". Native Peanut support
  therefore needs an explicit decision by the operator: register normally and
  enter the code, or at minimum only use it for a brief, consented test.
- Store any entered code owner-only; never commit it; treat captured traffic
  as sensitive (strip callsigns and codes before sharing).

## 8. Testing strategy

1. **HTTP only** (safe now): validate `masters.json`, `rooms4.json`,
   `whois.json`, `active.json` shapes (already done for Japan).
2. **Offline audio**: capture a few `DPCM` datagrams (with callsigns removed),
   feed the parser, and verify 8 kHz PCM playback and jitter handling.
3. **Handshake**: against a lab/private Peanut server, or with the operator's
   own registered callsign and explicit consent, verify
   `LOGIN → ACK → INFO → PONG → PING/PONG`, `REFU` on a wrong code, and the
   15 s watchdog.
4. **Room change**: confirm `PONG` moves the session by watching `whois.json`.
5. **Robustness**: short/oversized datagrams, unknown prefixes, duplicate and
   reordered frames, missing end frame, session changes mid-stream.

## 9. Effort and risk

| Part | Effort | Risk |
|---|---|---|
| Peanut UDP core + handshake + watchdog | medium | low — fully documented by reference |
| PCM playback via existing ring | small | low |
| Server/room directory UI | small–medium | low |
| Access-code preference + policy decision | small | **policy**, not technical |
| Cross-mode rooms | none | handled server-side |
| Long-term compatibility | — | servers may change; reference is unofficial |

Compared with the YSF `DT=1` sender (which is blocked on an unknown capture),
Peanut receive is **well specified and self-contained**.

## 10. Recommendation

Implement **receive-only Peanut** as a second network type:

- [done] `NetworkTarget`/`RoomRef`/`Session` seam, `Settings` with access code,
  and a separate `PeanutDirectory`;
- add `app/peanutcore.{h,cpp}`, reusing `eng::Ring`/`eng::AudioOut`;
- add a Peanut server/room picker fed by `masters.json` + `rooms4.json`;
- extend Last Heard with the Peanut server/room;
- do not implement `DPCM` transmit, `PMSG`, VOX or a room scanner in the first
  version.

This gives native access to the Japan Peanut hub (including its server-side
D-STAR/XLX-linked rooms) while keeping StringsX receive-only. The only decision
that is not purely technical is how to handle the Peanut access code and
registration.

## 11. Reproducible probes (read-only)

```sh
curl -s https://www.pa7lim.nl/masters.json
curl -s https://peanut.xreflector-jp.org/api/rooms4.json
curl -s https://peanut.xreflector-jp.org/api/rooms2.json
curl -s https://peanut.xreflector-jp.org/api/whois.json
curl -s https://peanut.xreflector-jp.org/api/active.json
curl -s https://peanut.xreflector-jp.org/api/general.json
```

No login, no UDP, no access code. Do not send `LOGIN` to a public server
without the operator's callsign, registration and consent.

## 12. References

- OpenGroundnut protocol overview (the source of §4–§6):
  `github.com/hiperiondev/opengroundnut/Peanut_Protocol_Overview.md`
- OpenGroundnut source (Python, macOS-capable): `src/network.py`,
  `src/bootstrap.py`, `src/core.py`, `src/audio.py`, `src/utils.py`.
- Peanut project: `www.pa7lim.nl/peanut`.
