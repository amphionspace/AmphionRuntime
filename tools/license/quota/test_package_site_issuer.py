"""客户独立签发点打包脚本单元测试（不依赖 pytest，覆盖信任集校验与脱离仓库自运行）。"""
from __future__ import annotations

import hashlib
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

QUOTA_DIR = Path(__file__).resolve().parent
REPO_ROOT = QUOTA_DIR.parents[2]
sys.path.insert(0, str(QUOTA_DIR))
sys.path.insert(0, str(QUOTA_DIR.parent))

import license_delivery as ld  # noqa: E402
import package_site_issuer as psi  # noqa: E402
import trust_guard as tg  # noqa: E402


class PackageSiteIssuerTest(unittest.TestCase):
    def test_build_package_is_self_contained_and_matches_checksums(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            out_zip = tmp / "amphion-quota-site-issuer.zip"
            summary = psi.build_site_issuer_package(REPO_ROOT, out_zip)
            self.assertGreaterEqual(summary["trustedRoots"], 2)

            with zipfile.ZipFile(out_zip) as z:
                expected = sorted(
                    f"amphion-quota-site-issuer/{name}"
                    for name in (
                        "SHA256SUMS.txt",
                        "SITE_OPERATOR_GUIDE.md",
                        "TRUSTED_ROOTS.txt",
                        "quota_chain.py",
                        "requirements.txt",
                        "site_issuer.py",
                    )
                )
                self.assertEqual(sorted(z.namelist()), expected)
                mode = z.getinfo("amphion-quota-site-issuer/site_issuer.py").external_attr >> 16
                self.assertEqual(mode, 0o755)
                unpack = tmp / "unpacked"
                z.extractall(unpack)

            pkg_dir = unpack / "amphion-quota-site-issuer"
            req_text = (pkg_dir / "requirements.txt").read_text(encoding="utf-8")
            self.assertIn("cryptography", req_text)
            self.assertNotIn("openpyxl", req_text)

            for line in (pkg_dir / "SHA256SUMS.txt").read_text(encoding="utf-8").splitlines():
                digest, name = line.split("  ", 1)
                actual = hashlib.sha256((pkg_dir / name).read_bytes()).hexdigest()
                self.assertEqual(actual, digest)

            help_res = subprocess.run(
                [sys.executable, str(pkg_dir / "site_issuer.py"), "--help"],
                cwd=pkg_dir,
                env={"PATH": "/usr/bin:/bin"},
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("install-quota", help_res.stdout)
            self.assertIn("audit-export", help_res.stdout)

            round_trip = subprocess.run(
                [
                    sys.executable,
                    "-c",
                    (
                        "import json; from pathlib import Path; "
                        "from site_issuer import Site; "
                        "s = Site(Path('site-run'), passphrase='correct horse battery', hardware=lambda _s: ['VDIE-1']); "
                        "e = s.init('Demo', 'ASCEND_NPU_VDIE_V1', '2026-12-30'); "
                        "print(json.dumps(e))"
                    ),
                ],
                cwd=pkg_dir,
                env={"PATH": "/usr/bin:/bin"},
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("payload_b64", round_trip.stdout)

    def _copy_minimal_repo(self, dst: Path) -> None:
        files = [
            "asr/android/gradle.properties",
            "tts/android/gradle.properties",
            "asr/harmony/sdk/src/main/ets/com/amphion/asr/License.ets",
            "tts/harmony/sdk/src/main/ets/License.ets",
            "tools/license/requirements.txt",
            "tools/license/test_trust_keys.json",
            "tools/license/quota/site_issuer.py",
            "tools/license/quota/quota_chain.py",
            "tools/license/quota/SITE_OPERATOR_GUIDE.md",
        ]
        for rel in files:
            target = dst / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(REPO_ROOT / rel, target)

    def test_refuses_test_trust_key_or_divergent_sdk_roots(self) -> None:
        test_key = next(iter(tg.load_registry(REPO_ROOT / "tools/license/test_trust_keys.json").values()))
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo_test_key = tmp / "repo-test-key"
            self._copy_minimal_repo(repo_test_key)
            tts_props = repo_test_key / "tts/android/gradle.properties"
            tts_props.write_text(tts_props.read_text(encoding="utf-8").replace(
                "AMPHION_LICENSE_PUBLIC_KEY=",
                f"AMPHION_LICENSE_PUBLIC_KEY={test_key},",
            ), encoding="utf-8")
            # Ensure all targets stay identical to catch non-identical guard vs test-key guard cleanly
            for rel in (
                "asr/android/gradle.properties",
                "asr/harmony/sdk/src/main/ets/com/amphion/asr/License.ets",
                "tts/harmony/sdk/src/main/ets/License.ets",
            ):
                p = repo_test_key / rel
                txt = p.read_text(encoding="utf-8")
                if rel.endswith(".properties"):
                    p.write_text(txt.replace("AMPHION_LICENSE_PUBLIC_KEY=", f"AMPHION_LICENSE_PUBLIC_KEY={test_key},"), encoding="utf-8")
                else:
                    p.write_text(txt.replace("= '", f"= '{test_key},"), encoding="utf-8")

            with self.assertRaisesRegex(ld.LicenseDeliveryError, "test-only public key"):
                psi.build_site_issuer_package(repo_test_key, tmp / "bad1.zip")

            repo_divergent = tmp / "repo-divergent"
            self._copy_minimal_repo(repo_divergent)
            first_key = "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEc5BCEdeeELgXa3tTXeM6i49o+2NslcH9FrgpAMn3o61kFEv1Xlv7fD/kYA5NnXi2eLM8l+w4wEUvPgsbiM9tCQ=="
            (repo_divergent / "tts/android/gradle.properties").write_text(
                f"AMPHION_LICENSE_PUBLIC_KEY={first_key}\n", encoding="utf-8"
            )
            with self.assertRaisesRegex(ld.LicenseDeliveryError, "do not match"):
                psi.build_site_issuer_package(repo_divergent, tmp / "bad2.zip")


if __name__ == "__main__":
    unittest.main()
