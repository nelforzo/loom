# WIRES-X native macOS client — initial research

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

**Recommendation:** conditional **go** for a private, personal interoperability
proof of concept; **no-go** for a distributable native client without written
permission from Yaesu and legal review. For an immediate usable solution, a
Wine/VM wrapper around the official client is far cheaper than a native
implementation.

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

### Architecture options

1. **Native node with radio (recommended technical path).**
   Mac implements WIRES-X network + PDN/HRI-200 serial + audio routing; the radio
   performs C4FM/AMBE. Best chance of avoiding codec licensing. Requires a
   compatible radio and reverse engineering both protocols.
2. **Native client with software vocoder (no radio).**
   Mac implements network + AMBE decode. Highest technical/legal risk because of
   DVSI/AMBE licensing and patent exposure. Only viable with a licensed decoder
   or hardware module.
3. **Native listener against an existing node's remote monitor.**
   Run the official WIRES-X node on a Windows VM / Wine / Raspberry Pi, then
   write a Mac client for the remote-monitor/web interface (TCP 46190). Lowest
   protocol risk, but not truly native and still needs a Windows node + HRI-200.
4. **Wine/CrossOver wrapper.**
   Package the official client. Fastest usable result, no protocol work, but poor
   UX and still subject to the EULA.

---

## 8. Recommendation

**For a personal research project:** proceed, but scope it as protocol research,
not as a product. Start with a Windows VM or Wine + a real PDN/HRI-200 radio,
capture traffic, decode the update/config blob, and validate the "radio does
AMBE" hypothesis. A receive-only proof of concept is realistic; a polished
distributable client is not, on the current evidence.

**For a distributable app:** do not proceed without written permission from
Yaesu and a legal review. The EULA's anti-reverse-engineering clause, the lack
of an API programme, the codec licensing question, and the current website
security incident all point to "no" for now.

**If the goal is simply to listen on a Mac soon:** use a Windows VM or
CrossOver/Wine wrapper around the official client. It is far cheaper than a
native implementation and does not require protocol work.

---

## 9. Proposed next steps (if the research continues)

1. **Legal:** obtain a legal opinion on interoperability/reverse engineering in
   the target jurisdiction; contact Yaesu (WIRES-X inquiries are currently by
   email) about third-party client permission.
2. **Account:** confirm whether an existing Node/Room ID can be re-activated
   while the website is suspended; otherwise plan for email registration delay.
3. **Capture:** build a Windows 11 VM or Wine environment, connect a PDN radio or
   HRI-200, and capture startup, activation, ILS query, room join, and receive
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

Community:

- <https://github.com/compact-git/wiresx-pi-setup>
- <https://github.com/M5LEE/wiresx-2-ysf-bridge>
- <https://github.com/g4klx/YSFClients>
- <https://github.com/HB9UF/gr-ysf>

---

*This document is research notes, not legal advice. Reverse engineering and
interoperability rules vary by jurisdiction and by the applicable licence.*
