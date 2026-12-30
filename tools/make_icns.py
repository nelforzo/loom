#!/usr/bin/env python3
"""Build a compact macOS app icon (.icns) from an image.

Only 32/64/128/256/512 px representations are emitted (no 1024 and no 16;
macOS scales from the nearest one).  Each PNG is palette-quantized with
pngquant and losslessly recompressed with oxipng when those are installed,
then written straight into the icns container.

We do not use iconutil: it re-encodes each PNG at a fixed quality and makes
the result roughly 3x larger for this artwork.

Usage: tools/make_icns.py SOURCE OUTPUT.icns

Optional dependencies (Homebrew): pngquant, oxipng.
Without them the icon is still built, just larger.
"""

import os
import shutil
import struct
import subprocess
import sys
import tempfile

# icns OSType -> (pixel size, pngquant quality range)
REPS = [
    ("ic11", 32, "75-95"),   # 16pt @2x
    ("ic12", 64, "75-95"),   # 32pt @2x
    ("ic07", 128, "70-90"),
    ("ic08", 256, "65-85"),
    ("ic09", 512, "60-80"),
]


def run(cmd, check=True):
    return subprocess.run(
        cmd, check=check,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )


def main():
    if len(sys.argv) != 3:
        sys.exit(f"usage: {sys.argv[0]} SOURCE OUTPUT.icns")

    source, output = sys.argv[1], sys.argv[2]
    have_pngquant = shutil.which("pngquant") is not None
    have_oxipng = shutil.which("oxipng") is not None

    script_dir = os.path.dirname(os.path.abspath(__file__))
    entries = []
    with tempfile.TemporaryDirectory() as tmp:
        # Round the corners ourselves.  A full-bleed opaque square makes recent
        # macOS versions shrink the artwork onto a default pale plate; an icon
        # whose alpha mask already has the rounded-square shape is shown at
        # full size.
        rounded = os.path.join(tmp, "rounded.png")
        run(["swift", os.path.join(script_dir, "round_icon.swift"),
             source, rounded, "1024", "185"])

        for ostype, size, quality in REPS:
            png = os.path.join(tmp, f"{size}.png")
            run(["sips", "-s", "format", "png",
                 "-z", str(size), str(size), rounded, "--out", png])

            if have_pngquant:
                # pngquant can exit non-zero if it misses the quality floor,
                # but still writes a usable file; ignore the status.
                run(["pngquant", f"--quality={quality}", "--speed", "1",
                     "--strip", "--force", "--output", png, png], check=False)
            if have_oxipng:
                run(["oxipng", "-o", "max", "--strip", "safe", "--quiet", png],
                    check=False)

            with open(png, "rb") as f:
                data = f.read()
            entries.append(ostype.encode("ascii") +
                           struct.pack(">I", len(data) + 8) + data)

    body = b"".join(entries)
    blob = b"icns" + struct.pack(">I", len(body) + 8) + body
    with open(output, "wb") as f:
        f.write(blob)

    mode = "pngquant+oxipng" if have_pngquant and have_oxipng else \
           "pngquant" if have_pngquant else "sips only"
    print(f"{output}: {len(blob):,} bytes ({mode})")


if __name__ == "__main__":
    main()
