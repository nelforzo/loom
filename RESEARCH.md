# WIRES-X native macOS client — initial research

> **Notice — final public snapshot (2026-12-03).**
> The public phase of this research is finished. **No further findings will be
> made available** and this document will not be updated publicly again. It is
> retained as-is for reference. Any continued research or development is a
> private, local-only, non-commercial effort.

**Date:** 2026-12-03
**Phase:** 1 — initial feasibility research
**Scope:** connect + listen only (no transmit), using the same WIRES-X
registration as the official Windows client.

---

## 1. Executive summary

A native macOS WIRES-X client is **technically plausible but not currently a
low-risk product**. The network is a closed, undocumented system; the official
Windows client is the only supported way in. There is no public API, no SDK, and
the end-user licence explicitly prohibits reverse engineering. The WIRES-X
website is also currently suspended for new registrations because of a security
incident.

The most promising technical path is **not** to write a software vocoder. The
official client appears to route AMBE/C4FM frames between the radio/HRI-200 and
the WIRES-X network. If that is confirmed, a native Mac client paired with a
PDN-capable radio or HRI-200 can implement the network and serial protocols while
the radio continues to handle AMBE encoding/decoding. That avoids the DVSI codec
licensing problem, which would otherwise be a hard blocker for a listen-only
client with no radio attached.

**With only an FT-70D, the no-hardware goal is not achievable.** The FT-70D can
*access* WIRES-X through a local node over RF, but it cannot act as a node: it
is not PDN-capable and has no data jack for an HRI-200. No supported WIRES-X
registration/activation path exists without node-capable hardware, and no
listener-only account was found. Software-only WIRES-X listening is therefore
blocked by identity, before the AMBE codec question is even reached.

**Recommendation:** conditional **go** for a private, personal
radio-assisted interoperability proof of concept; **no-go** for a distributable
native client without written permission from Yaesu and legal review; **no-go**
for a true software-only WIRES-X listener with the current hardware. The realistic
software-only option is a native client for the open **YSF** network, or a Mac
player for a WIRES-X room streamed by a cooperative node operator.

---

## 2. What was examined

Public material:

- Yaesu WIRES-X product and download pages.
- WIRES-X 2.010 software package (`wx2010en.zip`, May 2026), including the
  HRI-200 and PDN manuals.
- Yaesu's WIRES-X end-user licence agreement (inside the installer).
- Public community projects (Wine-on-Raspberry-Pi setup, WIRES-X↔YSF bridge,
  YSF open-network clients, log parsers).

Local static inspection (no radio, no live WIRES-X account):

- PE binaries from the official installer (`WIRES_X.EXE`, `HRI_UART.dll`,
  `RIGDATAIF.DLL`, `UDPCOMFUNCS.DLL`, `NewsMng.dll`, `ROUTERCNTL.DLL`,
  `WIRESWEB.DLL`, `ACCESSMNG.DLL`).
- Strings, embedded config keys, port tables, HTTP endpoints, and the update
  metadata blob fetched from Yaesu's update server.

No network traffic was captured from a live node, and no WIRES-X account was
used. Findings marked **indicated** therefore still need confirmation with a
real radio/node.

---

## 3. How WIRES-X is put together

### 3.1 Roles

- **Node / room** — a station (HRI-200 or PDN radio) connected to the internet.
- **ILS** — internet location server / directory: node and room lists,
  activation, and user-server discovery.
- **MCU / VSR** — media/control servers used to bridge nodes and rooms.
- **Relay** — TCP relay used for connectivity/NAT traversal (modern 2.x path).
- **Update/config servers** — distribution of software metadata and server
  configuration.

The Windows client is a full node implementation: radio/HRI serial control,
registration/activation, directory queries, room join, and voice routing.

### 3.2 Transport and ports

The public HRI-200 manual states that **WIRES-X 2.000 and later do not require
inbound port forwarding**. Ports are only needed for rooms that must accept
nodes running software older than 1.570:

- UDP **46114**, **46120**, **46122** (legacy compatibility)
- TCP **46190** (remote monitor/web, default)

The installer's binaries contain an internal port table that matches and extends
the public list. Values decoded from `WIRES_X.EXE` (confirmed against the
manual where possible):

| Key | Port | Use |
|---|---:|---|
| `ILS_VSR_CMD_PORT` | 46100 | ILS → VSR command |
| `VSR_VSR_VOICE_PORT` | 46110 | VSR ↔ VSR voice |
| `VSR_VSR_CMD_PORT` | 46112 | VSR ↔ VSR command |
| `VSR_VSR_CONT_PORT` | 46114 | VSR content/control |
| `VSR_ROOM_VOICE_PORT` | 46120 | room voice |
| `VSR_ROOM_CMD_PORT` | 46122 | room command |
| `VSR_MYMCU_VOICE_PORT` | 46130 | MCU voice |
| `VSR_MYMCU_CMD_PORT` | 46132 | MCU command |
| `USER_VSR_CMD_PORT` | 46160 | user → VSR command |
| `ILS_MYMCU_CMD_PORT` | 49710 | ILS → MCU command (unverified) |
| `WIRES_HTTP_PORT` | 46190 | local web/remote monitor |

`UDPCOMFUNCS.DLL`, `ROUTERCNTL.DLL` and `UDPCOMFUNCS` strings confirm UDP
command/voice channels, UPnP port mapping, and multiple VSR/MCU/relay roles.
The presence of both `RELAY_V4_*` and `RELAY_V6_*` keys confirms IPv4 and IPv6
paths.

### 3.3 Activation and identity

Registration produces a **Node ID** and **Room ID** (both five digits) plus the
radio's **RADIO ID** (five alphanumeric characters) or the HRI-200 serial
number. On first run the client asks for Node ID + Room ID while reading the
RADIO ID/serial from the connected hardware, then downloads the registered user
information (callsign, city, state, country). The result is stored on the PC.

No username/password or client certificate was observed in the activation flow.
Identity is essentially the registered node/room IDs bound to the radio serial
number. The WIRES-X website login is used for download/registration, not for
per-session authentication.

**Implication:** a native client would need to reproduce this activation
exchange and store the returned identity. It also means the network's identity
model is weak by modern standards.

### 3.4 Modern vs legacy connectivity

- **Modern (2.x):** outbound connections; MCU/relay; no inbound ports. PDN mode
  is explicitly usable without a global/fixed IP address.
- **Legacy-compatible rooms:** require inbound UDP and a reachable IPv4 address.
- **PDN mode:** a compatible C4FM radio connected by USB; no HRI-200. The radio
  supplies the RADIO ID and the RF/audio side.
- **HRI-200 mode:** USB interface box; can also support analog FM and a second
  radio for preset search.

### 3.5 Voice path and codec

WIRES-X relays C4FM digital voice. System Fusion uses **AMBE**-family vocoding
with C4FM modulation. The official binaries contain explicit AMBE plumbing:

- `SaveToAmbeFile`, `ToHriAmbeAdd/Get`, `ToNetAmbeAdd/Get`,
  `ToAnaAmbeAdd/Get`, `ContentMng_MakeAmbeFName`
- `AMBE length is unmatch`, `DataOnlyData has AMBE RAW`
- AMBE frame length checks in the UDP receive path

This is consistent with the client **routing encoded AMBE frames** between the
radio/HRI-200 and the network rather than vocoding in software. The radio side
performs the actual encode/decode. If confirmed, a Mac client that keeps the
radio in the loop does not need a DVSI vocoder licence.

A separate signal: the community Wine-on-Pi project patches `msgsm32.acm`
(Windows GSM 6.10 ACM codec) to make WIRES-X work. That suggests at least one
audio path (news/voice memos, announcements, or analog compatibility) uses GSM,
not AMBE. This should be mapped before designing the audio pipeline.

### 3.6 The FT-70D in this picture

The FT-70DR/DE is a C4FM handheld that can **use** WIRES-X by connecting over RF
to a local WIRES-X node. It is not a node itself:

- The official PDN compatibility list (as of February 2026) is FT5D, FT3D, FT2D,
  FTM-510D, FTM-500D, FTM-400XD/D, FTM-310D, FTM-300D, FTM-200D and FTM-100D.
  The FT-70D is not on it.
- The FT-70D has no 10-pin DATA jack for an HRI-200. Its Mini USB port is for
  programming and firmware updates, not for node audio/control.
- The FT-70D manual documents only "connecting from your transceiver to a
  WIRES-X local node station"; it has no PDN or node mode.

Consequences for this project:

- The FT-70D cannot supply the Node ID/Room ID registration path for a software
  node.
- It cannot complete the activation exchange, which expects a PDN-capable radio
  or HRI-200 serial number.
- It cannot be used with the official Windows client as a node, so a Wine/VM
  wrapper does not solve the problem either.

Using another device's serial number, reusing someone else's node credentials,
or spoofing a PDN radio is **out of scope** and is not recommended.

---

## 4. Network endpoints and configuration

The official client contains three hard-coded update URLs:

- `http://153.150.47.116/sv/UpdateInfoX_New.bin`
- `http://153.246.44.8/sv/UpdateInfoX_New.bin`
- `http://180.42.3.130/sv/UpdateInfoX_New.bin`

These are plain HTTP (no TLS) and serve an obfuscated/encoded metadata file. A
second file, `CSC.bin`, is also downloadable from the same server and appears to
be an encoded server/contents database. The client also uses local files
`CSC.bin`, `CSC_1.bin`, `CSC.bin.bk`, and registry keys such as `ILS_Server0..3`,
`ILSIpUrl`, `RelayPstUrl`, `RelayGetUrl`, `TrxUrl`, and `ILS_Interval`.

Key HTTP paths observed in strings:

- `/relay/get`, `/relay/post`
- `/sv/UpdateInfoX_New.bin`
- `http://%s:%d/?pass=%s` (local web server)

The encoded metadata was not decoded during this phase. It is likely where the
current ILS/relay/user-server URLs are delivered. **Decoding this blob is the
highest-value next reverse-engineering step**: it should reveal the live server
topology without needing to sniff a node.

Security notes:

- Update metadata is fetched over plain HTTP from hard-coded IPs. No TLS and no
  established signature check were observed. This is a supply-chain and
  integrity concern for anyone running a node.
- The EULA states that WIRES-X communications are **not protected by
  encryption**. Voice and control traffic should be treated as public.
- The EULA also claims Yaesu may "routinely and remotely inspect and modify the
  files" on the node PC. Whether enforceable or not, it is a strong argument
  against running the official client on a general-purpose machine.

---

## 5. Legal and policy findings

The installer EULA (current 2.010 package) includes:

- **"Limitations on Reverse Engineering, Decompilation, and Disassembly."** The
  licensee may not reverse engineer, decompile, or disassemble the software
  except where expressly permitted by applicable law.
- A statement that communications are routed through Yaesu-hosted servers in
  Japan and are **not encrypted**.
- A remote-inspection/modification clause.
- Service-termination and indemnity clauses.

There is no visible developer API, third-party client licence, or
interoperability programme. The WIRES-X website is currently **suspended**:

> "The WIRES-X website is temporarily unavailable while we address security
> issues and conduct security checks to ensure the safety of the site."

New registrations, registration changes, and cancellations are being handled by
email. Software/manual downloads remain available. This directly affects the
"same registration as the Windows client" requirement: a new user cannot simply
self-register on the website today.

**Practical consequence:** a native client is exposed to both the EULA's
anti-reverse-engineering clause and Yaesu's ability to disable accounts or
change the service. Distribution is materially riskier than personal use.

---

## 6. Prior art and existing ecosystem

| Project | What it does | Relevance |
|---|---|---|
| [`compact-git/wiresx-pi-setup`](https://github.com/compact-git/wiresx-pi-setup) | Runs the official Windows WIRES-X software on Raspberry Pi via box64 + Wine; patches `wininet.dll`, `msgsm32.acm`, `comctl32.dll` | Proves the official client is not hardware-locked to Windows; documents the codec/DLL dependencies |
| [`M5LEE/wiresx-2-ysf-bridge`](https://github.com/M5LEE/wiresx-2-ysf-bridge) | Bridges the official WIRES-X client (with genuine HRI-200) to a YSF reflector | Requires official software + Windows; no protocol implementation |
| [`g4klx/YSFClients`](https://github.com/g4klx/YSFClients) / [`HB9UF/gr-ysf`](https://github.com/HB9UF/gr-ysf) | Open YSF network clients and C4FM decoding | Open *alternative* network, not WIRES-X; useful reference for C4FM/AMBE framing |
| [`adilinden-oss/wires-scripts`](https://github.com/adilinden-oss/wires-scripts), [`K9EQ/WXScheduler`](https://github.com/K9EQ/WXScheduler) | Parse logs / automate the official client | Confirms the official client is the only supported control point |

No public native WIRES-X client, protocol specification, or server emulator was
found.

---

## 7. Feasibility assessment

| Area | Assessment | Confidence | Notes |
|---|---|---|---|
| Transport on macOS | **Easy** | High | UDP/TCP via Network.framework or BSD sockets; no exotic requirements |
| Registration / activation | **Medium** | Medium | IDs + radio serial; protocol not documented; website currently suspended |
| Directory (ILS) / room list | **Hard** | Low | Undocumented binary protocol; config blob obfuscated |
| Room join / receive audio | **Hard** | Low | MCU/VSR/relay roles and framing need reverse engineering |
| AMBE / audio | **Hard if software decode; manageable if radio does it** | Medium | Official flow appears to pass AMBE frames to/from radio; DVSI licensing otherwise |
| Serial/radio control | **Hard** | Low | `HRI_UART.dll`/`RIGDATAIF.DLL` protocol undocumented; PDN cable adds USB-serial + audio |
| Legal / terms | **High risk** | High | EULA bans reverse engineering; no third-party API; service can be terminated |
| Long-term maintenance | **High risk** | High | Closed protocol, obfuscated config, updates over HTTP, no compatibility guarantee |
| Effort | **Large** | Medium | Multi-month reverse-engineering project; not a weekend wrapper |

### 7.1 Software-only listening (no physical device)

A true software-only WIRES-X listener needs all four of the following. The first
is the hard stop with an FT-70D.

| Requirement | Status | Notes |
|---|---|---|
| Valid node identity (Node ID + Room ID) | **Blocked** | Registration is tied to an HRI-200 serial or PDN-capable radio; no supported path for an FT-70D |
| Node activation | **Blocked** | Activation expects the registered radio/HRI-200 to be present; no software-only activation path |
| WIRES-X network protocol | **Unavailable** | Closed and undocumented; EULA prohibits reverse engineering; no listener API |
| AMBE+2 decode | **Conditional** | Open-source decoders exist, but AMBE+2 patent US8359197 is recorded as active until 2028-05-20; DVSI licenses software libraries for x86/ARM by quotation |

Important distinction: the codec is **not** the first blocker. Even a perfect
AMBE+2 decoder would have nothing to connect as: no listener/guest registration
or API was found, and every supported WIRES-X client is a registered node.

What *is* technically possible today:

- **Receive-only YSF client** (open network, not WIRES-X). `mbelib-neo`,
  `mbevocoder` and `dsd-neo` already decode YSF DN (AMBE+2) and VW (IMBE), and
  `hamcast` demonstrates a receive-only software link with software decode. This
  is the best place to build and validate the macOS audio/transport architecture.
- **Mac player for a streamed WIRES-X room.** A node operator can publish the
  room audio (e.g. Icecast/MP3). The Mac app is then a normal audio player with
  metadata, not a WIRES-X client. This needs the operator's cooperation and does
  not provide room control or two-way operation.
- **Licensed DVSI software decoder.** If the project ever needs software AMBE+2,
  DVSI licenses software libraries. This removes the patent/technical codec risk
  but not the node-identity or protocol blockers.

### Architecture options

1. **Native node with radio (recommended technical path, but not with an FT-70D).**
   Mac implements WIRES-X network + PDN/HRI-200 serial + audio routing; the radio
   performs C4FM/AMBE. Best chance of avoiding codec licensing. Requires a
   PDN-capable radio (FT5D/FT3D/FTM-*) or an HRI-200 + compatible radio, plus
   reverse engineering both protocols.
2. **Native client with software vocoder (no radio).**
   Mac implements network + AMBE decode. Highest technical/legal risk because of
   DVSI/AMBE licensing and patent exposure. Only viable with a licensed decoder
   or hardware module, and still needs a valid node identity.
3. **Native listener against an existing node's remote monitor.**
   Run the official WIRES-X node on a Windows VM / Wine / Raspberry Pi, then
   write a Mac client for the remote-monitor/web interface (TCP 46190). Lowest
   protocol risk, but not truly native and still needs a Windows node + HRI-200.
4. **Wine/CrossOver wrapper.**
   Package the official client. Fastest usable result, no protocol work, but poor
   UX and still subject to the EULA.

---

## 8. Recommendation

**Software-only WIRES-X with the current hardware: no-go.** The FT-70D cannot be
a node, and no listener-only identity/API was found. Adding a cable does not
change this; the missing piece is node-capable hardware, not the cable. Do not attempt
to spoof or borrow a node identity.

**Personal research with a node-capable radio:** conditional go. Borrow or
acquire a PDN-capable radio or an HRI-200 + compatible radio first. Then capture
traffic, decode the update/config blob, and validate the "radio does AMBE"
hypothesis. A receive-only proof of concept is realistic; a polished
distributable client is not, on the current evidence.

**Distributable app:** no-go without written permission from Yaesu and legal
review. The EULA's anti-reverse-engineering clause, the lack of an API programme,
the codec patent position, and the current website security incident all point to
"no" for now.

**If the goal is to listen on a Mac soon:** the practical choices are:

1. Use the FT-70D with a local WIRES-X node over RF (no Mac client).
2. Ask a cooperative WIRES-X node operator to stream the room audio; build a
   native Mac player for that stream.
3. Build for YSF reflectors instead of WIRES-X; this is the only path that is
   genuinely software-only today, using `mbelib-neo`/`mbevocoder` (with the
   patent caveat and a legal review before distribution).

---

## 9. Proposed next steps

> **Withdrawn from the public record.** The public research is concluded and no
> further findings will be published. The steps below are left in place only as
> historical context; they are not being reported on publicly.

First, choose which constraint to relax:

- **Relax "no hardware":** acquire/borrow a PDN-capable radio (FT5D, FT3D, FT2D,
  FTM-510D/500D/400D/310D/300D/200D/100D) or an HRI-200 + compatible radio.
  The FT-70D cannot fill this role.
- **Relax "WIRES-X":** build a receive-only YSF client for macOS. This is
  technically feasible now and reuses the same audio/transport architecture.
- **Relax "native client":** listen to a WIRES-X room through a cooperative node
  operator's stream, or use the FT-70D with a local node.

If a node-capable radio becomes available and the WIRES-X path continues:

1. **Legal:** obtain a legal opinion on interoperability/reverse engineering in
   the target jurisdiction; contact Yaesu (WIRES-X inquiries are currently by
   email) about third-party client permission.
2. **Account:** confirm whether an existing Node/Room ID can be re-activated
   while the website is suspended; otherwise plan for email registration delay.
3. **Capture:** build a Windows 11 VM or Wine environment, connect the PDN radio
   or HRI-200, and capture startup, activation, ILS query, room join, and receive
   traffic with Wireshark.
4. **Decode config:** reverse the `UpdateInfoX_New.bin` / `CSC.bin` encoding and
   recover the current ILS, relay, and user-server endpoints.
5. **Validate AMBE routing:** determine whether the client ever decodes AMBE or
   only forwards frames. This decides whether a native client needs a DVSI
   licence.
6. **Prototype:** implement a receive-only node in Python (fast iteration), then
   port the transport/control layer to Swift.
7. **Audio:** map the GSM and AMBE paths; decide between radio-side audio, a
   licensed decoder, or no software decode.
8. **Security:** never ship plaintext callsign credentials; treat the network as
   public; do not run the official node on a general-purpose machine.

If the software-only/YSF path is chosen instead:

1. Build a macOS receive-only YSF client using `mbelib-neo` or `mbevocoder`.
2. Validate DN (AMBE+2) and VW (IMBE) decode against recorded YSF traffic.
3. Keep the transport, jitter buffer, and audio pipeline separate from the codec
   so a later WIRES-X backend can reuse them.
4. Do a patent/licence review before distributing any AMBE+2 decoder.

---

## 10. Open questions

- Does the modern 2.x path always use a relay/MCU, or can a client join a room
  directly?
- Which server actually authenticates the Node/Room IDs, and what does it
  return?
- Is the activation exchange replayable, or is it bound to the radio serial /
  PC?
- Does a receive-only node need to present a valid radio, or only a valid
  registration?
- Is the voice payload raw AMBE, C4FM frames, or a repacketised form?
- Which parts of the audio path use GSM 6.10?
- Are update/config blobs signed or only obfuscated?
- What happens to existing accounts and clients after the website security
  incident?
- Would Yaesu issue a node ID for a software-only client? No such programme was
  found.
- Is the FT-70D's RADIO ID eligible for node registration despite the radio not
  supporting PDN? The documentation suggests not.
- If a node is activated once with hardware, is subsequent operation bound to
  that hardware, or can a software client reuse the stored identity? The terms
  do not make this clear.

---

## 11. Sources and artifacts

Public:

- Yaesu WIRES-X: <https://www.yaesu.com/jp/en/wires-x/index.php> (suspended as of
  2026-12-03)
- Yaesu WIRES-X download page: <https://www.yaesu.com/jp/en/wires-x/download/>
- Yaesu System Fusion / WIRES-X overview:
  <https://systemfusion.yaesu.com/wires-x/>
- HRI-200 manual (in the download package; port and activation details)
- WIRES-X PDN manual (in the download package; no-HRI-200 operation)
- Wikipedia, WIRES / System Fusion / Multi-Band Excitation (AMBE background)

Local artifacts used for this report (not committed; verify hashes if
re-downloading from Yaesu):

| Artifact | SHA-256 |
|---|---|
| `wx2010en.zip` | `b07acf93614f60bd306bc3f904642072e303265e14aa0b0456836da1a28de78c` |
| `en-US/WiresSetup.msi` | `41390cb4be449020043cfb8da029904db2740d869d65a214f908c30823de3ede` |
| `WIRES_X.EXE` | `8f05dc26794144438566b880ce775f5178d62eb3c4deb8c053089216342bc671` |
| `CSC.bin` (from update server) | `6872339ebbce7c843e5105efb69f6bbec440308b0fd4c08eb173ec29289d6ccf` |
| `UpdateInfoX_New.bin` (from update server) | `59c08804e0a04259697331ca98c35dd1a949452631cee4c20e2b071dd422b05e` |

FT-70D:

- Yaesu FT-70DR product page:
  <https://yaesu.com/product-detail.aspx?Model=FT-70DR&CatName=VHF/UHF%20Handhelds>
- FT-70DR/DE operating manual (WIRES-X section starts p.30):
  <https://yaesu.com/Files/DFDF4D53-1B78-7375-E6C7A6E4B192BE13/FT-70DR_DE_OM_ENG_EH051M202_1809R-CY-1.pdf>

AMBE / software decode:

- DVSI AMBE+2 software licensing:
  <https://www.dvsinc.com/soft_products/ambe_p2a.shtml>
- DVSI software licensing quotation: <https://www.dvsinc.com/license_quote/>
- `mbelib-neo` (IMBE/AMBE/AMBE+2; patent record):
  <https://github.com/arancormonk/mbelib-neo>
- `mbevocoder` (AMBE+2 for YSF DN, macOS support):
  <https://github.com/srcejon/mbevocoder>
- `dsd-neo` (YSF decoding, macOS build):
  <https://github.com/arancormonk/dsd-neo>
- `hamcast` (receive-only YSF/DMR software link + software decode):
  <https://github.com/bradbrownjr/hamcast>

Community:

- <https://github.com/compact-git/wiresx-pi-setup>
- <https://github.com/M5LEE/wiresx-2-ysf-bridge>
- <https://github.com/g4klx/YSFClients>
- <https://github.com/HB9UF/gr-ysf>

---

*This document is research notes, not legal advice. Reverse engineering and
interoperability rules vary by jurisdiction and by the applicable licence.*
