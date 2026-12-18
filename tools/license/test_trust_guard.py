from __future__ import annotations

import io
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import license_delivery  # noqa: E402
import trust_guard  # noqa: E402

REPO = Path(__file__).resolve().parents[2]
SOURCES = {**trust_guard.ANDROID_SOURCES, **trust_guard.HARMONY_SOURCES}


class TrustGuardTest(unittest.TestCase):
    def setUp(self) -> None:
        self.registry = trust_guard.load_registry()
        self.test_key = self.registry["cn-test-formal-v1"]
        self.temp = tempfile.TemporaryDirectory()
        self.repo = Path(self.temp.name)
        for rel in SOURCES.values():
            (self.repo / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(REPO / rel, self.repo / rel)
        (self.repo / "tools/license").mkdir(parents=True)
        shutil.copy(trust_guard.REGISTRY, self.repo / "tools/license/test_trust_keys.json")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def test_production_sources_have_no_test_key(self) -> None:
        self.assertEqual(trust_guard.check_sources(REPO, self.registry), [])
        for values in trust_guard.source_trust_sets(REPO).values():
            self.assertNotIn(self.test_key, values)
            self.assertTrue(values)

    def _git_init(self, branch: str) -> None:
        subprocess.run(["git", "init", "-q", "-b", branch, str(self.repo)], check=True)
        subprocess.run(["git", "-C", str(self.repo), "add", "-A"], check=True)
        subprocess.run(
            ["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@example.invalid",
             "commit", "-qm", "fixture"],
            check=True,
        )

    def test_harmony_apply_appends_and_guards_catch_it(self) -> None:
        self._git_init("test/trust")
        before = trust_guard.source_trust_sets(self.repo)
        trust_guard.harmony_apply(self.repo, ["cn-test-formal-v1"], self.registry)
        after = trust_guard.source_trust_sets(self.repo)
        for label in trust_guard.HARMONY_SOURCES:
            self.assertEqual(after[label], before[label] + [self.test_key])
        self.assertEqual(
            sorted(p.split(" ")[0] for p in trust_guard.check_sources(self.repo, self.registry)),
            sorted(trust_guard.HARMONY_SOURCES),
        )
        trust_guard.harmony_revert(self.repo)
        self.assertEqual(trust_guard.check_sources(self.repo, self.registry), [])

    def test_harmony_apply_refuses_main(self) -> None:
        self._git_init("main")
        with self.assertRaises(trust_guard.TrustGuardError):
            trust_guard.harmony_apply(self.repo, ["cn-test-formal-v1"], self.registry)

    def test_formal_delivery_rejects_test_key(self) -> None:
        for rel in SOURCES.values():
            path = self.repo / rel
            text = path.read_text(encoding="utf-8")
            prod = trust_guard.source_trust_sets(REPO)["androidAsr"]
            path.write_text(text.replace(",".join(prod), ",".join(prod + [self.test_key])), encoding="utf-8")
        with self.assertRaisesRegex(license_delivery.LicenseDeliveryError, "test-only public key"):
            license_delivery._embedded_public_keys(self.repo)

    def test_formal_delivery_accepts_production_set(self) -> None:
        keys = license_delivery._embedded_public_keys(self.repo)
        self.assertEqual(len(set(keys.values())), 1)

    def test_check_artifact_finds_nested_and_utf16(self) -> None:
        inner = io.BytesIO()
        with zipfile.ZipFile(inner, "w") as jar:
            jar.writestr("com/amphion/asr/BuildConfig.class", b"\x00" + self.test_key.encode() + b"\x00")
        outer = self.repo / "sdk-testtrust.aar"
        with zipfile.ZipFile(outer, "w") as aar:
            aar.writestr("classes.jar", inner.getvalue())
        hap = self.repo / "demo.hap"
        with zipfile.ZipFile(hap, "w") as archive:
            archive.writestr("ets/modules.abc", self.test_key.encode("utf-16-le"))
        clean = self.repo / "clean.aar"
        with zipfile.ZipFile(clean, "w") as archive:
            archive.writestr("classes.jar", b"nothing")
        hits = trust_guard.check_artifact([outer, hap, clean], self.registry)
        self.assertTrue(any("sdk-testtrust.aar!classes.jar!" in h for h in hits))
        self.assertTrue(any(h.startswith(str(hap)) for h in hits))
        self.assertFalse(any(h.startswith(str(clean)) for h in hits))


if __name__ == "__main__":
    unittest.main()
