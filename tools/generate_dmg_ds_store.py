#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Deterministic pure-Python macOS `.DS_Store` generator for styled Trove DMGs.

Zero third-party dependencies (Python 3.10+ stdlib only) and zero Finder / WindowServer /
AppleScript dependency, so headless CI runners produce the exact same 660x400 styled DMG
window layout (background image, icon positions, 128pt icon size, hidden chrome) as desktop builds.

Usage:
    python3 -X utf8 tools/generate_dmg_ds_store.py \\
        --out /path/to/stage/.DS_Store \\
        --volume-name "Trove 1.0.0" \\
        --background-rel ".background/background.png"

    python3 -X utf8 tools/generate_dmg_ds_store.py --self-test
"""

from __future__ import annotations

import argparse
import plistlib
import struct
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class DSStoreRecord:
    filename: str
    code: bytes       # 4-byte ASCII FourCC (e.g. b"Iloc", b"bwsp", b"icvp", b"vstl")
    data_type: bytes  # 4-byte ASCII type (e.g. b"blob", b"type", b"long", b"bool")
    payload: bytes

    def sort_key(self) -> tuple[str, bytes]:
        return (self.filename.lower(), self.code)

    def encode(self) -> bytes:
        utf16 = self.filename.encode("utf-16-be")
        out = bytearray()
        out.extend(struct.pack(">I", len(utf16) // 2))
        out.extend(utf16)
        out.extend(self.code)
        out.extend(self.data_type)
        if self.data_type == b"blob":
            out.extend(struct.pack(">I", len(self.payload)))
            out.extend(self.payload)
        elif self.data_type in (b"type", b"long", b"shor", b"bool"):
            out.extend(self.payload)
        else:
            raise ValueError(f"Unsupported DS_Store data type: {self.data_type!r}")
        return bytes(out)


def _encode_pascal(text: str, max_len: int) -> bytes:
    raw = text.encode("mac_roman", errors="replace")[:max_len]
    return bytes([len(raw)]) + raw + b"\x00" * (max_len - len(raw))


def _alias_tag(tag_id: int, data: bytes) -> bytes:
    pad = b"\x00" if (len(data) & 1) else b""
    return struct.pack(">hH", tag_id, len(data)) + data + pad


def build_macos_alias_v2(volume_name: str, rel_posix_path: str) -> bytes:
    """Build a standard macOS Alias Manager v2 record pointing to `<volume>/<rel_posix_path>`."""
    rel = rel_posix_path.strip("/")
    parts = [p for p in rel.split("/") if p]
    if not parts:
        raise ValueError("rel_posix_path must not be empty")
    filename = parts[-1]
    parent_folder = parts[-2] if len(parts) >= 2 else volume_name
    carbon_path = ":".join([volume_name] + parts)

    # 150-byte Alias v2 header (total record size patched at offset 4..6)
    header = bytearray()
    header.extend(b"\x00\x00\x00\x00")          # appinfo (4)
    header.extend(struct.pack(">H", 0))         # recsize placeholder (2)
    header.extend(struct.pack(">H", 2))         # version = 2 (2)
    header.extend(struct.pack(">H", 0))         # kind = 0 (file) (2)
    header.extend(_encode_pascal(volume_name, 27))   # volname (28)
    header.extend(struct.pack(">I", 0))         # voldate (4)
    header.extend(b"H+")                        # fstype HFS+ (2)
    header.extend(struct.pack(">H", 5))         # disktype = other/disk image (2)
    header.extend(struct.pack(">I", 0))         # folder_cnid (4)
    header.extend(_encode_pascal(filename, 63)) # filename (64)
    header.extend(struct.pack(">I", 0))         # target_cnid (4)
    header.extend(struct.pack(">I", 0))         # target_date (4)
    header.extend(b"\x00\x00\x00\x00")          # creator (4)
    header.extend(b"\x00\x00\x00\x00")          # ftype (4)
    header.extend(struct.pack(">hh", -1, -1))   # nlvl_from, nlvl_to (4)
    header.extend(struct.pack(">I", 0x00000D02))# volattrs (4)
    header.extend(struct.pack(">H", 0))         # volfsid (2)
    header.extend(b"\x00" * 10)                 # reserved (10)
    assert len(header) == 150, f"Unexpected alias header len: {len(header)}"

    # Variable-length tagged records
    tags = bytearray()
    tags.extend(_alias_tag(0, parent_folder.encode("mac_roman", errors="replace")))
    tags.extend(_alias_tag(2, carbon_path.encode("utf-8")))
    fn_utf16 = filename.encode("utf-16-be")
    tags.extend(_alias_tag(14, struct.pack(">H", len(fn_utf16) // 2) + fn_utf16))
    vol_utf16 = volume_name.encode("utf-16-be")
    tags.extend(_alias_tag(15, struct.pack(">H", len(vol_utf16) // 2) + vol_utf16))
    tags.extend(_alias_tag(18, rel.encode("utf-8")))
    tags.extend(_alias_tag(19, f"/Volumes/{volume_name}".encode("utf-8")))
    tags.extend(struct.pack(">hH", -1, 0))      # end-of-tags sentinel

    blob = header + tags
    struct.pack_into(">H", blob, 4, len(blob))
    return bytes(blob)


def encode_iloc(x: int, y: int) -> bytes:
    """Encode a 16-byte Finder `Iloc` blob (x, y coordinates + standard sentinel trailer)."""
    return struct.pack(">IIHHH H", x, y, 0xFFFF, 0xFFFF, 0xFFFF, 0x0000)


def build_dmg_records(
    volume_name: str,
    window_x: int = 200,
    window_y: int = 140,
    window_width: int = 660,
    window_height: int = 400,
    icon_size: float = 128.0,
    text_size: float = 13.0,
    app_name: str = "Trove.app",
    app_pos: tuple[int, int] = (175, 195),
    applications_pos: tuple[int, int] = (485, 195),
    background_rel: str | None = ".background/background.png",
) -> list[DSStoreRecord]:
    bwsp_dict = {
        "ContainerShowSidebar": False,
        "ShowPathbar": False,
        "ShowSidebar": False,
        "ShowStatusBar": False,
        "ShowTabView": False,
        "ShowToolbar": False,
        "SidebarWidth": 0,
        "WindowBounds": f"{{{{{window_x}, {window_y}}}, {{{window_width}, {window_height}}}}}",
    }
    bwsp_blob = plistlib.dumps(bwsp_dict, fmt=plistlib.FMT_BINARY)

    icvp_dict: dict[str, object] = {
        "arrangeBy": "none",
        "backgroundColorBlue": 0.9882352948188782,
        "backgroundColorGreen": 0.9764705896377563,
        "backgroundColorRed": 0.9725490212440491,
        "backgroundType": 1,
        "gridOffsetX": 0.0,
        "gridOffsetY": 0.0,
        "gridSpacing": 100.0,
        "iconSize": float(icon_size),
        "labelOnBottom": True,
        "showIconPreview": True,
        "showItemInfo": False,
        "textSize": float(text_size),
        "viewOptionsVersion": 1,
    }
    if background_rel:
        icvp_dict["backgroundType"] = 2
        icvp_dict["backgroundImageAlias"] = build_macos_alias_v2(volume_name, background_rel)
    icvp_blob = plistlib.dumps(icvp_dict, fmt=plistlib.FMT_BINARY)

    records = [
        DSStoreRecord(".", b"bwsp", b"blob", bwsp_blob),
        DSStoreRecord(".", b"icvp", b"blob", icvp_blob),
        DSStoreRecord(".", b"vstl", b"type", b"icnv"),
        DSStoreRecord(app_name, b"Iloc", b"blob", encode_iloc(app_pos[0], app_pos[1])),
        DSStoreRecord("Applications", b"Iloc", b"blob", encode_iloc(applications_pos[0], applications_pos[1])),
        # Park auxiliary hidden items cleanly off-canvas if Finder ever reveals dotfiles
        DSStoreRecord(".background", b"Iloc", b"blob", encode_iloc(175, window_height + 160)),
        DSStoreRecord(".VolumeIcon.icns", b"Iloc", b"blob", encode_iloc(485, window_height + 160)),
    ]
    records.sort(key=lambda r: r.sort_key())
    return records


def serialize_ds_store(records: list[DSStoreRecord]) -> bytes:
    """Serialize sorted DSStoreRecord items into a valid macOS Bud1 buddy-allocated `.DS_Store`."""
    sorted_recs = sorted(records, key=lambda r: r.sort_key())

    # 1. Build B-Tree leaf node (P=0, count=N, followed by encoded records)
    leaf_body = bytearray()
    leaf_body.extend(struct.pack(">II", 0, len(sorted_recs)))
    for rec in sorted_recs:
        leaf_body.extend(rec.encode())

    # Choose power-of-2 page size >= 4096 that fits the leaf node cleanly
    leaf_width = 12  # 4096 bytes
    while (1 << leaf_width) < len(leaf_body):
        leaf_width += 1
    leaf_size = 1 << leaf_width
    leaf_block = bytes(leaf_body) + b"\x00" * (leaf_size - len(leaf_body))

    # 2. Buddy allocator layout (all offsets relative to file byte 4):
    #    [0, 32)             : Bud1 32-byte header (width 5, reserved)
    #    [32, 64)            : Block 1 = DSDB superblock (width 5, size 32)
    #    [64, 2048)          : Free buddy blocks at widths 6, 7, 8, 9, 10
    #    [2048, 4096)        : Block 0 = Root bookkeeping block (width 11, size 2048)
    #    [4096, 4096+leaf)   : wait - to keep leaf naturally aligned to leaf_size, place leaf at leaf_size!
    root_width = 11
    root_size = 1 << root_width  # 2048
    root_off = 2048              # aligned to 2048
    dsdb_width = 5
    dsdb_off = 32                # aligned to 32
    leaf_off = leaf_size         # naturally aligned to leaf_size (>= 4096)
    heap_size = leaf_off + leaf_size

    free_lists: list[list[int]] = [[] for _ in range(32)]
    # Free regions in [64, 2048): widths 6..10
    for w in range(6, root_width):
        free_lists[w].append(1 << w)
    # If leaf_size > 4096, free regions between 4096 and leaf_off: widths 12..(leaf_width-1)
    for w in range(12, leaf_width):
        free_lists[w].append(1 << w)

    # 3. Block 1: DSDB superblock (20 bytes padded to 32)
    dsdb_body = struct.pack(">IIIII", 2, 0, len(sorted_recs), 1, leaf_size)
    dsdb_block = dsdb_body + b"\x00" * (32 - len(dsdb_body))

    # 4. Block 0: Root bookkeeping block (padded to 2048)
    block_addrs = [
        root_off | root_width,
        dsdb_off | dsdb_width,
        leaf_off | leaf_width,
    ]
    root_body = bytearray()
    root_body.extend(struct.pack(">II", len(block_addrs), 0))
    for addr in block_addrs:
        root_body.extend(struct.pack(">I", addr))
    root_body.extend(b"\x00" * ((256 - len(block_addrs)) * 4))
    # Table of Contents: 1 entry ("DSDB" -> block 1)
    root_body.extend(struct.pack(">I", 1))
    root_body.extend(struct.pack(">B", 4) + b"DSDB" + struct.pack(">I", 1))
    # 32 free lists
    for w in range(32):
        fl = free_lists[w]
        root_body.extend(struct.pack(">I", len(fl)))
        for off in fl:
            root_body.extend(struct.pack(">I", off))
    if len(root_body) > root_size:
        raise RuntimeError(f"Root bookkeeping block overflow: {len(root_body)} > {root_size}")
    root_block = bytes(root_body) + b"\x00" * (root_size - len(root_body))

    # 5. Assemble complete file: 4-byte alignment prefix + buddy heap
    heap = bytearray(heap_size)
    # 32-byte Bud1 header at heap[0:32]
    bud_hdr = b"Bud1" + struct.pack(">III", root_off, root_size, root_off) + (b"\x00" * 16)
    heap[0:32] = bud_hdr
    heap[dsdb_off : dsdb_off + 32] = dsdb_block
    heap[root_off : root_off + root_size] = root_block
    heap[leaf_off : leaf_off + leaf_size] = leaf_block

    return struct.pack(">I", 1) + bytes(heap)


def parse_and_verify_ds_store(raw: bytes) -> dict[tuple[str, str], object]:
    """Minimal round-trip verifier that parses Bud1 -> Root -> DSDB -> B-Tree leaf records."""
    if len(raw) < 36:
        raise ValueError("File shorter than 36-byte DS_Store header")
    align = struct.unpack_from(">I", raw, 0)[0]
    if align != 1 or raw[4:8] != b"Bud1":
        raise ValueError(f"Invalid DS_Store magic: align={align}, magic={raw[4:8]!r}")
    root_off, root_size, root_off2 = struct.unpack_from(">III", raw, 8)
    if root_off != root_off2:
        raise ValueError("Mismatched Bud1 root offsets")

    heap = raw[4:]
    if root_off + root_size > len(heap):
        raise ValueError("Root block out of bounds")

    root = heap[root_off : root_off + root_size]
    block_count, _ = struct.unpack_from(">II", root, 0)
    if block_count < 3:
        raise ValueError(f"Expected >= 3 blocks, got {block_count}")

    addrs = [struct.unpack_from(">I", root, 8 + i * 4)[0] for i in range(block_count)]
    padded_slots = ((block_count + 255) // 256) * 256
    pos = 8 + padded_slots * 4

    toc_count = struct.unpack_from(">I", root, pos)[0]
    pos += 4
    toc: dict[str, int] = {}
    for _ in range(toc_count):
        nlen = root[pos]
        pos += 1
        name = root[pos : pos + nlen].decode("ascii")
        pos += nlen
        bnum = struct.unpack_from(">I", root, pos)[0]
        pos += 4
        toc[name] = bnum

    if "DSDB" not in toc:
        raise ValueError("TOC missing DSDB superblock entry")

    def read_block(bnum: int) -> bytes:
        addr = addrs[bnum]
        w = addr & 0x1F
        off = addr & ~0x1F
        sz = 1 << w
        if off + sz > len(heap):
            raise ValueError(f"Block {bnum} out of bounds")
        return heap[off : off + sz]

    dsdb = read_block(toc["DSDB"])
    root_node_block, internal_levels, rec_count, node_count, page_size = struct.unpack_from(">IIIII", dsdb, 0)
    if internal_levels != 0 or node_count != 1 or page_size < 4096:
        raise ValueError(f"Unexpected DSDB header: levels={internal_levels}, nodes={node_count}, page={page_size}")

    leaf = read_block(root_node_block)
    child_mode, count = struct.unpack_from(">II", leaf, 0)
    if child_mode != 0 or count != rec_count:
        raise ValueError(f"Leaf mismatch: child_mode={child_mode}, count={count}, rec_count={rec_count}")

    parsed: dict[tuple[str, str], object] = {}
    cursor = 8
    prev_key: tuple[str, bytes] | None = None
    for _ in range(count):
        ulen = struct.unpack_from(">I", leaf, cursor)[0]
        cursor += 4
        fname = leaf[cursor : cursor + ulen * 2].decode("utf-16-be")
        cursor += ulen * 2
        code = leaf[cursor : cursor + 4]
        cursor += 4
        dtype = leaf[cursor : cursor + 4]
        cursor += 4

        cur_key = (fname.lower(), code)
        if prev_key is not None and cur_key < prev_key:
            raise ValueError(f"B-Tree records out of order: {prev_key!r} > {cur_key!r}")
        prev_key = cur_key

        if dtype == b"blob":
            blen = struct.unpack_from(">I", leaf, cursor)[0]
            cursor += 4
            val: object = leaf[cursor : cursor + blen]
            cursor += blen
        elif dtype == b"type":
            val = leaf[cursor : cursor + 4].decode("ascii")
            cursor += 4
        elif dtype in (b"long", b"shor"):
            val = struct.unpack_from(">I", leaf, cursor)[0]
            cursor += 4
        elif dtype == b"bool":
            val = leaf[cursor] != 0
            cursor += 1
        else:
            raise ValueError(f"Unsupported type during parse: {dtype!r}")
        parsed[(fname, code.decode("ascii"))] = val

    return parsed


def _run_self_test() -> int:
    records = build_dmg_records(
        volume_name="Trove 1.0.0",
        background_rel=".background/background.png",
    )
    raw = serialize_ds_store(records)
    parsed = parse_and_verify_ds_store(raw)

    assert parsed[(".", "vstl")] == "icnv"
    bwsp = plistlib.loads(parsed[(".", "bwsp")])  # type: ignore[arg-type]
    assert bwsp["WindowBounds"] == "{{200, 140}, {660, 400}}"
    assert bwsp["ShowToolbar"] is False
    assert bwsp["ShowStatusBar"] is False
    assert bwsp["ShowSidebar"] is False

    icvp = plistlib.loads(parsed[(".", "icvp")])  # type: ignore[arg-type]
    assert icvp["iconSize"] == 128.0
    assert icvp["textSize"] == 13.0
    assert icvp["backgroundType"] == 2
    alias = icvp["backgroundImageAlias"]
    assert isinstance(alias, bytes) and len(alias) > 150
    assert struct.unpack_from(">H", alias, 4)[0] == len(alias)
    assert struct.unpack_from(">H", alias, 6)[0] == 2
    assert b".background/background.png" in alias

    app_x, app_y = struct.unpack_from(">II", parsed[("Trove.app", "Iloc")], 0)  # type: ignore[arg-type]
    apps_x, apps_y = struct.unpack_from(">II", parsed[("Applications", "Iloc")], 0)  # type: ignore[arg-type]
    assert (app_x, app_y) == (175, 195)
    assert (apps_x, apps_y) == (485, 195)

    with tempfile.TemporaryDirectory() as td:
        out_file = Path(td) / ".DS_Store"
        out_file.write_bytes(raw)
        assert out_file.read_bytes() == raw

    print(f"[PASS] generate_dmg_ds_store self-test passed ({len(raw)} bytes, {len(parsed)} records, Bud1/DSDB/Alias v2 verified)")
    return 0


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="Deterministic pure-Python macOS .DS_Store generator for Trove DMGs")
    ap.add_argument("--out", help="Destination .DS_Store file path")
    ap.add_argument("--volume-name", default="Trove", help="Mounted DMG volume name (e.g. 'Trove 1.0.0')")
    ap.add_argument("--app-name", default="Trove.app", help="Application bundle name inside DMG")
    ap.add_argument("--background-rel", default=".background/background.png", help="Relative POSIX path to DMG background image (empty to disable)")
    ap.add_argument("--window-width", type=int, default=660)
    ap.add_argument("--window-height", type=int, default=400)
    ap.add_argument("--icon-size", type=float, default=128.0)
    ap.add_argument("--text-size", type=float, default=13.0)
    ap.add_argument("--app-x", type=int, default=175)
    ap.add_argument("--app-y", type=int, default=195)
    ap.add_argument("--applications-x", type=int, default=485)
    ap.add_argument("--applications-y", type=int, default=195)
    ap.add_argument("--self-test", action="store_true", help="Run round-trip Bud1/B-Tree/Alias v2 self-test")
    args = ap.parse_args(argv[1:])

    if args.self_test:
        return _run_self_test()

    if not args.out:
        ap.error("--out is required unless --self-test is specified")

    bg_rel = args.background_rel.strip() or None
    records = build_dmg_records(
        volume_name=args.volume_name,
        window_width=args.window_width,
        window_height=args.window_height,
        icon_size=args.icon_size,
        text_size=args.text_size,
        app_name=args.app_name,
        app_pos=(args.app_x, args.app_y),
        applications_pos=(args.applications_x, args.applications_y),
        background_rel=bg_rel,
    )
    raw = serialize_ds_store(records)
    # Self-verify before writing so a malformed .DS_Store is never shipped
    parse_and_verify_ds_store(raw)

    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(raw)
    print(f"==> [DMG] 已通过纯 Python 生成确定性 .DS_Store ({len(raw)} bytes, volume={args.volume_name!r})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
