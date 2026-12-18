#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Bundle packaging helper subcommands for tools/build_native_mac_app.sh (pure Python 3.10+ stdlib).

Subcommands:
  render-icloud-entitlements  Expand $(TeamIdentifierPrefix) / $(AppIdentifierPrefix) from profile or env.
  recompress-icns             Losslessly recompress embedded PNG chunks in an .icns via zlib level 9.
  render-info-plist           Render Info.plist from native/TroveMac/Resources/Info.plist.template.
  patch-update-plist          Inject TroveAppcastURL and pinned TroveUpdatePublicKey(s) into Info.plist.
  hash-extension-dir          Compute deterministic 16-hex SHA-256 fingerprint of extension/.
  extract-wall-shader         Extract kMetalWallShaderSource from MetalWallShaders.swift for xcrun metal.
"""

from __future__ import annotations

import argparse
import hashlib
import pathlib
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import zlib
from xml.sax.saxutils import escape as xml_escape

_PNG_KEEP_CHUNKS = {b"IHDR", b"PLTE", b"tRNS", b"sRGB", b"gAMA", b"cHRM", b"iCCP", b"IEND"}
_PNG_SIG = b"\x89PNG\r\n\x1a\n"
_PEM_RE = re.compile(r"-----BEGIN [^-]+-----.*?-----END [^-]+-----", re.S)


def cmd_render_icloud_entitlements(args: argparse.Namespace) -> int:
    tpl_path = pathlib.Path(args.template)
    prof_path = args.profile or ""
    out_path = pathlib.Path(args.out)
    env_team = (args.team_id or "").strip().rstrip(".")
    prof_team = ""

    if prof_path:
        pp = pathlib.Path(prof_path)
        if not pp.is_file():
            sys.exit(f"Error: provisioning profile 不存在：{prof_path}")
        raw_bytes = None
        cms_err = ""
        if shutil.which("security"):
            p = subprocess.run(["security", "cms", "-D", "-i", str(pp)], capture_output=True)
            if p.returncode == 0 and p.stdout:
                raw_bytes = p.stdout
            else:
                cms_err = (p.stderr or b"").decode("utf-8", "replace").strip() or str(p.returncode)
        if raw_bytes is None:
            # Fallback: extract embedded XML plist block if profile is an unsigned XML test fixture
            raw = pp.read_bytes()
            s_idx, e_idx = raw.find(b"<?xml"), raw.rfind(b"</plist>")
            if s_idx >= 0 and e_idx > s_idx:
                raw_bytes = raw[s_idx : e_idx + len(b"</plist>")]
            elif cms_err and not env_team:
                sys.exit(f"Error: security cms -D 解析描述文件失败：{cms_err}")
        if raw_bytes:
            try:
                doc = plistlib.loads(raw_bytes)
            except Exception as exc:
                if not env_team:
                    sys.exit(f"Error: 无法解析描述文件 plist：{exc}")
                doc = {}
            ent = doc.get("Entitlements") if isinstance(doc, dict) else None
            if isinstance(ent, dict) and isinstance(ent.get("com.apple.developer.team-identifier"), str):
                prof_team = ent["com.apple.developer.team-identifier"].strip().rstrip(".")
            if not prof_team and isinstance(doc, dict):
                for key in ("TeamIdentifier", "ApplicationIdentifierPrefix"):
                    val = doc.get(key)
                    if isinstance(val, list) and val and isinstance(val[0], str) and val[0].strip():
                        prof_team = val[0].strip().rstrip(".")
                        break

    if prof_team and env_team and prof_team != env_team:
        sys.exit(
            f"Error: TROVE_TEAM_ID ({env_team}) 与描述文件 Team ID ({prof_team}) 不一致，拒绝签名以防 AMFI SIGKILL"
        )

    team_id = prof_team or env_team
    if not team_id:
        sys.exit(
            "Error: 无法从 embedded.provisionprofile 或 TROVE_TEAM_ID 提取 Team ID，拒绝使用未展开的 $(TeamIdentifierPrefix)"
        )
    if not re.fullmatch(r"[A-Za-z0-9]{4,32}", team_id):
        sys.exit(f"Error: 非法 Team ID 格式：{team_id!r}（仅允许字母与数字）")

    prefix = f"{team_id}."
    tpl_text = tpl_path.read_text(encoding="utf-8")
    # Strip template comments so the rendered plist has zero literal "$(" anywhere
    tpl_clean = re.sub(r"<!--.*?-->\s*", "", tpl_text, flags=re.S)
    rendered = tpl_clean.replace("$(TeamIdentifierPrefix)", prefix).replace("$(AppIdentifierPrefix)", prefix)

    if "$(" in rendered:
        sys.exit("Error: 渲染后的 iCloud entitlements 仍残留未展开宏 '$('，已中止签名")

    parsed = plistlib.loads(rendered.encode("utf-8"))
    kv = parsed.get("com.apple.developer.ubiquity-kvstore-identifier")
    expected_kv = f"{prefix}com.trove.native"
    if kv != expected_kv:
        sys.exit(f"Error: 渲染后 ubiquity-kvstore-identifier={kv!r} != {expected_kv!r}")

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(rendered, encoding="utf-8")
    return 0


def _recompress_png_chunk(png: bytes) -> bytes:
    if len(png) < 16 or png[:8] != _PNG_SIG:
        return png
    off, chunks, idat = 8, [], bytearray()
    while off + 8 <= len(png):
        ln, ct = struct.unpack(">I", png[off : off + 4])[0], png[off + 4 : off + 8]
        end = off + 8 + ln
        if end + 4 > len(png):
            return png
        cd, off = png[off + 8 : end], end + 4
        if ct == b"IDAT":
            idat.extend(cd)
        elif ct in _PNG_KEEP_CHUNKS:
            chunks.append((ct, cd))
    if not idat or not any(ct == b"IEND" for ct, _ in chunks):
        return png
    best = zlib.compress(zlib.decompress(bytes(idat)), 9)
    out = bytearray(_PNG_SIG)
    for ct, cd in chunks:
        if ct == b"IEND":
            out.extend(
                struct.pack(">I", len(best))
                + b"IDAT"
                + best
                + struct.pack(">I", zlib.crc32(b"IDAT" + best) & 0xFFFFFFFF)
            )
        out.extend(
            struct.pack(">I", len(cd))
            + ct
            + cd
            + struct.pack(">I", zlib.crc32(ct + cd) & 0xFFFFFFFF)
        )
    return bytes(out) if len(out) < len(png) else png


def cmd_recompress_icns(args: argparse.Namespace) -> int:
    p = pathlib.Path(args.icns)
    if not p.is_file():
        return 0
    src = p.read_bytes()
    if len(src) < 8 or src[:4] != b"icns":
        return 0
    out, off, changed = bytearray(b"icns\x00\x00\x00\x00"), 8, False
    while off + 8 <= len(src):
        tag, sz = src[off : off + 4], struct.unpack(">I", src[off + 4 : off + 8])[0]
        if sz < 8 or off + sz > len(src):
            return 0
        body = src[off + 8 : off + sz]
        if body[:8] == _PNG_SIG:
            rc = _recompress_png_chunk(body)
            if len(rc) < len(body):
                body, changed = rc, True
        out.extend(tag + struct.pack(">I", 8 + len(body)) + body)
        off += sz
    if changed and len(out) < len(src):
        out[4:8] = struct.pack(">I", len(out))
        p.write_bytes(bytes(out))
    return 0


def cmd_render_info_plist(args: argparse.Namespace) -> int:
    tpl_path = pathlib.Path(args.template)
    if not tpl_path.is_file():
        sys.exit(f"Error: 缺少 Info.plist 模板：{tpl_path}")
    text = tpl_path.read_text(encoding="utf-8")
    replacements = {
        "__TROVE_VERSION__": xml_escape(args.version),
        "__TROVE_BUILD_VERSION__": xml_escape(args.build_version),
        "__TROVE_MIN_OS__": xml_escape(args.min_os),
    }
    for token, value in replacements.items():
        if token not in text:
            sys.exit(f"Error: Info.plist 模板缺少占位符 {token}：{tpl_path}")
        text = text.replace(token, value)
    leftover = re.findall(r"__TROVE_[A-Z0-9_]+__", text)
    if leftover:
        sys.exit(f"Error: 渲染后的 Info.plist 存在未替换占位符：{leftover}")
    # Validate well-formed plist XML via Python stdlib (Linux-safe)
    plistlib.loads(text.encode("utf-8"))
    out_path = pathlib.Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(text, encoding="utf-8")
    return 0


def _extract_pem_keys(raw_spec: str) -> list[str]:
    spec = (raw_spec or "").strip()
    if not spec:
        return []
    out: list[str] = []
    for part in spec.split("||"):
        item = part.strip()
        if not item:
            continue
        fp = pathlib.Path(item)
        text = fp.read_text(encoding="utf-8").strip() if fp.is_file() else item
        blocks = [m.group(0).strip() for m in _PEM_RE.finditer(text)]
        if blocks:
            out.extend(blocks)
        elif text:
            out.append(text)
    return out


def cmd_patch_update_plist(args: argparse.Namespace) -> int:
    p = pathlib.Path(args.plist)
    with p.open("rb") as f:
        doc = plistlib.load(f)

    appcast_url = (args.appcast_url or "").strip()
    if appcast_url:
        low = appcast_url.lower()
        if "github.com/trove-app/trove/" in low:
            sys.exit(f"Error: 拒绝写入占位更新地址 TROVE_APPCAST_URL={appcast_url!r}")
        if not (
            low.startswith("https://")
            or low.startswith("http://127.0.0.1")
            or low.startswith("http://localhost")
        ):
            sys.exit(f"Error: TROVE_APPCAST_URL 必须使用 https://（或本机回环测试地址）：{appcast_url!r}")
        doc["TroveAppcastURL"] = appcast_url

    pinned_keys: list[str] = []
    for src in (args.pubkey or "", args.pubkey_backup or "", args.pubkeys or ""):
        for k in _extract_pem_keys(src):
            if k not in pinned_keys:
                pinned_keys.append(k)

    if pinned_keys:
        doc["TroveUpdatePublicKey"] = pinned_keys[0]
        doc["TroveUpdatePublicKeys"] = pinned_keys

    with p.open("wb") as f:
        plistlib.dump(doc, f, fmt=plistlib.FMT_XML, sort_keys=False)
    return 0


def cmd_hash_extension_dir(args: argparse.Namespace) -> int:
    root = pathlib.Path(args.dir)
    if not root.is_dir():
        return 1
    h = hashlib.sha256()
    for p in sorted(root.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(root).as_posix()
        if rel == "README.md" or p.name == ".DS_Store" or "__MACOSX" in p.parts:
            continue
        h.update(rel.encode("utf-8") + b"\0")
        h.update(p.read_bytes() + b"\0")
    print(h.hexdigest()[:16])
    return 0


def cmd_extract_wall_shader(args: argparse.Namespace) -> int:
    src = pathlib.Path(args.swift).read_text(encoding="utf-8")
    m = re.search(r'let\s+kMetalWallShaderSource\s*=\s*"""\n(.*?)\n"""', src, re.S)
    if not m:
        return 1
    out_path = pathlib.Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(m.group(1) + "\n", encoding="utf-8", newline="\n")
    return 0


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="Trove macOS app bundle helper utilities")
    sub = ap.add_subparsers(dest="command", required=True)

    p_ent = sub.add_parser("render-icloud-entitlements")
    p_ent.add_argument("--template", required=True)
    p_ent.add_argument("--profile", default="")
    p_ent.add_argument("--out", required=True)
    p_ent.add_argument("--team-id", default="")
    p_ent.set_defaults(func=cmd_render_icloud_entitlements)

    p_icns = sub.add_parser("recompress-icns")
    p_icns.add_argument("icns")
    p_icns.set_defaults(func=cmd_recompress_icns)

    p_info = sub.add_parser("render-info-plist")
    p_info.add_argument("--template", required=True)
    p_info.add_argument("--out", required=True)
    p_info.add_argument("--version", required=True)
    p_info.add_argument("--build-version", required=True)
    p_info.add_argument("--min-os", required=True)
    p_info.set_defaults(func=cmd_render_info_plist)

    p_upd = sub.add_parser("patch-update-plist")
    p_upd.add_argument("--plist", required=True)
    p_upd.add_argument("--appcast-url", default="")
    p_upd.add_argument("--pubkey", default="")
    p_upd.add_argument("--pubkey-backup", default="")
    p_upd.add_argument("--pubkeys", default="")
    p_upd.set_defaults(func=cmd_patch_update_plist)

    p_ext = sub.add_parser("hash-extension-dir")
    p_ext.add_argument("dir")
    p_ext.set_defaults(func=cmd_hash_extension_dir)

    p_sh = sub.add_parser("extract-wall-shader")
    p_sh.add_argument("--swift", required=True)
    p_sh.add_argument("--out", required=True)
    p_sh.set_defaults(func=cmd_extract_wall_shader)

    args = ap.parse_args(argv[1:])
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
