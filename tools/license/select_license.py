#!/usr/bin/env python3
"""Offline deployment helper: select a signed grant, never mint a new one."""
from __future__ import annotations

import argparse
import getpass
import json
import os
from pathlib import Path

from license_delivery import (
    LicenseDeliveryError, _embedded_public_keys, _expected_authorized_hashes,
    _normalize_sn, _parse_json_bytes, mixed_hash_sets, open_signed_grant,
)


def select_grant(raw: bytes, serial: str, repo: Path) -> bytes:
    sn = _normalize_sn(serial)
    if not sn:
        raise LicenseDeliveryError("缺少设备 SN")
    keys = sorted(next(iter(_embedded_public_keys(repo).values())))
    envelope = _parse_json_bytes(raw, "license")
    claims, _ = open_signed_grant(envelope, keys)
    base, extra = mixed_hash_sets(claims, keys)
    fingerprint = _expected_authorized_hashes([sn]).pop()
    if fingerprint in base:
        return raw
    if fingerprint in extra:
        # Only serialize the envelope. Its exact signed payload bytes are preserved.
        return (json.dumps(claims["asrOnlyGrant"], indent=2) + "\n").encode("utf-8")
    raise LicenseDeliveryError("设备不在签名授权清单中")


def main() -> None:
    parser = argparse.ArgumentParser(description="按本机 SN 选取已签名的离线授权，不会签发或修改权限。")
    parser.add_argument("--license", type=Path, required=True, help="解压出的分组授权文件")
    parser.add_argument("--out", type=Path, required=True, help="新文件路径；不会覆盖已有文件")
    args = parser.parse_args()
    try:
        selected = select_grant(args.license.read_bytes(), getpass.getpass("终端 SN（不回显）："),
                                Path(__file__).resolve().parents[2])
        with os.fdopen(os.open(args.out, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as stream:
            stream.write(selected)
    except (OSError, LicenseDeliveryError, EOFError) as exc:
        parser.exit(1, f"选取失败：{exc}\n")
    print("已选取本机授权，仍须由 SDK 完成签名、设备绑定与能力校验。")


if __name__ == "__main__":
    main()
