#!/usr/bin/env python3
"""Generate placeholder PNG icons (pure stdlib) for asset catalogs.

Binary icons are not committed; CI runs this before building.
"""
import json
import pathlib
import struct
import zlib

ROOT = pathlib.Path(__file__).resolve().parent.parent


def png(width: int, height: int, rgb=(24, 24, 32)) -> bytes:
    def chunk(tag: bytes, data: bytes) -> bytes:
        c = struct.pack(">I", len(data)) + tag + data
        return c + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    raw = b"".join(b"\x00" + bytes(rgb) * width for _ in range(height))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr)
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


def main() -> None:
    assets = ROOT / "ios/Runner/Assets.xcassets"
    for contents in assets.rglob("Contents.json"):
        data = json.loads(contents.read_text())
        for image in data.get("images", []):
            filename = image.get("filename")
            if not filename:
                continue
            size = image.get("size", "1024x1024")
            scale = int(str(image.get("scale", "1x")).rstrip("x") or 1)
            try:
                w, h = (float(x) for x in size.split("x"))
            except ValueError:
                w = h = 1024
            px_w, px_h = max(1, int(w * scale)), max(1, int(h * scale))
            out = contents.parent / filename
            if not out.exists():
                out.write_bytes(png(px_w, px_h))
                print("generated", out.relative_to(ROOT), px_w, px_h)


if __name__ == "__main__":
    main()
