# stringsx

> **Notice — public research concluded (2026-12-03).**
> This document and [`RESEARCH.md`](RESEARCH.md) are published as a final
> snapshot. The public phase of this research is finished: **no further
> findings will be made available here**, and this repository will receive no
> more public updates. Work continues privately, locally, and without any
> commercial or lucrative purpose.

## Project definition

A feasibility study into building a **native macOS client for the Yaesu WIRES-X**
network.

WIRES-X is Yaesu's internet-linked voice network, currently accessed on macOS
only indirectly (e.g. via the Windows client under a VM). This project
investigates whether a native Mac application can join the same network and
operate as a listener.

## Scope

**In scope (current phase)**

- Feasibility analysis only — no production client yet.
- Determine how the WIRES-X network protocol and authentication work.
- Establish whether a third-party client can connect to the network at all
  within Yaesu's terms of use and technical constraints.
- Identify the minimum viable path to **connect and listen**: join a room/node
  and receive/play the audio stream.
- Use the **same registration on the WIRES-X website** that the Windows client
  requires. No separate account provisioning, no credential sharing beyond the
  user's own account.

**Out of scope (for now)**

- Transmitting audio (PTT).
- Cross-platform support (Windows/Linux).
- Hosting or running WIRES-X nodes/servers.
- Any form of protocol circumvention or DRM/access-control bypass.

## Key questions to answer

1. **Protocol** — How does the Windows client talk to the WIRES-X service
   (transport, endpoints, framing, codecs, session lifecycle)?
2. **Authentication** — What does the WIRES-X website registration produce
   (credentials, certificates, tokens) and how are they presented to the
   service?
3. **Terms** — Does Yaesu permit third-party clients? Are there API terms,
   licensing constraints, or acceptable-use restrictions that affect the design?
4. **Audio** — Which codec(s) are used and what are the licensing implications
   for decoding on macOS (e.g. AMBE, Opus, G.711)?
5. **Architecture** — What is the smallest native macOS design (Swift/SwiftUI or
   AppKit, CoreAudio, Network.framework) capable of login + listen?
6. **Risks** — Protocol changes/breakage, undocumented endpoints, legal exposure,
   codec patents, and maintenance burden of reverse engineering.

## Deliverable

A written feasibility report covering the questions above, a recommendation
(go / no-go / conditional), and — if viable — a proposed minimal architecture and
implementation plan for a listen-only macOS client.

## Status

**Public research finished.** Phase 1 stands as the final published output.
The findings, risks, and conditional recommendation in
[`RESEARCH.md`](RESEARCH.md) will not be extended or revised publicly.

Short version: technically plausible as a private, radio-assisted
interoperability project; not advisable as a distributable native client without
Yaesu's permission and legal review. A software-only listener is not feasible
with the currently available FT-70D, because WIRES-X node registration/activation
requires node-capable hardware (PDN radio or HRI-200) and there is no
listener-only account. See `RESEARCH.md` §3.6 and §7.1.

Further work, if any, is personal and local-only.
