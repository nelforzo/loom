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

## 5. Wire framing (partially recovered, static only)

No traffic was captured and nothing was written to any WIRES-X service. All of
the below comes from the send and receive paths in `WIRES_X.EXE`. Anything
still ambiguous is marked as such.

### 5.1 The `RAW` container is built by the client

The earlier guess that the client only consumes `RAW` was wrong. The builder is
`0x435400`:

```
+0  'R' 'A' 'W'
+3  u16 big-endian total length of all frames   (patched last)
+5  u8  frame count
+6  count x { u16 big-endian frame length, then that many bytes }
```

Frames are **text**, and the first character of each frame is its type. The
builder extracts them from a string buffer with `0x6acf16`, requires the first
byte to be `'R'` (`0x43586f`), writes `strlen(frame)` as the big-endian length
and copies the bytes. The receive-side dispatcher (`0x43d810`) reads the same
layout: magic at `+0`, count at `+5`, `u16` big-endian lengths, frames starting
with their type byte. The two unchecked bytes `+3..+4` are exactly the total
length field the dispatcher never validates.

### 5.2 Datagram carrying records + container

`0x436840` assembles one message: it concatenates text, then calls
`0x4359f0`, `0x434d60` and `0x435400` and hands the finished buffer to
`0x5198ad` (send/queue on the session object at `+0x330`).

The send buffer is allocated at `0x280` bytes and filled as:

```
+0   u16 big-endian total packet length       (patched after assembly)
+2   u16 big-endian 0x0001
+4   u8  0x00
+5   u8  0x00
+6   u16 big-endian 0x0001
+8   4 bytes copied from the client identity buffer 0x2F1C7EE
+12  1 byte
+13  0x00
+14  1 byte  (selector from a small table: 3, 4, ...)
+15  0x00 or 0x01
+16  records
then the RAW container from 5.1
```

Record: `u16 big-endian 0x0202`, `u16 big-endian length`, payload; payloads are
chunked at `0x280` bytes (`0x4356dd`). The payload of the last record is what
`0x434d60` produces from the session text buffer `+0x198` of length `+0x32c`.

Unreconciled: the receive path (`0x4c20ee`) reads a `u8 count` at `+0x0c` for
message type `0x11` and at `+0x12` otherwise, then parses records with types
`0x0101`/`0x0202`. That does not line up byte-for-byte with the builder above,
so either there are two message families sharing this file or one of the two
layouts has an extra wrapper that has not been identified. This document does
not claim they are the same framing.

### 5.3 Frame types seen by the dispatcher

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

### 5.4 Where this leaves the relay handshake

`0x436840` is the text/control message path (room and user messages); its three
callers are `0x471bd7`, `0x4d9667` and `0x4dae02`, all of which are "send a
message" call sites, not the relay registration. The relay TCP session
(`0x4942b0`, `# Relay server %s:%d Tcp/ip Connect request`) is a separate
object and its first frame is still not identified.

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
