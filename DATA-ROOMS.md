# Data rooms: text messages and pictures (research note)

Status: **read-only dashboard view implemented** (`app/Data.swift`,
"Data & Log" menu), verified against live public dashboards
(2026-12-05). No transmissions were made and no callsign was used. This note
extends §9 of `README.md` and §12–13 of `YSF.md`.

Scope: what the "data" rooms on Pa7lim-style YSF reflectors actually carry, how
far a receive-only macOS client can integrate them, and what would be needed to
go beyond read-only.

---

## 1. Summary

- JapanLink, Europelink and Worldlink are Pa7lim-style reflectors. JapanLink
  and Europelink expose **dedicated data rooms** (text and photo exchange);
  Worldlink currently does not.
- **Text messages** and **picture-transfer logs** are published as plain JSON
  by the reflector's own dashboard (`/api/messages.json`,
  `/api/logging.json`). They can be consumed today with a normal HTTPS GET —
  no YSF session, no credentials, no transmit.
- The over-the-air carrier for both is the YSF **data frame** (`FICH DT=1`).
  This client, like DroidStar, deliberately skips `DT=1`; no public receive
  client decodes the data-stream payload. Sending is not implemented anywhere
  public and would require reverse engineering plus the operator's callsign.
- Pictures on the dashboard are ordinary **160×120 baseline JPEG**, roughly
  2.5 KB each, named `<HH-MM-SS>-<DD-MM-YYYY>-<CALL>.jpg`.
- There is **no HTTP way to post a message**. The dashboard only reads
  `/api/messages.json`; sending requires a `DT=1` transmission. The text-only
  sender design (and its one hard dependency, a real capture) is in §7.

Recommended integration for StringsX: **read-only dashboard integration** —
list data rooms, poll messages, and show the picture gallery. Keep the radio
path receive-only and do not implement the `DT=1` sender.

---

## 2. Room inventory (live `GET /api/rooms.json`)

| Reflector | DG-ID | Room | Description |
|---|---:|---|---|
| JapanLink | 96 | `PICTURES` | Picture upload via radio |
| JapanLink | 97 | `JAPAN-DATA` | Text and Photo Exchange |
| JapanLink | 98 | `MESSAGES` | Room to send Fusion messages |
| Europelink | 94 | `MESSAGES` | Send messages to each other |
| Europelink | 97 | `DATA-ROOM` | Data Room For WiresX |
| Worldlink | — | — | no data room advertised |

JapanLink also has 17 voice rooms (DG-ID 1–19, 88–89, 5), so the data rooms are
separate channels rather than features of every room. Room records are:

```json
{"room":"JAPAN-DATA","country":"jp",
 "description":"Text and Photo Exchange","dgid":"97"}
```

## 3. Text messages — `GET /api/messages.json`

Plain JSON array, newest last. Fields observed on all three networks:

```json
[{"call":"EA4IGH","datetime":"Oct 31, 2026, 10:47:28 AM",
  "destination":"ALL","message":"FELIZ HALLOWEEN. 73"}]
```

- `call` — sender callsign (as decoded by the reflector).
- `destination` — `"ALL"` in every record seen; a directed message would
  presumably carry the target callsign here.
- `message` — free text. Very short: the on-air text frame is small. Empty
  strings and the literal reflector error `"CRC error in message"` appear in
  the log, i.e. the dashboard records failed receptions as messages too.
- `datetime` is the reflector's local formatted string, not ISO-8601; parse it
  leniently or display as-is.
- History is shallow (JapanLink: 1 record; Europelink: 8 records). The endpoint
  is a live tail, not an archive.

Reproduce:

```sh
curl -s https://europelink.pa7lim.nl/api/messages.json
```

## 4. Pictures — `/pictures.php` + `GET /api/logging.json`

`/pictures.php` is an HTML gallery. Images are static files:

```
/pictures/images/01-47-43-24-04-2021-JF2LHC.jpg
                     ^time  ^date    ^callsign
```

Observed image: JFIF, baseline, **160×120**, 3 components, ~2.4 KB. That is the
classic Yaesu C4FM picture size, so the radio sends a small JPEG, not a camera
original.

The gallery itself is only the last few successful uploads. The transfer
process is visible in `/api/logging.json`, which is the reflector's picture
decoder log (same JSON shape as messages):

```json
{"call":"JF2LHC","datetime":"2021/04/24 1:47:47",
 "destination":"ALL","message":"Received data stream with sequence 11 "}
```

Recorded states on JapanLink (61 records) string together a state machine:

```
Detected Start picture stream without GPS
Received data stream with sequence 01 .. 14
Received end of data stream with sequence 14
Picture is saved. Picture received succesfully.
```

and the failure paths:

```
ERROR: Received data stream with INCORRECT sequence NN
Received data stream with INCORRECT sequenceNN
CRC ERROR due NN transmission
Picture is NOT saved due transmission errors
Can not write file to disk :-(
```

So a picture is a **multi-frame data stream**: start marker (sometimes with
GPS), numbered chunks, end marker, CRC check, then reassembly and save. A
complete transfer took tens of seconds on air (sequence 01→14 over ~7 minutes
in one 2021 capture). This is strictly best-effort; the log makes failed
transfers as visible as successful ones.

Worldlink's `/api/logging.json` is a decoder log too (70 records, mostly
`CRC ERROR due bad transmission`); Europelink returns 404 for `logging.json`
but does serve `messages.json`.

## 5. On-air layer — why `DT=1` matters

From `README.md` §3.2 and `third_party/ysf`:

| FICH `DT` | Meaning | Client |
|---|---|---|
| 0 | V/D mode 1 (AMBE+2) | decodes (DCH untested) |
| 1 | **data** (messages / pictures) | **skipped** |
| 2 | V/D mode 2 (AMBE+2) | decodes (live traffic) |
| 3 | VW (IMBE) | not wired in |

`YSF.md` §13 already uses an `FI=0, DT=2, FT=6` header frame to announce a room.
A data transmission is a separate stream of `DT=1` frames; the 120-byte payload
then carries the numbered data-stream chunks rather than AMBE voice. None of
the available public decoders implement that payload:

- DroidStar `ysf.cpp` handles `DT=3` and everything except `DT=1`
  (`else if(m_modeinfo.type != 1) decode_dn(...)`).
- `tools/ysf_dn.cpp` and `app/engine.cpp` only accept modes 0 and 2.
- The WIRES-X phase-2 client never got far enough to see Fusion data frames.

Therefore the exact chunk header/length/CRC layout inside `DT=1` remains
**undocumented here**. The dashboard logs prove the stream semantics but not
its byte layout.

## 6. Integration options for StringsX

### Option A — read-only dashboard integration (implemented)

The app now has a **Data & Log** window (`app/Data.swift`):

1. `GET /api/rooms.json` — already implemented in `app/Directory.swift`
   (`loadRooms`); mark rooms whose name/description match
   `MESSAGES|DATA|PICTURE`.
2. `GET /api/messages.json` every N seconds while the data room is selected;
   show call, time, destination, text. Tolerate `""` and CRC-error records.
3. `GET /pictures.php`, scrape `src="/pictures/images/..."`, or fetch
   `logging.json` and build links from the saved-picture records. Prefer the
   gallery URLs; they are canonical and need no filename guessing.
4. Cache per host, like the room list. No YSF session required.

Pros: works today, no transmit, no callsign, no legal change. Cons: only
whatever the dashboard chooses to publish; no live on-air decode; the endpoints
are reflector-software-specific (Pa7lim dashboards). The window reports
"No data feed published" for reflectors that do not expose them.

Scope decision: **Data & Log stays YSF/Pa7lim-dashboard-specific.** Peanut has
a different metadata surface (`active.json` / `whois.json`, no persistent board
or picture gallery) and will not be forced into this model; see `PEANUT.md`
§6.4.

### Option B — receive `DT=1` from the reflector (hard)

Join the data room (existing DG-ID announce), record `YSFD` datagrams with
`DT=1`, and reverse the chunk framing from a real capture. The logging state
machine gives testable invariants: start/end markers, sequence numbers,
CRC, optional GPS. Undertake only with the operator's consent and a deliberate
capture session; there is no reference implementation to check against.

### Option C — transmit text/pictures (not implemented)

Requires the undocumented `DT=1` sender, a callsign, and the data rooms'
acceptable-use expectations. It is a network transmission and conflicts with
the project's receive-only rule; do not implement without explicit discussion.
The text-only path is scoped in §7.

## 7. Sending text messages — design notes (not implemented)

Question: what would it take to post a message to a board such as JapanLink?

### There is no HTTP send path

JapanLink's dashboard is read-only for messages. Its script
(`assets/js/david.js`) only performs `GET /api/messages.json` and renders the
result; no POST/compose endpoint is referenced. `/api/changeroom.php` is room
control, not messaging. Messages on the board are decoded by the reflector
from **YSF `DT=1` data frames** received over the air. A third-party sender
therefore has to transmit, not call an API.

### What is already in place

- `app/ysfcore.cpp` builds and sends a 155-byte `YSFD` datagram for the room
  announce: header, callsign slots, `ALL` destination, sequence
  `(n & 0x7f) << 1`, and `YsfCore::txSeq`.
- `third_party/ysf/YSFFICH` has `setDT`, `setFI`, `setFN`, `setFT`, `setDGId`.
- `tools/ysf_dn.cpp` encodes/decodes the payload, but only `DT=0/2`.
- The room picker already joins a room by DG-ID (needed before sending).

### Changes that would be required (text only)

1. **`DT=1` payload encoder.** Add `tools/ysf_data.{h,cpp}` alongside
   `ysf_dn`: build a FICH with `DT=1`, the room's DG-ID, the `FI/FN/FT`
   sequence (header → communications → terminator), the text-addressed
   destination slot (`ALL` or a callsign), and the message stream in the
   120-byte payload. This is the blocker: the byte layout is undocumented
   (see §5), unlike the AMBE voice path.
2. **Transmit plumbing.** Extend `YsfCore` with a mutex-protected outbound
   queue and `ysf_send_text(core, destination, text)` in `ysfcore.h`. Drain it
   in `workerMain` between `select()` iterations; pace multi-frame messages
   and keep using `txSeq`. Receive continues unchanged. Rate-limit hard and
   keep it strictly opt-in.
3. **UI.** A compose sheet (text + destination, default `ALL`), a confirmation
   that this transmits under the operator's callsign, and enablement only when
   connected and the current room is a data/message room. The existing
   `/api/messages.json` poll is the natural read-back.
4. **Tests.** An internal round-trip proves only self-consistency. The real
   oracle is the reflector: send a known text to `MESSAGES`/`ALL` and confirm
   it appears in `/api/messages.json` with the operator's callsign. Best of
   all is a consented capture of a real radio text to compare byte-for-byte.

### Still unknown (must be captured, not guessed)

- Payload field offsets, start/end markers, sequence and CRC scheme.
- Whether a text is one frame or a short numbered stream, and the exact
  `FI/FN/FT` sequence around it.
- Text length limit and charset: ASCII only, or Shift-JIS/UTF-8 for Japanese?
- Whether WIRES-X-originated messages are framed differently from Fusion ones.

**First step, before any code:** capture one known text message from a radio
(FT-5D, FT-70D, or a cooperative operator) with consent, and document the
`DT=1` layout as was done for the voice path. Without that, an encoder is a
guess.

### Operational notes

- This is a real network transmission identified by the operator's callsign.
  Use the designated data/message room, do not automate or spam, and check
  the reflector's acceptable-use expectations first.
- Keep it text-only; pictures add a much larger reassembly/CRC surface for no
  extra design clarity.

## 8. Open questions / next experiments

1. Confirm whether the reflector forwards `DT=1` frames to a connected client
   in JapanLink `JAPAN-DATA` (needs a consented capture with the operator's
   callsign on room DG-ID 97).
2. Determine the `DT=1` payload framing: start/end marker bytes, sequence field,
   chunk length, CRC polynomial, and how GPS vs no-GPS starts differ.
3. Check whether `messages.json` ever carries a non-`ALL` destination (directed
   messages) on a busier network.
4. Confirm whether Europelink has a picture gallery equivalent to
   `/pictures.php` (no `logging.json` there).
5. Decide UI: reuse the existing room picker and add a Data tab, or a separate
   window; keep it behind the same "no transmit" guarantees.
6. Capture a real `DT=1` text message and document its layout, charset and
   length limit (see §7). This is the gate for any sender.
7. Does the reflector accept a text from a third-party client at all, or does
   it validate the Yaesu framing/identity beyond the callsign?

## 9. Reproducible probes (read-only)

```sh
H=japanlink.xreflector-jp.org
curl -s "https://$H/api/rooms.json"
curl -s "https://$H/api/messages.json"
curl -s "https://$H/api/logging.json"
curl -s "https://$H/pictures.php" | grep -o '/pictures/images/[^"]*'
curl -sI "https://$H/pictures/images/01-47-43-24-04-2021-JF2LHC.jpg"
```

No credentials, no session, no writes. The same endpoints exist on
`worldlink.pa7lim.nl` and `europelink.pa7lim.nl` (Europelink lacks
`logging.json`).

---

### Bottom line

Text and pictures live in dedicated DG-ID rooms and are **already observable
without touching the radio path**. A dashboard-backed read-only view is a small,
safe addition to StringsX. Decoding or sending the `DT=1` data stream is a
separate, materially harder project and remains unverified. Sending text is
feasible in principle (the TX primitives already exist), but its correctness
depends entirely on a real capture of the `DT=1` text layout (§7).
