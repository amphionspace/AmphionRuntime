#!/usr/bin/env python3
"""打包交付给客户内网的离线额度证书签发点工具包（只包含客户端所需文件，不含我方签发与测试脚本）。"""
from __future__ import annotations

import argparse
import hashlib
import io
import sys
import zipfile
from pathlib import Path
from typing import Dict

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[2]
sys.path.insert(0, str(HERE.parent))

import license_delivery as ld  # noqa: E402


def _sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _site_requirements(repo: Path) -> bytes:
    lines = (repo / "tools/license/requirements.txt").read_text(encoding="utf-8").splitlines()
    kept = [line for line in lines if line.strip() and not line.strip().startswith("openpyxl")]
    if not kept:
        raise RuntimeError("requirements.txt does not contain cryptography dependency")
    return ("\n".join(kept) + "\n").encode("utf-8")


def build_site_issuer_package(repo: Path, out_zip: Path, *, package_name: str = "amphion-quota-site-issuer") -> Dict[str, object]:
    """构建客户签发点工具交付压缩包并返回清单摘要。"""
    # _embedded_public_keys already verifies all four SDK targets match and refuse test_trust_keys.json keys.
    embedded = next(iter(ld._embedded_public_keys(repo).values()))
    if not embedded:
        raise RuntimeError("SDK embedded trust set is empty")

    roots = sorted(embedded)
    trusted_roots_txt = (
        "# 4Hz 端侧 SDK 内置根公钥（X.509 SubjectPublicKeyInfo DER, Base64）\n"
        "# 与 Android / 鸿蒙 ASR & TTS 正式 SDK 内置信任集一致。\n"
        + "\n".join(roots) + "\n"
    )
    quota_dir = repo / "tools/license/quota"
    files: Dict[str, bytes] = {
        "site_issuer.py": (quota_dir / "site_issuer.py").read_bytes(),
        "quota_chain.py": (quota_dir / "quota_chain.py").read_bytes(),
        "requirements.txt": _site_requirements(repo),
        "SITE_OPERATOR_GUIDE.md": (quota_dir / "SITE_OPERATOR_GUIDE.md").read_bytes(),
        "TRUSTED_ROOTS.txt": trusted_roots_txt.encode("utf-8"),
    }
    files["SHA256SUMS.txt"] = "".join(f"{_sha256(files[n])}  {n}\n" for n in sorted(files)).encode("utf-8")

    out_zip.parent.mkdir(parents=True, exist_ok=True)
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        for name in sorted(files):
            info = zipfile.ZipInfo(f"{package_name}/{name}", date_time=(2020, 1, 1, 0, 0, 0))
            if name == "site_issuer.py":
                info.external_attr = 0o755 << 16
            z.writestr(info, files[name])
    data = buf.getvalue()
    out_zip.write_bytes(data)
    return {"zip": str(out_zip), "sha256": _sha256(data), "members": sorted(files), "trustedRoots": len(roots)}


def _main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--repo", type=Path, default=REPO_ROOT)
    ap.add_argument("--out", required=True, type=Path, help="输出 ZIP 路径")
    ap.add_argument("--name", default="amphion-quota-site-issuer", help="包内顶层目录名")
    args = ap.parse_args()
    summary = build_site_issuer_package(args.repo.resolve(), args.out.resolve(), package_name=args.name)
    print(f"packaged {summary['zip']} sha256={summary['sha256']} members={len(summary['members'])}")
    return 0


if __name__ == "__main__":
    raise SystemExit(_main())
