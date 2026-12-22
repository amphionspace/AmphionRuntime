"""鸿蒙 TTS QuotaChain.ts 与 Python 签发端互测（node:crypto 充当 cryptoFramework/HUKS）。"""
import base64
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
CORE = REPO_ROOT / "tts/harmony/sdk/src/main/ets/QuotaChain.ts"
QUOTA_TOOLS = REPO_ROOT / "tools/license/quota"

PRELUDE = """
import assert from 'node:assert/strict';
import * as nc from 'node:crypto';
import * as qc from %(core)s;
const crypto = {
  b64decode: (t) => new Uint8Array(Buffer.from(t, 'base64')),
  b64encode: (b) => Buffer.from(b).toString('base64'),
  utf8Encode: (t) => new Uint8Array(Buffer.from(t, 'utf8')),
  utf8Decode: (b) => new TextDecoder('utf-8', { fatal: true }).decode(b),
  sha256: async (b) => new Uint8Array(nc.createHash('sha256').update(b).digest()),
  isP256: async (spki) => nc.createPublicKey({ key: Buffer.from(spki), format: 'der', type: 'spki' })
    .asymmetricKeyDetails.namedCurve === 'prime256v1',
  ecdsaVerify: async (spki, data, sig) => nc.verify('sha256', data,
    nc.createPublicKey({ key: Buffer.from(spki), format: 'der', type: 'spki' }), sig),
  randomBytes: (n) => new Uint8Array(nc.randomBytes(n)),
};
function softKey(pkcs8, spki) {
  const priv = nc.createPrivateKey({ key: Buffer.from(pkcs8, 'base64'), format: 'der', type: 'pkcs8' });
  return { publicKeySpki: async () => new Uint8Array(Buffer.from(spki, 'base64')),
           sign: async (d) => new Uint8Array(nc.sign('sha256', d, priv)) };
}
async function code(p) { try { return { code: 'OK', value: await p }; } catch (e) {
  if (!(e instanceof qc.QuotaChainError)) throw e; return { code: e.code }; } }
"""


class HarmonyTtsQuotaChainTest(unittest.TestCase):
    def run_node(self, body: str) -> str:
        script = PRELUDE % {"core": repr(CORE.as_uri())} + textwrap.dedent(body)
        out = subprocess.run(
            ["node", "--experimental-strip-types", "--no-warnings", "--input-type=module", "-e", script],
            check=True, cwd=REPO_ROOT, capture_output=True, text=True,
        )
        return out.stdout

    def _setup_site(self, root_dir: Path, *, max_devices: int, features: list[str], reassign_budget: int):
        sys.path.insert(0, str(QUOTA_TOOLS))
        import quota_chain as qc
        from site_issuer import Site
        from vendor_quota import issue_quota

        salt = "DQ-TTS-QUOTA-SALT-0001"
        today = "2026-12-21"
        root_key = qc.generate_key()
        roots = [qc.spki_b64(root_key)]
        site = Site(root_dir / "site", witness=root_dir / "w.json", passphrase="correct horse battery",
                    hardware=lambda _s: ["VDIE-1"])
        enroll = site.init("DemoTTS", "ASCEND_NPU_VDIE_V1", today)
        quota_env = issue_quota(
            root_key, enroll,
            quota_id="Q-TTS-HM-1", project_id="PRJ-TTS",
            issued_at=today, issue_not_after="2027-06-30", license_expires_at="",
            max_devices=max_devices, features=features, sdk_major=1,
            maintenance_until="2027-12-31", device_id_salt_id=salt,
            bundle_names=[], application_ids=[],
            min_hardware_present=1, reassign_budget=reassign_budget,
        )
        site.install_quota(quota_env, roots)
        return qc, site, roots, salt, today

    def test_tts_quota_chain_round_trip_and_feature_gate(self) -> None:
        from cryptography.hazmat.primitives import serialization

        with tempfile.TemporaryDirectory() as tmp:
            qc, site, roots, salt, today = self._setup_site(
                Path(tmp) / "dual", max_devices=1, features=["ASR", "TTS"], reassign_budget=1,
            )
            key = qc.generate_key()
            pkcs8 = base64.b64encode(key.private_bytes(serialization.Encoding.DER, serialization.PrivateFormat.PKCS8,
                                                       serialization.NoEncryption())).decode()
            spki = qc.spki_b64(key)
            req = self.run_node(f"""
                const key = softKey({pkcs8!r}, {spki!r});
                console.log(await qc.buildActivationRequest('HMTT0001', {salt!r}, 'harmony_arm64',
                  'com.demo.tts', {today!r}, key, crypto));
            """)
            lic_text = site.activate(qc.strict_loads(req), today)
            receipt = self.run_node(f"""
                const key = softKey({pkcs8!r}, {spki!r});
                const ctx = {{ serial: 'HMTT0001', bundleName: 'com.demo.tts', sdkMajor: 1,
                  sdkReleaseDate: '', requiredFeature: 'TTS', today: {today!r}, deviceKey: key }};
                const r = await code(qc.verifyQuotaChain({lic_text!r}, {",".join(roots)!r}, ctx, crypto));
                assert.equal(r.code, 'OK');
                assert.equal(r.value.seq, 1);
                assert.deepEqual(r.value.features, ['ASR', 'TTS']);
                console.log(await qc.buildDeactivationReceipt({lic_text!r}, {today!r}, key, crypto));
            """)
            self.assertEqual(site.deactivate(qc.strict_loads(receipt), today), 1)
            self.assertEqual(site.status()["freeSeats"], 1)

            qc, asr_site, asr_roots, salt, today = self._setup_site(
                Path(tmp) / "asr", max_devices=1, features=["ASR"], reassign_budget=0,
            )
            asr_req = self.run_node(f"""
                const key = softKey({pkcs8!r}, {spki!r});
                console.log(await qc.buildActivationRequest('HMTT0002', {salt!r}, 'harmony_arm64',
                  'com.demo.tts', {today!r}, key, crypto));
            """)
            asr_lic = asr_site.activate(qc.strict_loads(asr_req), today)
            self.run_node(f"""
                const key = softKey({pkcs8!r}, {spki!r});
                const ctx = {{ serial: 'HMTT0002', bundleName: 'com.demo.tts', sdkMajor: 1,
                  sdkReleaseDate: '', requiredFeature: 'TTS', today: {today!r}, deviceKey: key }};
                const r = await code(qc.verifyQuotaChain({asr_lic!r}, {",".join(asr_roots)!r}, ctx, crypto));
                assert.equal(r.code, 'FEATURE_MISSING');
            """)


if __name__ == "__main__":
    unittest.main()
