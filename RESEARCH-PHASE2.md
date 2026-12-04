# WIRES-X client internals — phase 2 research (private)

**Status:** private, local-only notes. Not published. The public snapshot in
[`RESEARCH.md`](RESEARCH.md) is closed and will not be updated.

**Date:** 2026-12-04
**Artifact set:** WIRES-X PC Software 2.010 (`wx2010en.zip`,
SHA-256 `b07acf93…de78c`), plus the live update/config blobs it fetches.

All work below is static analysis plus read-only fetches of the same plain
HTTP documents the official client itself requests at startup. No account, no
node, no radio, no credential use, no writes to any Yaesu service.

**Probing policy for this project.** Any request to a Yaesu address uses the
same URL, headers and rate the official client uses: one `GET` of a document it
fetches at startup, no port scanning, no credential attempts, no repeated
polling, no spoofing of another user's identity. The goal is to stay
indistinguishable from a normal client's startup traffic. Where a question can
be answered from the binary instead, the binary is used and the network is left
alone.

---

## 1. The configuration blobs are obfuscated, not encrypted

`WIRES_X.EXE` fetches, over plain HTTP, from three hard-coded addresses:

- `http://153.150.47.116/sv/UpdateInfoX_New.bin`
- `http://153.246.44.8/sv/UpdateInfoX_New.bin`
- `http://180.42.3.130/sv/UpdateInfoX_New.bin`

All three serve the same 1385-byte file (identical SHA-256
`59c08804…2b05e`, `Last-Modified` 2026-09-21). `CSC.bin` is fetched the same
way (134 702 bytes, SHA-256 `6872339e…d6ccf`).

Both formats were recovered from the binary:

### 1.1 `UpdateInfoX_New.bin` — text with `^`/`~` records

```
^3A20373A1A172504062444524366415A4250074F555B4768
~POUAIDUSKLJK
```

- `^<hex>` records decode as `plaintext = hexdecode(payload) XOR KEY1`, with
  **KEY1 restarting for every record**. The result is a plain `key=value` line.
  - decoder `0x00444750`, encoder `0x00444EE0`
  - `KEY1` (80 bytes) lives at `.rdata` `0x71AD50`:
    `sldeIrWrcVtorSrtpd1aaoiPaWscenndxtartetFSPrflPiuere0teSirepnCcdoLAtelLtoCSoeytAw`
  - the "hex" converter is hand-rolled: `0`–`9` map as usual, any byte above
    `'9'` maps to `(c & 7) + 9`, which accepts `A`–`F` (and silently accepts
    anything else above `'9'`, a bug rather than a feature).
- A second decoder at `0x004447D0` uses a 24-byte key at `0x71ADA4`
  (`r@gu<H|7Y>P*A!G2#.8oE-:z`). Its callers feed it `^` records too.
- `~<chars>` records: **no consumer was found** in `WIRES_X.EXE`. There is no
  comparison against `0x7E` anywhere in the update parser, and 17 lines of
  `~` data in a 1.4 KB file would be a lot of dead weight to keep by accident,
  so it is probably consumed by a server-side or planned tool. Undecoded.

The IV-less XOR with a key that ships in the executable means these blobs are
obfuscation only. Anyone can decode them; there is no signature check visible
in the fetch path.

### 1.2 `CSC.bin` — nibble encoding

`CSC.bin` is not server topology; it is the **location database** used for
profile/registration fields. Each character carries four data bits and four
"integrity" bits:

```
cipher_high_nibble == KEY1[i % 80] >> 4      # verified over all 134 702 chars
plain_nibble       == (c ^ KEY1[i % 80]) & 0x0F
```

Two nibbles per byte, high nibble first. Decoding yields 67 351 bytes made of
length-prefixed (`uint32` LE) Shift_JIS sections:

| # | bytes | content |
|---|---:|---|
| 0 | 1 883 | country names (`Albania`, …) |
| 1 | 24 409 | `Country,-,0,-` region placeholders |
| 2 | 41 047 | `Japan,<prefecture>,<city>,<市区町村>` in Shift_JIS |

Round-trip re-encoding reproduces the original byte-for-byte, so the format is
fully understood.

`tools/wiresx_codec.py` implements both formats (`update`, `csc`, `relay`
subcommands).

---

## 2. Live configuration recovered (2026-12-04)

Decoded `UpdateInfoX_New.bin`:

```
ILS_Manager=180.42.3.142
ILSMgr_IP1=180.42.3.142
ILSMgr_IP2=192.168.0.28
ILS_Server0=153.246.44.8
ILS_Server1=153.246.44.24
ILS_Server2=153.246.53.188
ILS_Server3=
ILS_Server4=
ILS_Server5=
RELAY_V4_1=http://153.246.44.8:10080
RELAY_V6_1=http://[2400:4050:2c83:9400:59e9:13c2:414a:b49f]:10080
RELAY_V4_2=http://153.246.53.188:10080
RELAY_V6_2=http://[2400:4053:3e45:2300:e803:c2b6:a701:3cb6]:10080
RELAY_V4_3=
RELAY_V6_3=
```

Notes:

- `ILS_Manager` is on the same /24 as an update host (`180.42.3.130`), while
  the active ILS servers are on `153.246.44.0/24` and `153.246.53.0/24`.
- `ILSMgr_IP2=192.168.0.28` is an RFC 1918 address shipped in a production
  file. It looks like a hand-maintained config with a stale test entry; the
  client presumably tries it and fails.
- Empty entries (`ILS_Server3…5`, `RELAY_*_3`) confirm the file is a slot table.
- Missing from the blob: the UDP command/voice topology. Those ports still come
  from the binary (`46100/46110/46112/46114/46120/46122/46130/46132/46160/
  49710`) plus the local web port `46190`.

---

## 3. Relay discovery is an unauthenticated plaintext HTTP API

`GET http://<relay>:10080/relay/get` returns:

```
HTTP/1.1 200 OK
Server: RELAY/1.00
Content-type: text/html

20261204111509
153.246.53.186 / 2400:4053:3e45:2300:8278:4d52:cb51:dccd / 8300 / 20261204111446 / 291
153.246.44.26 / 2400:4050:2c82:b400:60d0:b593:7e54:abb7 / 8310 / 20261204111502 / 291
...
```

- line 1: server time `YYYYMMDDHHMMSS`
- then one line per relay: `IPv4 / IPv6 / port / last-seen timestamp / <int>`
- ports observed: **8300, 8310, 8320** (new, not in the earlier port table)
- 23 entries live on 2026-12-04, spread over `153.246.44.7/10/23/26` and
  `153.246.53.177/180/183/186`, each with a matching global IPv6 address
- the trailing integer varies (279–294); most likely a load/quality or
  capacity value used for relay selection
- no authentication, no TLS, no client identity in the request

`/relay/post` is the counterpart and is almost certainly where a node
registers its own address/port; it was not exercised.

This is the "modern 2.x" path: the client learns a relay pool over HTTP and the
node never needs an inbound port of its own.

### 3.1 What the relay ports do (passive check)

TCP connect to `8300`, `8310` and `8320` on three different relays succeeds in
12–30 ms, and the server sends **nothing** until the client speaks: the relay
session is client-speaks-first, with no banner and no TLS handshake. So the
first bytes on the wire are produced by the client, which is why they have to
come from the binary rather than from the server.

### 3.2 Pool behaviour

A `snapshot` of both `RELAY_V4_*` endpoints at the same moment returns the same
23 `(IPv4, port, IPv6, metric)` tuples, but in a **different order**, each with
its own `server_time`. So the pool is shared and the ordering is per-endpoint
(probably load/capacity based). Port distribution at the time of capture:
8300 ×16, 8310 ×16, 8320 ×14.

`tools/wiresx_codec.py snapshot <out.json>` repeats this: it fetches the update
blob from all three hosts, verifies they are byte-identical, decodes the
`key=value` config, then queries every `RELAY_V4_*` `/relay/get` and writes a
normalised JSON snapshot. Useful for diffing the published topology over time.

Observed `Last-Modified` of the update blob: 2026-09-21, i.e. the topology
file is not rewritten often even though the relay pool churns every minute.

---

## 4. What this changes in the phase-1 picture

- The `UpdateInfoX_New.bin` decoding that phase 1 called the highest-value next
  step is done: live ILS, relay and manager endpoints are known, and the
  obfuscation is fully reversible.
- Relay traffic does not use the documented `461xx` UDP ports; the discovery
  layer is HTTP on `10080` and the relays themselves listen on `8300/8310/8320`.
  The `461xx` table remains valid for the legacy/room path but is not the whole
  story.
- `CSC.bin` is not server topology — it is a place-name database, which means
  the earlier assumption that it revealed "server/user-space" data was wrong.
- The identity model is unchanged and still the blocker: nothing here supplies
  a listener-only identity or an API.

---

## 5. Wire framing (recovered, static only)

No traffic was captured and nothing was written to any WIRES-X service. All of
this comes from the send and receive paths in `WIRES_X.EXE`. The two sides now
reconcile; the earlier "two framings" caveat is resolved in 5.4.

### 5.1 Stream framing: 16-bit big-endian length prefix

A queued packet is `[u16 BE length][payload]`. The builder allocates the payload
and patches the length last (`0x43593f`, `ebx - start - 2`), then appends the
buffer pointer to the session vector at `+0x330` (`0x5198ad`).

The transmit loop `0x436510` walks that vector and, for each item:

- reads `length = (item[0] << 8) | item[1]`,
- sets `iobuf+0x3C = length`, `iobuf+0x40 = item + 2`,
- submits it to the I/O layer (`0x465f40`, message `0x50B`).

So the length prefix never reaches the dispatcher: the receive buffer starts at
the payload. This is what made the send and receive layouts look incompatible.

### 5.2 Payload layout for message type `0x0001`

Payload offsets (after the 2-byte length prefix):

```
+0   u16 BE message type      0x0001 (0x0011 = same with a 6-byte extension)
+2   u16 BE 0x0000
+4   u16 BE 0x0001
+6   4 bytes from the identity buffer 0x2F1C7EE
+10  1 byte  (identity byte 5)
+11  0x00
+12  u8  record count          (3 or 4; must be <= 4)
+13  u8  flag                  (0 or 1)
+14  count x { u16 BE 0x0202, u16 BE length, payload }
then the RAW container
```

Each record payload is a chunk of the session text buffer `+0x198` (length
`+0x32C`), chunked at `0x280` bytes. The receive dispatcher reads exactly these
fields:

- `0x4c1c70` reads the type word at payload `+0`,
- for type `0x0001` it reads count at `+12` and flag at `+13` (`0x4c20e2`;
  type `0x0011` uses `+18` because of the 6-byte extension),
- `0x43d520` then parses `count` records of `u16 type` + `u16 length` +
  payload (types `0x0101`/`0x0202`) and returns the end pointer,
- if the flag is set, that end pointer is handed to the `RAW` dispatcher
  `0x43d810` — i.e. the container always follows the records.

### 5.3 `RAW` container

Built by `0x435400`:

```
+0  'R' 'A' 'W'
+3  u16 big-endian total length of all frames   (patched last, never validated on rx)
+5  u8  frame count
+6  count x { u16 big-endian frame length, frame }
```

Frames are **text** and the first byte of a frame is its type. The builder
extracts frames from a string buffer with `0x6acf16`, requires a leading `'R'`
(`0x43586f`), writes `strlen(frame)` as the big-endian length and copies it.
`0x43d810` reads the same layout: magic at `+0`, count at `+5`, big-endian
lengths, type byte first. The two bytes at `+3..+4` are the total-length field
that the dispatcher never checks.

### 5.4 Message types in the inbound dispatcher

`0x4c1c70` switches on the big-endian word at payload `+0`:

| type | handling |
|---|---|
| `0x0001`, `0x0011` | record list + `RAW` container (5.2) |
| `0x4350` ("PC") | command path, replies via `0x4d36d0` |
| `0x01xx` / `0x02xx` / `0x03xx` | separate handlers keyed on the low byte |
| `"RR"` (0x5252) | decoded first by `0x4b46e0`, then re-dispatched |

The `RR` case is the interesting one: `0x4b46e0` parses an `RR...` text record
(format at `0x728138`: `RR%04X%02X%02X%02X%s%02X%02X%s%02X%02X%04X`) into a
struct with fields at `+0`, `+8`, `+0x10`, and validates the 7-byte identity.
`0x4c1c70` recognises `RR` before the type switch, which is why the first two
bytes of an `RR` datagram are `0x5252` and not one of the numeric types.

### 5.5 Frame types inside `RAW`

| Type | Observed handling |
|---|---|
| `E` (0x45), `R` (0x52) | identical branch; 5 fixed-size blocks selected by `frame[5] & 0xF` |
| `H` (0x48) | dispatch to callback `[0x7CC280]+0x38` |
| `G` (0x47) | 4-char numeric field at `frame+1`, `mode = frame[9] & 3`, length check, dispatch to `[0x7CC280]+0x3C` |
| other | logged as `Invalid frame Type. CODE=%c` |

`G` length rules: mode 2 requires `len == n + 1`, mode 3 requires
`len == n + 5`, where `n` is parsed from `frame[1..4]`; otherwise
`Invalid frame length. AmbeLen=%d ,cmdLen=%d`. That matches a voice frame with
an optional 4-byte extension, and the sibling strings `Extend Voice with
position`, `Only Data with position`, `Voice&Data with position`.

`E`/`R` pick 18-, 24- or 36-byte blocks from `.data 0x7BE2F8 / 0x7BE320 /
0x7BE348` and copy 5 of them into the frame starting at offset 7 before a
second dispatch. The bytes are high-entropy and are copied, not XORed, so they
look like a masking/erase pattern rather than a key. Unresolved.

### 5.6 The `RR` TLV header (sender identity prefix)

`RR` records are not unique to registration. The builder `0x4b4820` has about
twenty call sites (`0x415945`, `0x4166D0`, `0x436099`, `0x43E7CD`, `0x4481ED`,
`0x465397`, `0x491F70`, `0x497168`, `0x4A4F80`, ...), and the parser
`0x4b46e0` runs on every inbound message that starts with `"RR"`. It is a
general **identity prefix** carried in front of messages, not a handshake-only
record.

Grammar (all numeric fields are ASCII hex):

```
"RR" <seq:4> <type:2> { <code:2> <len:2> <data:len bytes> }*
```

- The TLV stream starts at offset 8, which is where `GetCodeArray` starts
  scanning.
- `<seq>` and `<type>` are written as constants `0000` and `00` by this
  builder, and **nothing on the client side reads them** — the parser starts
  after them and the dispatcher only checks bytes 0..1. They are almost
  certainly sender bookkeeping (sequence/correlation) consumed elsewhere.
- `<len>` is `%02X`, so a field longer than 255 bytes would corrupt the record;
  real fields are 7 bytes.

Field table (from the parser's argument triples and the builder's constants):

| code | max len | content | source in the builder |
|---|---:|---|---|
| `A0` | 7 + NUL | client identity, the 7-byte string at `0x2F1C7EE` | `struct+0` |
| `B7` | 7 + NUL | session / node id, 7-byte string at `session+0x6D` | `struct+8` |
| `BE` | 4 hex | session field `+0x38`, `%04X` | `struct+0x10` |

So a record reads e.g.
`RR000000` + `A0`+`07`+`<identity>` + `B7`+`07`+`<session id>` + `BE`+`04`+`<value>`.

How the parser is driven: `0x4b46e0` calls `UdpComFuncs.dll!GetCodeArray(str, 0,
0xA0, buf0, 8, 0xB7, buf1, 8, 0xBE, buf2, 0x14, -1)`. That export (RVA
`0x1E10`) takes `(code, dest, maxlen)` triples, starts at `str+8`, reads a
2-hex code and 2-hex length, copies at most `maxlen-1` bytes, and advances by
`4 + len`; codes `>= 0xFE` stop it. The parser returns
`20 + strlen(buf0) + strlen(buf1) + strlen(buf2)` — the exact record length —
and `0x4c1c70` removes that many bytes from the front of the stream before
re-dispatching. The record is therefore a prefix to the binary payload, not an
alternative to it.

The three parsed fields are then handed to `0x4c0bc0`, which compares the
identity against the local IDs (`session+0x6D` and `session+0xE9`) and uses the
result to decide whether the following payload is handled locally — i.e. the
prefix is used to identify/authorise the sender of the message that follows.

Assembly and delivery:

- `0x496bd0` fills the struct (identity, session id, `session+0x38`) and calls
  the builder at `0x497168`, `0x4971d4`, `0x497240`, `0x49732d`.
- `0x497930` retries on a timer until the state leaves "not registered";
  `0x491ab0` is the periodic variant.
- both end in `0x445fc0`, which treats `[session+0x9C8]` as an interface and
  calls `vtable+0x40(text, len, 0)`.
- for that channel the method is `0x4FE210`: it refuses when the state byte
  `+0x8F == 'D'` (disconnected), refuses lengths `>= 0x5DC` (1500), and posts
  the write through `0x551F34`.
- the queue ultimately drained by `0x436510` prepends the 16-bit big-endian
  length (5.1).

Still unknown: `<seq>`/`<type>` semantics on the wire, and exactly what
`session+0x38` (`BE`) identifies. It is *not* an index into the endpoint table
below — that index is only used when the channel objects are created — so `BE`
is an opaque per-connection value.

### 5.7 Endpoint / port table (verified)

The port constants live in a table at `.data 0x7C3910`, 11 entries of
`0x2C` bytes:

```
+0x00 u32 port
+0x04 u32 kind        'U' (0x55) = UDP, 'S' (0x53) = stream/server
+0x08 u32 reserved
+0x0C char name[20]
+0x20 u32 flags       (0, or 0x00010000; nonzero on entries 3, 4, 5, 9)
+0x24 u32 reserved
+0x28 u32 reserved
```

| # | port | kind | name |
|--:|---:|:--:|---|
| 0 | 46100 | U | `ILS_VSR_CMD_PORT` |
| 1 | 46112 | U | `VSR_VSR_CMD_PORT` |
| 2 | 46110 | U | `VSR_VSR_VOICE_PORT` |
| 3 | 46122 | U | `VSR_ROOM_CMD_PORT` |
| 4 | 46120 | U | `VSR_ROOM_VOICE_PORT` |
| 5 | 46114 | U | `VSR_VSR_CONT_PORT` |
| 6 | 46160 | U | `USER_VSR_CMD_PORT` |
| 7 | 49710 | U | `ILS_MYMCU_CMD_PORT` |
| 8 | 46132 | U | `VSR_MYMCU_CMD_PORT` |
| 9 | 46130 | U | `VSR_MYMCU_VOICE_PORT` |
| 10 | 46190 | S | `WIRES_HTTP_PORT` |

Readers: `0x4FEDA0` (`port = table[index].port`), `0x4FEDC0` (`kind`), and
`0x50327D`, which walks the table and creates one channel object per entry
(ctor `0x502290`, vtables `0x732B1C`/`0x7329F4`) until `kind == 0`.
This confirms the phase-1 port table exactly, including `49710`, which was
previously marked unverified.

## 6. Open items

1. `~` records in `UpdateInfoX_New.bin`: 17 of them, 507 characters total, 61
   distinct symbols, line lengths not multiples of four, no parser found. Not
   base64, not a simple XOR/Vigenère against either key, not the nibble scheme.
2. `/relay/post` request format and what a relay does with an unknown or
   unregistered node.
3. Whether relay selection uses the trailing integer, and how staleness
   (`last-seen`) is handled.
4. Role of `ILS_Manager` / `ILSMgr_IP1` versus the `ILS_ServerN` list — the
   binary has an `ILS_Server0` reset path and an "ALL-ILS" string, so there is
   a failover list on top of the config file.
5. Whether the `46190` local web/remote-monitor interface can be used as a
   receive-only audio tap once a node exists (still needs a node).
6. Relay registration: the first bytes the client writes after the TCP connect.

---

## 7. Where this stops, and why no account is needed

The static work is finished at the point where the next question requires a
live node. Nothing that remains can be answered from the binaries:

- how `BE` maps to a connection at runtime,
- which endpoint a session picks for a given room,
- whether a relay accepts a client whose `RR` identity is not a registered node.

Answering those needs a registered node transmitting on the network. That is
exactly what this project has deliberately avoided, and **an account would not
even buy it**:

- WIRES-X registration produces a Node ID / Room ID bound to node-capable
  hardware (PDN radio or HRI-200 serial number). The FT-70D cannot supply one,
  so a bare account does not unlock relay operation.
- Registration requires real personal data (callsign, name, address,
  radio serial) to be submitted to Yaesu.
- The website has been suspended since the security incident; registration is
  handled by email, which means the data goes through a manual, less
  controlled channel than a normal sign-up.
- The EULA claims remote inspection/modification rights over the node PC, and
  states that communications are not encrypted.
- Using another station's serial number or someone else's node identity is out
  of scope for this project and would not be acceptable.

Given all of that, the cost/benefit is clear: registering would expose personal
data and add little or nothing to a personal research project that already has
the protocol documented.

### 7.1 Recommended next step

Stop the WIRES-X protocol track here — it is documented and reproducible.

The next useful work is the path already identified in phase 1: a **receive-only
macOS client for the open YSF network**. It needs no account, no personal data
and no vendor service, and it reuses the parts this project would have needed
anyway:

- transport, framing and jitter-buffer design,
- the CoreAudio output pipeline,
- an AMBE+2 decoder path (`mbelib-neo` / `mbevocoder`) for personal,
  non-distributed use, subject to the patent and licence caveats already noted.

The `snapshot` command stays useful on its own as passive monitoring of the
public discovery layer, with no account and no writes.

## 7. Reproducing

```sh
python3 tools/wiresx_codec.py update artifacts/UpdateInfoX_153.150.47.116.bin
python3 tools/wiresx_codec.py csc artifacts/CSC.bin artifacts/CSC.dec.bin
python3 tools/wiresx_codec.py relay http://153.246.44.8:10080/relay/get
python3 tools/wiresx_codec.py snapshot artifacts/relay-snapshot.json
```

`artifacts/` is git-ignored; nothing in this note requires committing vendor
files.

---

*Research notes, not legal advice. The WIRES-X EULA prohibits reverse
engineering; this work is private, non-commercial, and was done without
connecting as a node or using any account.*
