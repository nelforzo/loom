#!/usr/bin/env python3
"""Decoders for WIRES-X client configuration blobs (local research tool).

Formats were recovered from static analysis of WIRES_X.EXE (2.010):

  UpdateInfoX_New.bin
      Line oriented text.  Two record prefixes are written by the server:

      '^' + hex  : plaintext = hexdecode(payload) XOR KEY1, KEY1 restarts at
                   every record.  The client decodes these into "key=value"
                   lines (ILS servers, relay URLs, ...).
                   Decoder: WIRES_X.EXE 0x00444750  Encoder: 0x00444EE0
      '~' + text : no consumer was found in WIRES_X.EXE.

  CSC.bin
      One nibble per character, two characters per output byte (high nibble
      first).  For character i:

          cipher_high_nibble == KEY1[i % len(KEY1)] >> 4     (integrity check)
          plain_nibble       == (c ^ KEY1[i % len(KEY1)]) & 0x0F

      The result is a sequence of sections:
          uint32le length + Shift_JIS text
      (country list, region list, Japan prefecture/city list).

KEY1/KEY2 are the literals found in .rdata (VA 0x71AD50 / 0x71ADA4).  This is
obfuscation, not cryptography: the keys ship inside the binary.

Usage:
  wiresx_codec.py update <UpdateInfoX_New.bin>
  wiresx_codec.py csc <CSC.bin> [out.bin]
  wiresx_codec.py relay <relay-url>
"""

from __future__ import annotations

import struct
import sys
import urllib.request

# 80-byte XOR key used by the '^' records and by CSC.bin.
KEY1 = (
    b"sldeIrWrcVtorSrtpd1aaoiPaWscenndxtartetFSPrflPiuere0teSirepnCcdoL"
    b"AtelLtoCSoeytAw"
)
# 24-byte key used by the second (unused-by-'~') decoder at 0x004447D0.
KEY2 = b"r@gu<H|7Y>P*A!G2#.8oE-:z"

assert len(KEY1) == 80 and len(KEY2) == 24


# --------------------------------------------------------------------------
# '^' records
# --------------------------------------------------------------------------
def _digit_value(c: int) -> int:
    """Nibble value as computed by the client's hand-rolled hex converter."""
    return (c & 0x0F) if c <= 0x39 else ((c & 0x07) + 9)


def decode_hex_record(payload: bytes, key: bytes = KEY1) -> bytes:
    """Decode the part after '^'.  The key restarts for every record."""
    out = bytearray()
    for i in range(0, len(payload) - 1, 2):
        byte = (_digit_value(payload[i]) << 4) + _digit_value(payload[i + 1])
        out.append(byte ^ key[len(out) % len(key)])
    return bytes(out)


def encode_hex_record(data: bytes, key: bytes = KEY1) -> bytes:
    out = bytearray(b"^")
    for i, byte in enumerate(data):
        byte ^= key[i % len(key)]
        for nibble in (byte >> 4, byte & 0x0F):
            out.append(ord("0") + nibble if nibble <= 9 else ord("A") + nibble - 10)
    return bytes(out)


# --------------------------------------------------------------------------
# CSC.bin
# --------------------------------------------------------------------------
def decode_csc(data: bytes, key: bytes = KEY1) -> bytes:
    nibbles = bytearray()
    for i, c in enumerate(data):
        k = key[i % len(key)]
        if (c >> 4) != (k >> 4):
            raise ValueError(f"integrity check failed at offset {i}")
        nibbles.append((c ^ k) & 0x0F)
    return bytes(
        (nibbles[i] << 4) | nibbles[i + 1] for i in range(0, len(nibbles) - 1, 2)
    )


def encode_csc(data: bytes, key: bytes = KEY1) -> bytes:
    out = bytearray()
    for i, byte in enumerate(data):
        for nibble in (byte >> 4, byte & 0x0F):
            k = key[len(out) % len(key)]
            out.append((k & 0xF0) | (nibble ^ (k & 0x0F)))
    return bytes(out)


def csc_sections(blob: bytes) -> list[bytes]:
    sections, offset = [], 0
    while offset + 4 <= len(blob):
        (length,) = struct.unpack_from("<I", blob, offset)
        if length == 0 or offset + 4 + length > len(blob):
            break
        sections.append(blob[offset + 4: offset + 4 + length])
        offset += 4 + length
    return sections


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------
def _cmd_update(path: str) -> None:
    for raw in open(path, "rb").read().decode("latin-1").split("\n"):
        if not raw:
            continue
        kind, body = raw[0], raw[1:].encode("latin-1")
        if kind == "^":
            print(f"^ {decode_hex_record(body).decode('latin-1')}")
        elif kind == "~":
            print(f"~ {len(body)} chars (unresolved, not read by WIRES_X.EXE)")
        else:
            print(f"? {raw!r}")


def _cmd_csc(path: str, out_path: str | None) -> None:
    blob = decode_csc(open(path, "rb").read())
    if out_path:
        open(out_path, "wb").write(blob)
        print(f"wrote {out_path} ({len(blob)} bytes)")
    for n, section in enumerate(csc_sections(blob)):
        text = section.decode("cp932", "replace")
        lines = text.split("\r\n")
        print(f"--- section {n}: {len(section)} bytes, {len(lines)} lines")
        print("\r\n".join(lines[:3]) + ("\r\n..." if len(lines) > 3 else ""))


def _cmd_relay(url: str) -> None:
    with urllib.request.urlopen(url, timeout=15) as resp:
        print(f"# {resp.status} {resp.headers.get('Server', '')}")
        sys.stdout.write(resp.read().decode("latin-1"))


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print(__doc__)
        return 1
    cmd, *rest = argv[1:]
    if cmd == "update" and rest:
        _cmd_update(rest[0])
    elif cmd == "csc" and rest:
        _cmd_csc(rest[0], rest[1] if len(rest) > 1 else None)
    elif cmd == "relay" and rest:
        _cmd_relay(rest[0])
    else:
        print(__doc__)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
