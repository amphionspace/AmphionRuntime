"""鸿蒙 ASR 单文件分组授权（签发端 dual-base-asr-supplement-v1）。

外层只列双能力存量设备，新增仅 ASR 设备在签名内的独立签名信封 asrOnlyGrant。旧实现只看外层名单，
新增设备一律 LICENSE_DEVICE_MISMATCH（2026-12-15 省厅/测试现场）。这里在 Node 中执行真实的
License.ets，只把 HarmonyOS kit（验签、摘要、编解码、日志）换成 node:crypto 等价实现。
"""
import json
import os
import re
import shutil
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SRC = ROOT / "asr/harmony/sdk/src/main/ets/com/amphion/asr"

KITS = {
    "kit-crypto.ts": """
        import { createPublicKey, createHash, verify } from 'node:crypto';
        export const cryptoFramework = {
          createAsyKeyGenerator: (_alg: string) => ({
            convertKey: async (pub: { data: Uint8Array }, _pri: unknown) =>
              ({ pubKey: createPublicKey({ key: Buffer.from(pub.data), format: 'der', type: 'spki' }) }),
          }),
          createVerify: (_alg: string) => {
            let key: unknown; const parts: Buffer[] = [];
            return {
              init: async (k: unknown) => { key = k; },
              update: async (d: { data: Uint8Array }) => { parts.push(Buffer.from(d.data)); },
              verify: async (_d: unknown, sig: { data: Uint8Array }) =>
                verify('sha256', Buffer.concat(parts), key as never, Buffer.from(sig.data)),
            };
          },
          createMd: (_alg: string) => {
            const h = createHash('sha256');
            return { update: async (d: { data: Uint8Array }) => { h.update(d.data); },
                     digest: async () => ({ data: new Uint8Array(h.digest()) }) };
          },
        };
    """,
    "kit-arkts.ts": """
        export const util = {
          TextDecoder: { create: (_e: string) => ({ decodeToString: (b: Uint8Array) => Buffer.from(b).toString('utf8') }) },
          TextEncoder: class { encodeInto(s: string) { return new Uint8Array(Buffer.from(s, 'utf8')); } },
          Base64Helper: class { decodeSync(s: string) { return new Uint8Array(Buffer.from(s, 'base64')); } },
        };
    """,
    "kit-log.ts": "export const hilog = { info() {}, warn() {}, error() {} };",
    "QuotaDeviceKey.ts": "export class HarmonyQuotaCrypto {}\nexport class HuksQuotaDeviceKey {}",
}

HARNESS = """
    import { generateKeyPairSync, sign, createHash } from 'node:crypto';
    import { readFileSync } from 'node:fs';
    import { HarmonyLicenseVerifier } from './License.ts';
    const out: Record<string, unknown> = {};
    const SALT = 'salt-test';
    const hash = (sn: string) => createHash('sha256').update(sn.trim().toUpperCase() + SALT).digest('hex').toUpperCase();
    const keys = generateKeyPairSync('ec', { namedCurve: 'P-256' });
    const trust = keys.publicKey.export({ format: 'der', type: 'spki' }).toString('base64');
    const envelope = (claims: object, k = keys.privateKey) => {
      const bytes = Buffer.from(JSON.stringify(claims), 'utf8');
      return { payload_b64: bytes.toString('base64'), alg: 'SHA256withECDSA', sig_b64: sign('sha256', bytes, k).toString('base64') };
    };
    const claims = (id: string, features: string[], sns: string[]) => ({
      licenseId: id, customer: 'test', features, deviceIdHashAlg: 'SHA-256', deviceIdSaltId: SALT,
      authorizedDeviceHashes: sns.map(hash), expiresAt: '', maintenanceUntil: '', sdkMajor: 1 });
    const asrOnly = (edit: Record<string, unknown> = {}) => ({ ...claims('LIC-1-ASR', ['ASR'], ['NEW-1', 'NEW-2']), ...edit });
    const grouped = (supplement: object = envelope(asrOnly()), mode = 'dual-base-asr-supplement-v1') => JSON.stringify(
      envelope({ ...claims('LIC-1', ['ASR', 'TTS'], ['OLD-1', 'OLD-2']), deviceGrantMode: mode, asrOnlyGrant: supplement }));
    const run = async (license: string, sn: string, key = trust) => {
      const s = await HarmonyLicenseVerifier.evaluate(license, 'example.host', '', sn, key, 1, '2026-12-15');
      return [s.errorCode, s.licenseId, (s.features ?? []).join('+')];
    };
    out.dual = await run(grouped(), 'old-2');
    out.added = await run(grouped(), 'NEW-1');
    out.neither = await run(grouped(), 'OTHER');
    out.noMode = await run(grouped(envelope(asrOnly()), ''), 'NEW-1');
    out.foreignSig = await run(grouped(envelope(asrOnly(), generateKeyPairSync('ec', { namedCurve: 'P-256' }).privateKey)), 'NEW-1');
    const widened: Record<string, unknown>[] = [
      { features: ['ASR', 'TTS'] }, { licenseId: 'LIC-2-ASR' }, { customer: 'other' }, { expiresAt: '2099-01-01' },
      { deviceIdSaltId: 'other-salt' }, { authorizedDeviceHashes: ['NEW-1', 'OLD-1'].map(hash) },
      { authorizedDeviceHashes: [] },
      { deviceGrantMode: 'dual-base-asr-supplement-v1', asrOnlyGrant: envelope(asrOnly()) },
    ];
    out.binding = [];
    for (const [license, sn] of [[grouped(), 'OLD-1'], [grouped(), 'new-1'], [grouped(), 'OTHER'],
      [grouped(envelope(asrOnly()), ''), 'NEW-1']]) {
      (out.binding as unknown[]).push(await HarmonyLicenseVerifier.deviceHashOk(license, sn));
    }
    out.widened = [];
    for (const edit of widened) (out.widened as unknown[]).push((await run(grouped(envelope(asrOnly(edit))), 'NEW-1'))[0]);
    // 本机可选：真实分组授权与真实 SN（不入库），只输出计数。
    const real = process.env.AMPHION_REAL_GROUPED_LICENSE_DIR;
    if (real) {
      const license = readFileSync(`${real}/test.lic`, 'utf8');
      const key = process.env.AMPHION_LICENSE_TRUST ?? '';
      const counts: Record<string, Record<string, number>> = {};
      for (const group of ['dual', 'asr']) {
        counts[group] = {};
        for (const sn of readFileSync(`${real}/test-${group}.txt`, 'utf8').split('\\n').filter((x) => x.trim())) {
          const [code, id] = await run(license, sn, key);
          const k = `${code}:${String(id).split('-').pop()}`;
          counts[group][k] = (counts[group][k] ?? 0) + 1;
        }
      }
      counts.outsider = { [String((await run(license, 'NOT-A-LISTED-DEVICE-0000', key))[0])]: 1 };
      out.real = counts;
    }
    console.log(JSON.stringify(out));
"""


def run_harness(extra_env=None):
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        for name, body in KITS.items():
            (work / name).write_text(textwrap.dedent(body), encoding="utf-8")
        types = (SRC / "Types.ets").read_text(encoding="utf-8")
        (work / "Types.ts").write_text(re.search(r"export class AsrErrorCode \{.*?\n\}", types, re.S).group(0))
        for name in ("RuntimeIdentity.ts", "RuntimePackagePolicy.ts", "QuotaChain.ts"):
            shutil.copy(SRC / name, work / name)
        source = (SRC / "License.ets").read_text(encoding="utf-8")
        for old, new in (("'@kit.CryptoArchitectureKit'", "'./kit-crypto.ts'"), ("'@kit.ArkTS'", "'./kit-arkts.ts'"),
                         ("'@kit.PerformanceAnalysisKit'", "'./kit-log.ts'"), ("'./Types'", "'./Types.ts'"),
                         ("'./RuntimeIdentity'", "'./RuntimeIdentity.ts'"),
                         ("'./RuntimePackagePolicy'", "'./RuntimePackagePolicy.ts'"),
                         ("'./QuotaChain'", "'./QuotaChain.ts'"), ("'./QuotaDeviceKey'", "'./QuotaDeviceKey.ts'")):
            source = source.replace(old, new)
        # Node 不会省略值导入里的纯类型名；ArkTS 编译器会。
        source = re.sub(r"import \{([^}]*)\} from './QuotaChain.ts';",
                        lambda m: "import type {" + m.group(1) + "} from './QuotaChain.ts';\nimport { effectiveToday, "
                        "isQuotaChain, verifyQuotaChain } from './QuotaChain.ts';", source, flags=re.S)
        (work / "License.ts").write_text(source, encoding="utf-8")
        (work / "harness.ts").write_text(textwrap.dedent(HARNESS), encoding="utf-8")
        (work / "package.json").write_text('{"type": "module"}')
        done = subprocess.run(["node", "--experimental-transform-types", "--no-warnings", "harness.ts"], cwd=work,
                              capture_output=True, text=True, env={**os.environ, **(extra_env or {})})
        if done.returncode != 0:
            raise AssertionError(done.stderr)
        return json.loads(done.stdout.strip().splitlines()[-1])


class HarmonyLicenseAsrOnlyGrantTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.out = run_harness()

    def test_dual_grant_device_keeps_the_outer_grant(self) -> None:
        self.assertEqual(self.out["dual"], [0, "LIC-1", "ASR+TTS"])

    def test_added_device_is_licensed_by_the_asr_only_grant(self) -> None:
        self.assertEqual(self.out["added"], [0, "LIC-1-ASR", "ASR"])

    def test_device_in_neither_group_is_rejected(self) -> None:
        self.assertEqual(self.out["neither"][0], 6007)

    def test_supplement_is_ignored_without_the_grouped_mode(self) -> None:
        self.assertEqual(self.out["noMode"][0], 6007)

    def test_supplement_must_carry_its_own_trusted_signature(self) -> None:
        self.assertEqual(self.out["foreignSig"][0], 6003)

    def test_public_device_binding_check_sees_both_groups(self) -> None:
        # AmphionRuntime.checkDeviceBinding：存量、新增在名单内；名单外与未声明分组模式时不在。
        self.assertEqual(self.out["binding"], [True, True, False, False])

    def test_supplement_can_only_narrow_the_dual_grant(self) -> None:
        self.assertEqual(self.out["widened"], [6002] * 8)


if __name__ == "__main__":
    unittest.main()
