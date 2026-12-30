#!/usr/bin/env python3
"""生成 appcast.json 的 Ed25519 签名原文（与 AppcastFeed.signingPayload(signingTag:) 逐字节一致）。

协议（v1）：
    第一行：<signingTag>\\n
    之后按固定顺序输出每个字段：「UTF-8 字节数:值\\n」
    顺序：version, minOS(缺失按空串), zipURL, sha256, notes,
          zipMirrors 数量, 各 mirror URL,
          history 数量, 每条 history 的 version 与 notes
    signature 字段本身不参与签名。

用法：
    python3 scripts/appcast-payload.py <appcast.json> <signing-tag> [输出文件]
    # 不给输出文件则原始字节写到 stdout；随后可用 scripts/appcast-sign.swift 签名：
    #   swift scripts/appcast-sign.swift sign <private-key-file> <payload-file>

发版脚本（生成 appcast.json 的地方）必须先把字段值规整成最终写入 JSON 的形式：
version / minOS / zipURL / sha256 / notes 为字符串，zipMirrors 为字符串数组（缺省 []），
history 为 [{"version": ..., "notes": ...}]（缺省 []）。
"""
import json
import sys


def field(value) -> bytes:
    data = str(value).encode("utf-8")
    return f"{len(data)}:".encode("utf-8") + data + b"\n"


def signing_payload(doc: dict, signing_tag: str) -> bytes:
    parts = [f"{signing_tag}\n".encode("utf-8")]
    parts.append(field(doc.get("version", "")))
    parts.append(field(doc.get("minOS", "") or ""))
    parts.append(field(doc.get("zipURL", "")))
    parts.append(field(doc.get("sha256", "")))
    parts.append(field(doc.get("notes", "") or ""))
    mirrors = doc.get("zipMirrors") or []
    parts.append(field(len(mirrors)))
    for mirror in mirrors:
        parts.append(field(mirror))
    history = doc.get("history") or []
    parts.append(field(len(history)))
    for entry in history:
        parts.append(field(entry.get("version", "")))
        parts.append(field(entry.get("notes", "")))
    return b"".join(parts)


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    path, tag = sys.argv[1], sys.argv[2]
    with open(path, encoding="utf-8") as fh:
        doc = json.load(fh)
    payload = signing_payload(doc, tag)
    if len(sys.argv) >= 4:
        with open(sys.argv[3], "wb") as fh:
            fh.write(payload)
    else:
        sys.stdout.buffer.write(payload)
    return 0


if __name__ == "__main__":
    sys.exit(main())
